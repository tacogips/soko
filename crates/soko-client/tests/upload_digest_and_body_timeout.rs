//! Upload digests over a single opened handle, truthful failure when the source changes
//! mid-upload, and the response-body idle timeout of the real HTTP transport.

use std::future::Future;
use std::path::PathBuf;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use bytes::Bytes;
use http_body_util::{BodyExt, Full};
use sha2::{Digest as _, Sha256};
use soko_client::{
    AsyncTransport, ClientError, SokoClientBuilder, TransportRequest, TransportResponse,
    upload::UploadOptions,
};
use soko_s3_core::types::{
    AddressingMode, BucketName, EndpointConfig, HttpResponseHead, ObjectKey,
};

type Reply = (u16, Vec<(String, String)>, Vec<u8>);
type Hook = Box<dyn Fn(usize, &TransportRequest) + Send + Sync>;

/// Replies from a script; `hook(call_index, request)` runs before each reply.
struct Scripted {
    replies: Mutex<Vec<Reply>>,
    seen: Mutex<usize>,
    hook: Hook,
}

impl AsyncTransport for Scripted {
    fn send(
        &self,
        req: TransportRequest,
    ) -> Pin<Box<dyn Future<Output = Result<TransportResponse, ClientError>> + Send + '_>> {
        Box::pin(async move {
            let index = {
                let mut seen = self.seen.lock().unwrap();
                *seen += 1;
                *seen - 1
            };
            (self.hook)(index, &req);
            let (status, headers, body) = {
                let mut replies = self.replies.lock().unwrap();
                if replies.is_empty() {
                    (200, Vec::new(), Vec::new())
                } else {
                    replies.remove(0)
                }
            };
            Ok(TransportResponse {
                head: HttpResponseHead { status, headers },
                body: Box::pin(Full::new(Bytes::from(body)).map_err(|never| match never {})),
            })
        })
    }
}

fn endpoint(url: &str) -> EndpointConfig {
    EndpointConfig {
        endpoint_url: url.into(),
        region: "us-east-1".into(),
        addressing: AddressingMode::PathStyle,
    }
}

fn bucket() -> BucketName {
    BucketName::new("bucket").unwrap()
}

fn key() -> ObjectKey {
    ObjectKey::new("key").unwrap()
}

fn pattern(len: usize) -> Vec<u8> {
    (0..len).map(|i| (i % 253) as u8).collect()
}

const INIT: &str = "<InitiateMultipartUploadResult><Bucket>bucket</Bucket><Key>key</Key><UploadId>up</UploadId></InitiateMultipartUploadResult>";
const DONE: &str = "<CompleteMultipartUploadResult><Location>x</Location><Bucket>bucket</Bucket><Key>key</Key><ETag>\"final\"</ETag></CompleteMultipartUploadResult>";

fn multipart_replies(parts: usize) -> Vec<Reply> {
    let mut replies = vec![(200, Vec::new(), INIT.as_bytes().to_vec())];
    for part in 0..parts {
        replies.push((
            200,
            vec![("etag".into(), format!("\"p{part}\""))],
            Vec::new(),
        ));
    }
    replies.push((200, Vec::new(), DONE.as_bytes().to_vec()));
    replies
}

fn options(concurrency: usize) -> UploadOptions {
    UploadOptions {
        part_size: 5_242_880,
        multipart_threshold: 1_000_000,
        concurrency,
        content_type: None,
    }
}

fn client_over(transport: Arc<Scripted>) -> soko_client::SokoClient {
    SokoClientBuilder::new(endpoint("http://localhost:9000"))
        .transport(transport)
        .max_retries(0)
        .build()
        .unwrap()
}

#[tokio::test]
async fn single_put_reports_digest_and_size_of_the_bytes_sent() {
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join("small");
    let data = pattern(12_345);
    std::fs::write(&src, &data).unwrap();
    let transport = Arc::new(Scripted {
        replies: Mutex::new(vec![(
            200,
            vec![("etag".into(), "\"e\"".into())],
            Vec::new(),
        )]),
        seen: Mutex::new(0),
        hook: Box::new(|_, _| {}),
    });
    let out = client_over(transport)
        .upload_file_with_digest(&src, &bucket(), &key(), &options(1))
        .await
        .unwrap();
    assert_eq!(out.size_bytes, data.len() as u64);
    assert_eq!(out.sha256_hex, hex::encode(Sha256::digest(&data)));
}

#[tokio::test]
async fn multipart_digest_covers_every_part_in_order() {
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join("big");
    let data = pattern(2 * 5_242_880 + 77);
    std::fs::write(&src, &data).unwrap();
    for concurrency in [1, 4] {
        let transport = Arc::new(Scripted {
            replies: Mutex::new(multipart_replies(3)),
            seen: Mutex::new(0),
            hook: Box::new(|_, _| {}),
        });
        let out = client_over(transport)
            .upload_file_with_digest(&src, &bucket(), &key(), &options(concurrency))
            .await
            .unwrap();
        assert_eq!(out.size_bytes, data.len() as u64);
        assert_eq!(out.sha256_hex, hex::encode(Sha256::digest(&data)));
    }
}

/// Runs a multipart upload whose source is altered by `mutate` once the first part is sent.
async fn upload_with_mutation(
    mutate: impl Fn(&PathBuf) + Send + Sync + 'static,
) -> (
    Result<soko_client::upload::UploadFileOutput, ClientError>,
    usize,
) {
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join("big");
    std::fs::write(&src, pattern(5_242_880 + 100)).unwrap();
    let target = src.clone();
    let transport = Arc::new(Scripted {
        replies: Mutex::new(multipart_replies(2)),
        seen: Mutex::new(0),
        hook: Box::new(move |index, _| {
            if index == 1 {
                mutate(&target);
            }
        }),
    });
    let result = client_over(Arc::clone(&transport))
        .upload_file_with_digest(&src, &bucket(), &key(), &options(1))
        .await;
    let calls = *transport.seen.lock().unwrap();
    (result, calls)
}

#[tokio::test]
async fn a_source_that_grows_mid_upload_fails_instead_of_being_truncated() {
    let (result, calls) = upload_with_mutation(|path| {
        use std::io::Write as _;
        let mut file = std::fs::OpenOptions::new().append(true).open(path).unwrap();
        file.write_all(b"appended while uploading").unwrap();
    })
    .await;
    assert!(
        matches!(&result, Err(ClientError::ChunkValidation(m)) if m.contains("grew")),
        "{result:?}"
    );
    // init + part 1 + part 2 + abort (never the completion request).
    assert_eq!(calls, 4, "the multipart upload is aborted, not completed");
}

#[tokio::test]
async fn a_source_that_shrinks_mid_upload_fails() {
    let (result, _) = upload_with_mutation(|path| {
        std::fs::OpenOptions::new()
            .write(true)
            .open(path)
            .unwrap()
            .set_len(5_242_880 + 10)
            .unwrap();
    })
    .await;
    assert!(
        matches!(&result, Err(ClientError::ChunkValidation(m)) if m.contains("shrank")),
        "{result:?}"
    );
}

/// Serves one connection: full headers, `first` body bytes, then silence (or a slow drip).
async fn serve_stalled(first: &'static [u8], total: usize, drip: bool) -> std::net::SocketAddr {
    use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        loop {
            let Ok((mut socket, _)) = listener.accept().await else {
                return;
            };
            tokio::spawn(async move {
                let mut buf = vec![0_u8; 4096];
                let mut seen = Vec::new();
                while !seen.windows(4).any(|w| w == b"\r\n\r\n") {
                    match socket.read(&mut buf).await {
                        Ok(0) | Err(_) => return,
                        Ok(n) => seen.extend_from_slice(&buf[..n]),
                    }
                }
                let head =
                    format!("HTTP/1.1 200 OK\r\ncontent-length: {total}\r\netag: \"e\"\r\n\r\n");
                let _ = socket.write_all(head.as_bytes()).await;
                if drip {
                    for _ in 0..total {
                        tokio::time::sleep(Duration::from_millis(60)).await;
                        if socket.write_all(b"x").await.is_err() {
                            return;
                        }
                    }
                } else {
                    let _ = socket.write_all(first).await;
                    // Half-open: never send the rest, never close.
                    tokio::time::sleep(Duration::from_secs(600)).await;
                }
            });
        }
    });
    addr
}

fn http_client(addr: std::net::SocketAddr, idle: Duration) -> soko_client::SokoClient {
    SokoClientBuilder::new(endpoint(&format!("http://{addr}")))
        .max_retries(0)
        .request_timeout(Duration::from_secs(60))
        .body_idle_timeout(idle)
        .build()
        .unwrap()
}

#[tokio::test]
async fn a_stalled_response_body_times_out_with_a_typed_error() {
    let addr = serve_stalled(b"partial", 1000, false).await;
    let client = http_client(addr, Duration::from_millis(300));
    let started = std::time::Instant::now();
    let result = tokio::time::timeout(
        Duration::from_secs(20),
        client.get_object(&bucket(), &key()),
    )
    .await
    .expect("the stalled body must not hang the caller");
    assert!(
        matches!(&result, Err(ClientError::Transport(m)) if m.contains("timed out")),
        "{result:?}"
    );
    assert!(started.elapsed() < Duration::from_secs(10));
}

#[tokio::test]
async fn a_slow_but_progressing_body_is_not_cut_off() {
    // 12 frames, 60 ms apart (> 700 ms total) with a 400 ms idle timeout.
    let addr = serve_stalled(b"", 12, true).await;
    let client = http_client(addr, Duration::from_millis(400));
    let body = client.get_object(&bucket(), &key()).await.unwrap();
    assert_eq!(body.len(), 12);
}
