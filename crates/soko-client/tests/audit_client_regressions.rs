use bytes::Bytes;
use http_body_util::{BodyExt, Full};
use soko_client::{
    AsyncTransport, ClientError, GetObjectStreamOptions, SokoClientBuilder, TransportRequest,
    TransportResponse, upload::UploadOptions,
};
use soko_s3_core::{
    range::RangeSpec,
    types::{AddressingMode, BucketName, EndpointConfig, HttpResponseHead, ObjectKey},
};
use std::{
    future::Future,
    pin::Pin,
    sync::{Arc, Mutex},
};
#[derive(Default)]
struct Mock {
    calls: Mutex<Vec<TransportRequest>>,
    embedded_error: bool,
}
impl AsyncTransport for Mock {
    fn send(
        &self,
        request: TransportRequest,
    ) -> Pin<Box<dyn Future<Output = Result<TransportResponse, ClientError>> + Send + '_>> {
        Box::pin(async move {
            let uri = request.head.uri.clone();
            let method = request.head.method.clone();
            self.calls.lock().unwrap().push(request);
            let (headers, body): (Vec<(String, String)>, &'static [u8]) = if uri
                .contains("uploads=")
            {
                (vec![], b"<InitiateMultipartUploadResult><Bucket>bucket</Bucket><Key>key</Key><UploadId>test</UploadId></InitiateMultipartUploadResult>")
            } else if uri.contains("partNumber=") {
                (vec![("etag".into(), "\"part\"".into())], b"")
            } else if uri.contains("uploadId=") && method == http::Method::POST {
                if self.embedded_error {
                    (
                        vec![],
                        b"<Error><Code>InternalError</Code><Message>failed</Message></Error>",
                    )
                } else {
                    (vec![], b"<CompleteMultipartUploadResult><ETag>complete</ETag></CompleteMultipartUploadResult>")
                }
            } else {
                (vec![], b"")
            };
            Ok(TransportResponse {
                head: HttpResponseHead {
                    status: 200,
                    headers,
                },
                body: Box::pin(Full::new(Bytes::from_static(body)).map_err(|never| match never {})),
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
fn objects() -> (BucketName, ObjectKey) {
    (
        BucketName::new("bucket").unwrap(),
        ObjectKey::new("key").unwrap(),
    )
}
fn options() -> UploadOptions {
    UploadOptions {
        part_size: 64,
        multipart_threshold: 32,
        concurrency: 1,
        content_type: None,
    }
}
fn mock_client(mock: Arc<dyn AsyncTransport>, retries: u32) -> soko_client::SokoClient {
    SokoClientBuilder::new(endpoint("http://localhost"))
        .transport(mock)
        .max_retries(retries)
        .build()
        .unwrap()
}
#[rustfmt::skip]
fn payload(size: usize) -> Vec<u8> { (0..size).map(|i| ((i * 37 + i / 7) % 251) as u8).collect() }
#[rustfmt::skip]
fn assert_upload(calls: &[TransportRequest], expected: &[u8], part_count: usize, completed: bool) {
    let mut parts: Vec<_> = calls.iter().filter_map(|call| {
        let query = call.head.uri.split_once('?')?.1;
        let number = query.split('&').find_map(|entry| entry.strip_prefix("partNumber="))?;
        Some((number.parse::<usize>().unwrap(), &call.body))
    }).collect();
    parts.sort_by_key(|(number, _)| *number);
    assert_eq!(parts.iter().map(|(number, _)| *number).collect::<Vec<_>>(), (1..=part_count).collect::<Vec<_>>());
    assert_eq!(parts.iter().flat_map(|(_, body)| body.iter().copied()).collect::<Vec<_>>(), expected);
    assert_eq!(calls.iter().filter(|c| c.head.method == http::Method::POST && c.head.uri.contains("uploads=")).count(), 1);
    assert_eq!(calls.iter().filter(|c| c.head.method == http::Method::POST && c.head.uri.contains("uploadId=")).count(), usize::from(completed));
    assert_eq!(calls.iter().filter(|c| c.head.method == http::Method::DELETE && c.head.uri.contains("uploadId=")).count(), usize::from(!completed));
}
#[test]
fn endpoint_scheme_and_userinfo_validation() {
    assert!(matches!(
        SokoClientBuilder::new(endpoint("http://user:pass@localhost")).build(),
        Err(ClientError::InvalidUri(_))
    ));
    assert!(
        SokoClientBuilder::new(endpoint("HTTPS://localhost"))
            .build()
            .is_ok()
    );
}
#[tokio::test]
async fn stream_options_send_headers() {
    let mock = Arc::new(Mock::default());
    let client = mock_client(mock.clone(), 3);
    let (bucket, key) = objects();
    client
        .get_object_stream_with_options(
            &bucket,
            &key,
            &GetObjectStreamOptions {
                range: Some(RangeSpec::Closed { first: 1, last: 2 }),
                if_match: Some("tag".into()),
                if_none_match: Some("other".into()),
            },
        )
        .await
        .unwrap();
    let calls = mock.calls.lock().unwrap();
    for (name, expected) in [
        ("range", "bytes=1-2"),
        ("if-match", "tag"),
        ("if-none-match", "other"),
    ] {
        assert!(
            calls[0]
                .head
                .headers
                .iter()
                .any(|(k, v)| k == name && v == expected)
        );
    }
}
#[tokio::test]
async fn reader_validates_before_read_and_handles_cap() {
    let mock = Arc::new(Mock::default());
    let client = mock_client(mock.clone(), 0);
    let (bucket, key) = objects();
    let mut invalid = options();
    invalid.multipart_threshold = 65;
    let mut input: &[u8] = b"untouched";
    assert!(matches!(
        client
            .upload_reader_with_limits(&mut input, &bucket, &key, &invalid, 64, 3)
            .await,
        Err(ClientError::InvalidInput(_))
    ));
    assert_eq!(input, b"untouched");
    let data = payload(192);
    client
        .upload_reader_with_limits(&data[..], &bucket, &key, &options(), 64, 3)
        .await
        .unwrap();
    let calls = mock.calls.lock().unwrap();
    assert_upload(&calls, &data, 3, true);
}
#[tokio::test]
async fn overflow_aborts_without_fourth_part() {
    let mock = Arc::new(Mock::default());
    let client = mock_client(mock.clone(), 0);
    let (bucket, key) = objects();
    let data = payload(193);
    assert!(
        client
            .upload_reader_with_limits(&data[..], &bucket, &key, &options(), 64, 3)
            .await
            .is_err()
    );
    let calls = mock.calls.lock().unwrap();
    assert_upload(&calls, &data[..192], 3, false);
}
#[tokio::test]
async fn embedded_completion_error_retries_and_aborts() {
    let mock = Arc::new(Mock {
        calls: Mutex::new(Vec::new()),
        embedded_error: true,
    });
    let client = mock_client(mock.clone(), 1);
    let (bucket, key) = objects();
    assert!(
        client
            .upload_reader_with_limits(&vec![1; 65][..], &bucket, &key, &options(), 64, 3)
            .await
            .is_err()
    );
    let calls = mock.calls.lock().unwrap();
    assert_eq!(
        calls
            .iter()
            .filter(|c| c.head.method == http::Method::POST && c.head.uri.contains("uploadId="))
            .count(),
        2
    );
    assert!(calls.iter().any(|c| c.head.method == http::Method::DELETE));
}
#[tokio::test]
async fn single_short_and_equal_threshold_streams() {
    let (bucket, key) = objects();
    for (size, threshold, expected_parts, should_fail) in [
        (32, 32, 0, false),
        (65, 32, 2, false),
        (192, 64, 3, false),
        (193, 64, 3, true),
    ] {
        let mock = Arc::new(Mock::default());
        let client = mock_client(mock.clone(), 0);
        let mut opts = options();
        opts.multipart_threshold = threshold;
        let input = payload(size);
        let result = client
            .upload_reader_with_limits(&input[..], &bucket, &key, &opts, 64, 3)
            .await;
        assert_eq!(result.is_err(), should_fail);
        let calls = mock.calls.lock().unwrap();
        if expected_parts == 0 {
            assert_eq!(calls.len(), 1);
            assert_eq!(calls[0].body, input);
        } else {
            assert_upload(
                &calls,
                &input[..size.min(192)],
                expected_parts,
                !should_fail,
            );
        }
    }
}
struct QueueMock {
    replies: Mutex<std::collections::VecDeque<(u16, &'static [u8])>>,
    calls: Mutex<Vec<TransportRequest>>,
}
impl QueueMock {
    fn new(replies: &[(u16, &'static [u8])]) -> Arc<Self> {
        Arc::new(Self {
            replies: Mutex::new(replies.iter().copied().collect()),
            calls: Mutex::new(Vec::new()),
        })
    }
}
impl AsyncTransport for QueueMock {
    fn send(
        &self,
        request: TransportRequest,
    ) -> Pin<Box<dyn Future<Output = Result<TransportResponse, ClientError>> + Send + '_>> {
        Box::pin(async move {
            self.calls.lock().unwrap().push(request);
            let (status, body) = self
                .replies
                .lock()
                .unwrap()
                .pop_front()
                .expect("unexpected request");
            Ok(TransportResponse {
                head: HttpResponseHead {
                    status,
                    headers: vec![("etag".into(), "\"tag\"".into())],
                },
                body: Box::pin(Full::new(Bytes::from_static(body)).map_err(|never| match never {})),
            })
        })
    }
}
#[tokio::test]
async fn head_errors_include_bucket_and_key() {
    let mock = QueueMock::new(&[(404, b""), (404, b"")]);
    let client = mock_client(mock, 0);
    let (bucket, key) = objects();
    assert!(
        matches!(client.head_object(&bucket, &key).await, Err(ClientError::S3(e)) if e.code == "NoSuchKey" && e.resource.as_deref() == Some("/bucket/key"))
    );
    assert!(
        matches!(client.head_bucket(&bucket).await, Err(ClientError::S3(e)) if e.code == "NoSuchBucket" && e.resource.as_deref() == Some("/bucket"))
    );
}
#[tokio::test]
async fn readonly_stream_and_two_listing_pages() {
    let first = b"<ListBucketResult><Name>bucket</Name><MaxKeys>1</MaxKeys><IsTruncated>true</IsTruncated><NextContinuationToken>next</NextContinuationToken></ListBucketResult>";
    let second = b"<ListBucketResult><Name>bucket</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>";
    let mock = QueueMock::new(&[(200, b""), (200, first), (200, second)]);
    let client = mock_client(mock.clone(), 3);
    let (bucket, key) = objects();
    let readonly = soko_client::ReadOnlyClient::new(client.clone());
    readonly
        .get_object_stream_with_options(
            &bucket,
            &key,
            &GetObjectStreamOptions {
                if_match: Some("tag".into()),
                range: Some(RangeSpec::FromStart { first: 4 }),
                if_none_match: Some("other".into()),
            },
        )
        .await
        .unwrap();
    let mut input = soko_client::ListObjectsV2Input {
        max_keys: Some(1),
        ..Default::default()
    };
    let first = client.list_objects_v2_page(&bucket, &input).await.unwrap();
    assert!(first.is_truncated);
    input.continuation_token = first.next_continuation_token;
    assert!(
        !client
            .list_objects_v2_page(&bucket, &input)
            .await
            .unwrap()
            .is_truncated
    );
    let calls = mock.calls.lock().unwrap();
    assert!(
        calls[0]
            .head
            .headers
            .iter()
            .any(|(name, value)| name == "range" && value == "bytes=4-")
    );
    assert!(
        calls[0]
            .head
            .headers
            .iter()
            .any(|(name, value)| name == "if-match" && value == "tag")
    );
    assert!(
        calls[0]
            .head
            .headers
            .iter()
            .any(|(name, value)| name == "if-none-match" && value == "other")
    );
    assert!(calls[2].head.uri.contains("continuation-token=next"));
}
#[tokio::test]
async fn cache_denies_unauthorized_and_rejects_partial_full_gets() {
    let (bucket, key) = objects();
    let dir = tempfile::tempdir().unwrap();
    let mock = QueueMock::new(&[]);
    let client = SokoClientBuilder::new(endpoint("http://localhost"))
        .transport(mock.clone())
        .capabilities(Default::default())
        .build()
        .unwrap();
    let cache =
        soko_client::cache::CachedClient::new(client, dir.path().join("missing"), "scope".into());
    assert!(matches!(
        cache.get_object(&bucket, &key, None).await,
        Err(ClientError::CapabilityDenied(_))
    ));
    assert!(!dir.path().join("missing").exists());
    for status in [204, 206] {
        let mock = QueueMock::new(&[(status, b"partial")]);
        let client = mock_client(mock, 3);
        let cache =
            soko_client::cache::CachedClient::new(client, dir.path().into(), "scope".into());
        assert!(matches!(
            cache.get_object(&bucket, &key, None).await,
            Err(ClientError::ChunkValidation(_))
        ));
        assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 0);
    }
}
#[tokio::test]
async fn invalid_certificate_is_not_retried() {
    let cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
    let key = rustls::pki_types::PrivatePkcs8KeyDer::from(cert.key_pair.serialize_der());
    let config = rustls::ServerConfig::builder_with_provider(Arc::new(
        rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .unwrap()
    .with_no_client_auth()
    .with_single_cert(vec![cert.cert.der().clone()], key.into())
    .unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!(
        "https://localhost:{}",
        listener.local_addr().unwrap().port()
    );
    let task = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        let _ = tokio_rustls::TlsAcceptor::from(Arc::new(config))
            .accept(socket)
            .await;
        tokio::time::timeout(std::time::Duration::from_millis(400), listener.accept())
            .await
            .is_err()
    });
    let client = SokoClientBuilder::new(endpoint(&url))
        .max_retries(2)
        .build()
        .unwrap();
    let (bucket, key) = objects();
    let result = client.get_object(&bucket, &key).await;
    assert!(
        matches!(result, Err(ClientError::TlsValidation(_))),
        "{result:?}"
    );
    assert!(task.await.unwrap());
}
#[tokio::test]
async fn request_timeout_stops_stalled_headers() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://127.0.0.1:{}", listener.local_addr().unwrap().port());
    let (accepted_tx, accepted_rx) = tokio::sync::oneshot::channel();
    let (release_tx, release_rx) = tokio::sync::oneshot::channel();
    let server = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        accepted_tx.send(()).unwrap();
        let _ = release_rx.await;
        drop(socket);
    });
    let client = SokoClientBuilder::new(endpoint(&url))
        .max_retries(0)
        .connect_timeout(std::time::Duration::from_secs(5))
        .request_timeout(std::time::Duration::from_millis(80))
        .build()
        .unwrap();
    let (bucket, key) = objects();
    let started = std::time::Instant::now();
    let request = tokio::spawn(async move { client.get_object(&bucket, &key).await });
    tokio::time::timeout(std::time::Duration::from_secs(1), accepted_rx)
        .await
        .unwrap()
        .unwrap();
    let result = tokio::time::timeout(std::time::Duration::from_secs(1), request)
        .await
        .unwrap()
        .unwrap();
    assert!(
        matches!(result, Err(ClientError::Transport(message)) if message == "request timed out")
    );
    assert!(started.elapsed() >= std::time::Duration::from_millis(80));
    release_tx.send(()).unwrap();
    server.await.unwrap();
}
#[rustfmt::skip]
struct CountReader { data: Vec<u8>, position: usize, count: Arc<std::sync::atomic::AtomicUsize>, fail_at: Option<usize> }
impl tokio::io::AsyncRead for CountReader {
    fn poll_read(
        mut self: Pin<&mut Self>,
        _: &mut std::task::Context<'_>,
        output: &mut tokio::io::ReadBuf<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        if self.fail_at.is_some_and(|limit| self.position >= limit) {
            return std::task::Poll::Ready(Err(std::io::Error::other("injected read failure")));
        }
        let end = (self.position + output.remaining())
            .min(self.data.len())
            .min(self.fail_at.unwrap_or(usize::MAX));
        output.put_slice(&self.data[self.position..end]);
        self.count
            .fetch_add(end - self.position, std::sync::atomic::Ordering::SeqCst);
        self.position = end;
        std::task::Poll::Ready(Ok(()))
    }
}
struct BoundMock {
    inner: Mock,
    count: Arc<std::sync::atomic::AtomicUsize>,
    threshold: usize,
}
impl AsyncTransport for BoundMock {
    fn send(
        &self,
        request: TransportRequest,
    ) -> Pin<Box<dyn Future<Output = Result<TransportResponse, ClientError>> + Send + '_>> {
        if request.head.uri.contains("uploads=") {
            assert_eq!(
                self.count.load(std::sync::atomic::Ordering::SeqCst),
                self.threshold + 1
            );
        }
        self.inner.send(request)
    }
}
#[tokio::test]
async fn initiate_before_reading_more_than_threshold_plus_one() {
    let count = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let mock = Arc::new(BoundMock {
        inner: Mock::default(),
        count: count.clone(),
        threshold: 32,
    });
    let client = mock_client(mock.clone(), 3);
    let (bucket, key) = objects();
    let data = payload(90);
    let reader = CountReader {
        data: data.clone(),
        position: 0,
        count,
        fail_at: None,
    };
    client
        .upload_reader_with_limits(reader, &bucket, &key, &options(), 64, 3)
        .await
        .unwrap();
    assert_upload(&mock.inner.calls.lock().unwrap(), &data, 2, true);
}
#[tokio::test]
async fn reader_error_after_initiation_aborts() {
    let mock = Arc::new(Mock::default());
    let client = mock_client(mock.clone(), 3);
    let (bucket, key) = objects();
    let reader = CountReader {
        data: vec![1; 128],
        position: 0,
        count: Arc::default(),
        fail_at: Some(80),
    };
    assert!(
        client
            .upload_reader_with_limits(reader, &bucket, &key, &options(), 64, 3)
            .await
            .is_err()
    );
    assert!(
        mock.calls
            .lock()
            .unwrap()
            .iter()
            .any(|c| c.head.method == http::Method::DELETE && c.head.uri.contains("uploadId="))
    );
}
#[tokio::test]
async fn connect_timeout_covers_tls_handshake() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!(
        "https://127.0.0.1:{}",
        listener.local_addr().unwrap().port()
    );
    let (accepted_tx, accepted_rx) = tokio::sync::oneshot::channel();
    let (release_tx, release_rx) = tokio::sync::oneshot::channel();
    let server = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        accepted_tx.send(()).unwrap();
        let _ = release_rx.await;
        drop(socket);
    });
    let client = SokoClientBuilder::new(endpoint(&url))
        .max_retries(0)
        .connect_timeout(std::time::Duration::from_millis(80))
        .request_timeout(std::time::Duration::from_secs(5))
        .build()
        .unwrap();
    let (bucket, key) = objects();
    let started = std::time::Instant::now();
    let request = tokio::spawn(async move { client.get_object(&bucket, &key).await });
    tokio::time::timeout(std::time::Duration::from_secs(1), accepted_rx)
        .await
        .unwrap()
        .unwrap();
    let result = tokio::time::timeout(std::time::Duration::from_secs(1), request)
        .await
        .unwrap()
        .unwrap();
    #[rustfmt::skip]
    assert!(matches!(result, Err(ClientError::Transport(message)) if !message.contains("request timed out")));
    assert!(started.elapsed() >= std::time::Duration::from_millis(80));
    release_tx.send(()).unwrap();
    server.await.unwrap();
}
#[tokio::test]
async fn cache_distinguishes_anonymous_from_literal_key_id() {
    let (bucket, key) = objects();
    let dir = tempfile::tempdir().unwrap();
    let anonymous_transport = QueueMock::new(&[(200, b"first")]);
    let anonymous = SokoClientBuilder::new(endpoint("http://localhost"))
        .transport(anonymous_transport)
        .build()
        .unwrap();
    let cache = soko_client::cache::CachedClient::new(anonymous, dir.path().into(), "same".into());
    assert_eq!(
        cache.get_object(&bucket, &key, None).await.unwrap(),
        "first"
    );
    let signed_transport = QueueMock::new(&[(200, b"second")]);
    let signed = SokoClientBuilder::new(endpoint("http://localhost"))
        .transport(signed_transport.clone())
        .credentials(soko_s3_core::types::Credentials {
            access_key_id: "anonymous".into(),
            secret_access_key: "secret".into(),
            session_token: None,
        })
        .build()
        .unwrap();
    let cache = soko_client::cache::CachedClient::new(signed, dir.path().into(), "same".into());
    assert_eq!(
        cache.get_object(&bucket, &key, None).await.unwrap(),
        "second"
    );
    assert!(
        !signed_transport.calls.lock().unwrap()[0]
            .head
            .headers
            .iter()
            .any(|(name, _)| name == "if-none-match")
    );
}
#[tokio::test]
async fn cache_cleans_temporary_files_after_failed_rename() {
    use sha2::{Digest, Sha256};
    let (bucket, key) = objects();
    let dir = tempfile::tempdir().unwrap();
    let mut hash = Sha256::new();
    hash.update([0]);
    for value in ["http://localhost", "scope", "bucket", "key"] {
        hash.update((value.len() as u64).to_be_bytes());
        hash.update(value.as_bytes());
    }
    hash.update([0]);
    let name = hex::encode(hash.finalize());
    std::fs::create_dir(dir.path().join(format!("{name}.meta.json"))).unwrap();
    let mock = QueueMock::new(&[(200, b"body")]);
    let client = mock_client(mock, 3);
    let cache = soko_client::cache::CachedClient::new(client, dir.path().into(), "scope".into());
    assert!(cache.get_object(&bucket, &key, None).await.is_err());
    assert!(std::fs::read_dir(dir.path()).unwrap().all(|entry| {
        !entry
            .unwrap()
            .file_name()
            .to_string_lossy()
            .ends_with(".tmp")
    }));
}
#[tokio::test]
async fn benchmark_rejects_tail_plus_range_without_network() {
    let mock = QueueMock::new(&[]);
    let client = mock_client(mock.clone(), 3);
    let (bucket, key) = objects();
    let config = soko_client::bench::BenchConfig {
        profile: soko_client::bench::BenchProfile::Tail,
        iterations: 1,
        range: Some(RangeSpec::FromStart { first: 0 }),
        chunk_size: 64,
        concurrency: 1,
        tail_bytes: 64,
    };
    assert!(matches!(
        soko_client::bench::run_bench_read(&client, &bucket, &key, &config).await,
        Err(ClientError::InvalidInput(_))
    ));
    assert!(mock.calls.lock().unwrap().is_empty());
}
#[derive(Default)]
struct EmptyObjectMock {
    calls: Mutex<Vec<TransportRequest>>,
}
impl AsyncTransport for EmptyObjectMock {
    fn send(
        &self,
        request: TransportRequest,
    ) -> Pin<Box<dyn Future<Output = Result<TransportResponse, ClientError>> + Send + '_>> {
        Box::pin(async move {
            self.calls.lock().unwrap().push(request);
            Ok(TransportResponse {
                head: HttpResponseHead {
                    status: 200,
                    headers: vec![
                        ("etag".into(), "\"empty\"".into()),
                        ("content-length".into(), "0".into()),
                    ],
                },
                body: Box::pin(Full::new(Bytes::new()).map_err(|never| match never {})),
            })
        })
    }
}
#[tokio::test]
async fn zero_length_sequential_benchmark_pins_etag() {
    let mock = Arc::new(EmptyObjectMock::default());
    let client = mock_client(mock.clone(), 3);
    let (bucket, key) = objects();
    let config = soko_client::bench::BenchConfig {
        profile: soko_client::bench::BenchProfile::Sequential,
        iterations: 1,
        range: None,
        chunk_size: 64,
        concurrency: 1,
        tail_bytes: 64,
    };
    assert_eq!(
        soko_client::bench::run_bench_read(&client, &bucket, &key, &config)
            .await
            .unwrap()
            .bytes_transferred,
        0
    );
    let calls = mock.calls.lock().unwrap();
    assert!(
        calls[1]
            .head
            .headers
            .iter()
            .any(|(name, value)| name == "if-match" && value == "\"empty\"")
    );
}
fn cli_with_response(
    args: &[&str],
    body: &'static str,
    sign: bool,
) -> (std::process::Output, String) {
    cli_with_wire_response(
        args,
        format!(
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nETag: \"tag\"\r\nConnection: close\r\n\r\n{body}",
            body.len()
        ),
        sign,
    )
}
fn cli_with_wire_response(
    args: &[&str],
    response: String,
    sign: bool,
) -> (std::process::Output, String) {
    use std::io::{Read, Write};
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let task = std::thread::spawn(move || {
        let (mut socket, _) = listener.accept().unwrap();
        socket
            .set_read_timeout(Some(std::time::Duration::from_secs(5)))
            .unwrap();
        let mut request = Vec::new();
        while !request.windows(4).any(|w| w == b"\r\n\r\n") {
            let mut bytes = [0; 4096];
            let n = socket.read(&mut bytes).unwrap();
            if n == 0 {
                break;
            }
            request.extend_from_slice(&bytes[..n]);
        }
        socket.write_all(response.as_bytes()).unwrap();
        String::from_utf8(request).unwrap()
    });
    let mut cmd = std::process::Command::new(env!("CARGO_BIN_EXE_soko"));
    cmd.env_remove("AWS_ACCESS_KEY_ID")
        .env_remove("AWS_SECRET_ACCESS_KEY")
        .env_remove("SOKO_ACCESS_KEY_ID")
        .env_remove("SOKO_SECRET_ACCESS_KEY")
        .env("AWS_SESSION_TOKEN", "");
    if sign {
        cmd.env("AWS_ACCESS_KEY_ID", "test")
            .env("AWS_SECRET_ACCESS_KEY", "secret");
    }
    let output = cmd
        .args([
            "--endpoint",
            &format!("http://{address}"),
            "--max-retries",
            "0",
        ])
        .args(args)
        .output()
        .unwrap();
    (output, task.join().unwrap())
}
#[test]
fn cli_ranged_cat_rejects_200_without_stdout() {
    let (output, _) = cli_with_response(
        &["--range", "bytes=0-1", "cat", "s3://bucket/key"],
        "secret",
        false,
    );
    assert_eq!(output.status.code(), Some(1));
    assert!(output.stdout.is_empty());
}
#[test]
fn cli_malformed_xml_exits_one_and_empty_session_token_is_absent() {
    let (output, request) = cli_with_response(&["ls", "s3://bucket/"], "not xml", true);
    assert_eq!(output.status.code(), Some(1));
    assert!(request.to_ascii_lowercase().contains("authorization:"));
    assert!(
        !request
            .to_ascii_lowercase()
            .contains("x-amz-security-token")
    );
}
struct ErrorBody;
impl hyper::body::Body for ErrorBody {
    type Data = Bytes;
    type Error = ClientError;
    fn poll_frame(
        self: Pin<&mut Self>,
        _: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Option<Result<hyper::body::Frame<Bytes>, ClientError>>> {
        std::task::Poll::Ready(Some(Err(ClientError::Transport(
            "injected body error".into(),
        ))))
    }
}
#[derive(Default)]
struct RetryDownloadMock {
    requests: std::sync::atomic::AtomicUsize,
}
impl AsyncTransport for RetryDownloadMock {
    fn send(
        &self,
        request: TransportRequest,
    ) -> Pin<Box<dyn Future<Output = Result<TransportResponse, ClientError>> + Send + '_>> {
        Box::pin(async move {
            let index = self
                .requests
                .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            let body: soko_client::BoxByteStream = if index == 1 {
                Box::pin(ErrorBody)
            } else {
                Box::pin(
                    Full::new(if request.head.method == http::Method::HEAD {
                        Bytes::new()
                    } else {
                        Bytes::from_static(b"data")
                    })
                    .map_err(|never| match never {}),
                )
            };
            Ok(TransportResponse {
                head: HttpResponseHead {
                    status: 200,
                    headers: vec![
                        ("etag".into(), "\"v1\"".into()),
                        ("content-length".into(), "4".into()),
                    ],
                },
                body,
            })
        })
    }
}
#[tokio::test]
async fn download_retries_after_body_error() {
    let mock = Arc::new(RetryDownloadMock::default());
    let client = mock_client(mock.clone(), 0);
    let (bucket, key) = objects();
    let dir = tempfile::tempdir().unwrap();
    let dest = dir.path().join("download");
    let options = soko_client::download::DownloadOptions {
        max_retries: 1,
        retry_on_etag_change: true,
        ..Default::default()
    };
    client
        .download_file(&bucket, &key, &dest, &options)
        .await
        .unwrap();
    assert_eq!(std::fs::read(dest).unwrap(), b"data");
    assert_eq!(mock.requests.load(std::sync::atomic::Ordering::SeqCst), 4);
}
#[test]
fn cli_reports_object_relative_missing_range_after_stream_failure() {
    let response = "HTTP/1.1 206 Partial Content\r\nContent-Length: 4\r\nContent-Range: bytes 5-8/9\r\nConnection: close\r\n\r\nab".to_string();
    let (output, _) = cli_with_wire_response(
        &["--range", "bytes=5-8", "cat", "s3://bucket/key"],
        response,
        false,
    );
    assert_eq!(output.status.code(), Some(1));
    assert_eq!(output.stdout, b"ab");
    assert!(String::from_utf8_lossy(&output.stderr).contains("key at bytes 7-8"));
}
#[tokio::test]
async fn gigabyte_threshold_rejected_before_stream_read() {
    let count = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let reader = CountReader {
        data: vec![1],
        position: 0,
        count: count.clone(),
        fail_at: None,
    };
    let mock = Arc::new(Mock::default());
    let client = mock_client(mock.clone(), 3);
    let (bucket, key) = objects();
    let options = UploadOptions {
        multipart_threshold: 1 << 30,
        part_size: 8 << 20,
        concurrency: 1,
        content_type: None,
    };
    assert!(matches!(
        client.upload_reader(reader, &bucket, &key, &options).await,
        Err(ClientError::InvalidInput(_))
    ));
    assert_eq!(count.load(std::sync::atomic::Ordering::SeqCst), 0);
    assert!(mock.calls.lock().unwrap().is_empty());
}
#[test]
fn cli_lists_all_pages_for_default_bucket() {
    use std::io::{Read, Write};
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server = std::thread::spawn(move || {
        let mut requests = Vec::new();
        for (name, truncated, token) in [
            (
                "first",
                "true",
                "<NextContinuationToken>next</NextContinuationToken>",
            ),
            ("second", "false", ""),
        ] {
            let (mut socket, _) = listener.accept().unwrap();
            let mut request = Vec::new();
            while !request.windows(4).any(|w| w == b"\r\n\r\n") {
                let mut buf = [0; 4096];
                let n = socket.read(&mut buf).unwrap();
                if n == 0 {
                    break;
                }
                request.extend_from_slice(&buf[..n]);
            }
            requests.push(String::from_utf8(request).unwrap());
            let body = format!(
                "<ListBucketResult><Name>bucket</Name><MaxKeys>1</MaxKeys><IsTruncated>{truncated}</IsTruncated>{token}<Contents><Key>{name}</Key><LastModified>date</LastModified><ETag>tag</ETag><Size>1</Size></Contents></ListBucketResult>"
            );
            write!(
                socket,
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            )
            .unwrap();
        }
        requests
    });
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_soko"))
        .env_remove("AWS_ACCESS_KEY_ID")
        .env_remove("AWS_SECRET_ACCESS_KEY")
        .env_remove("SOKO_ACCESS_KEY_ID")
        .env_remove("SOKO_SECRET_ACCESS_KEY")
        .args([
            "--endpoint",
            &format!("http://{address}"),
            "--max-retries",
            "0",
            "--bucket",
            "bucket",
            "ls",
        ])
        .output()
        .unwrap();
    let requests = server.join().unwrap();
    assert_eq!(
        output.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(output.stdout, b"first\nsecond\n");
    assert!(requests[1].contains("continuation-token=next"));
}
#[rustfmt::skip]
#[test]
fn cli_ranged_cat_validates_framing_before_and_during_output() {
    let args = ["--range", "bytes=5-8", "cat", "s3://bucket/key"]; let cases = [
        ("Content-Range: ByTeS \t5-8/9\r\nContent-Length: 4\r\n", "abcd", 0, "abcd"),
        ("Content-Range: bytes 5-8/9\r\nContent-Range: bytes 5-8/9\r\nContent-Length: 4\r\n", "abcd", 1, ""),
        ("Content-Range: bytes 4-7/9\r\nContent-Length: 4\r\n", "abcd", 1, ""),
        ("Content-Range: bytes 5-8/9\r\nContent-Length: 3\r\n", "abc", 1, ""), ("Content-Range: bytes 5-8/9\r\nContent-Length: 4x\r\n", "abcd", 1, ""),
        ("Content-Range: bytes 5-8/9\r\nContent-Length: 4\r\nContent-Length: 4\r\n", "abcd", 1, ""),
        ("Content-Range: bytes 5-8/9\r\nTransfer-Encoding: chunked\r\n", "2\r\nab\r\n0\r\n\r\n", 1, "ab"),
        ("Content-Range: bytes 5-8/9\r\nTransfer-Encoding: chunked\r\n", "5\r\nabcde\r\n0\r\n\r\n", 1, ""),
    ];
    for (headers, body, code, stdout) in cases {
        let wire = format!("HTTP/1.1 206 Partial Content\r\n{headers}Connection: close\r\n\r\n{body}"); let (output, _) = cli_with_wire_response(&args, wire, false);
        assert_eq!(output.status.code(), Some(code), "headers={headers:?}: {}", String::from_utf8_lossy(&output.stderr));
        assert_eq!(output.stdout, stdout.as_bytes(), "headers={headers:?}"); if headers.contains("chunked") { let expected = if body.starts_with('2') { "key at bytes 7-8" } else { "key at bytes 9-9" }; assert!(String::from_utf8_lossy(&output.stderr).contains(expected)); }
    }
}
#[cfg(unix)]
#[rustfmt::skip]
#[test]
fn cli_put_stdin_accepts_socketpair() {
    use std::io::{Read, Write}; use std::os::{fd::OwnedFd, unix::net::UnixStream};
    let (reader, mut writer) = UnixStream::pair().unwrap(); writer.write_all(b"socket payload").unwrap(); writer.shutdown(std::net::Shutdown::Write).unwrap();
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap(); listener.set_nonblocking(true).unwrap(); let address = listener.local_addr().unwrap();
    let server = std::thread::spawn(move || {
        // The CLI child can take several seconds to start and connect on a loaded machine.
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(60);
        let mut socket = loop { match listener.accept() { Ok((socket, _)) => break socket, Err(e) if e.kind() == std::io::ErrorKind::WouldBlock && std::time::Instant::now() < deadline => std::thread::sleep(std::time::Duration::from_millis(5)), Err(e) => panic!("accept: {e}") } };
        socket.set_nonblocking(false).unwrap(); socket.set_read_timeout(Some(std::time::Duration::from_secs(60))).unwrap(); let mut data = Vec::new();
        while !data.windows(4).any(|w| w == b"\r\n\r\n") { let mut b=[0;4096]; let n=socket.read(&mut b).unwrap(); assert!(n>0); data.extend_from_slice(&b[..n]); }
        let start = data.windows(4).position(|w| w == b"\r\n\r\n").unwrap() + 4; while data.len() - start < 14 { let mut b=[0;4096]; let n=socket.read(&mut b).unwrap(); assert!(n>0); data.extend_from_slice(&b[..n]); }
        socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").unwrap(); data[start..].to_vec()
    });
    let fd: OwnedFd = reader.into(); let output = std::process::Command::new(env!("CARGO_BIN_EXE_soko"))
        .env_remove("AWS_ACCESS_KEY_ID").env_remove("AWS_SECRET_ACCESS_KEY").env_remove("SOKO_ACCESS_KEY_ID").env_remove("SOKO_SECRET_ACCESS_KEY")
        .stdin(std::process::Stdio::from(fd)).args(["--endpoint", &format!("http://{address}"), "--max-retries", "0", "put", "-", "s3://bucket/key"]).output().unwrap();
    assert_eq!(output.status.code(), Some(0), "{}", String::from_utf8_lossy(&output.stderr)); assert_eq!(server.join().unwrap(), b"socket payload");
}
