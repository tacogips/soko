use std::sync::Arc;

use bytes::Bytes;
use soko_client::{
    ClientError, SokoClient, SokoClientBuilder, cache::CachedClient, download::DownloadOptions,
    reader::AsyncObjectReader, upload::UploadOptions,
};
use soko_s3_core::{
    range_plan::CoalesceConfig,
    types::{
        AddressingMode, BucketName, BucketScope, Capabilities, Credentials, EndpointConfig,
        KeyEntry, ObjectKey,
    },
};
use soko_server::{
    config::ServerConfig,
    server::{RunningServer, start_server},
};
use soko_storage::{StorageConfig, StorageEngine};

async fn fixture() -> (tempfile::TempDir, RunningServer, SokoClient) {
    let dir = tempfile::tempdir().expect("tempdir");
    let engine =
        Arc::new(StorageEngine::open(StorageConfig::new(dir.path().into())).expect("storage"));
    let mut config = ServerConfig {
        listen: "127.0.0.1:0".parse().expect("address"),
        ..ServerConfig::default()
    };
    config.keys.insert(
        "test-key".into(),
        KeyEntry {
            access_key_id: "test-key".into(),
            secret_access_key: "test-secret".into(),
            caps: Capabilities {
                can_read: true,
                can_write: true,
                can_delete: true,
                can_list: true,
                can_admin: true,
            },
            scope: BucketScope::All,
        },
    );
    let server = start_server(config, engine).await.expect("server");
    let client = SokoClientBuilder::new(EndpointConfig {
        endpoint_url: format!("http://{}", server.addr),
        region: "us-east-1".into(),
        addressing: AddressingMode::PathStyle,
    })
    .credentials(Credentials {
        access_key_id: "test-key".into(),
        secret_access_key: "test-secret".into(),
        session_token: None,
    })
    .build()
    .expect("client");
    (dir, server, client)
}

#[tokio::test]
async fn signed_sdk_crud_copy_and_batch_delete() {
    let (_dir, server, client) = fixture().await;
    let source = BucketName::new("source-bucket").unwrap();
    let dest = BucketName::new("destination-bucket").unwrap();
    let key = ObjectKey::new("prefix/object").unwrap();
    let copy = ObjectKey::new("copied").unwrap();
    client.create_bucket(&source).await.unwrap();
    client.create_bucket(&dest).await.unwrap();
    client.head_bucket(&source).await.unwrap();
    assert!(
        String::from_utf8_lossy(&client.list_buckets().await.unwrap()).contains("source-bucket")
    );
    client
        .put_object(&source, &key, Bytes::from_static(b"payload"))
        .await
        .unwrap();
    assert_eq!(
        client
            .head_object(&source, &key)
            .await
            .unwrap()
            .content_length,
        Some(7)
    );
    assert_eq!(client.get_object(&source, &key).await.unwrap(), "payload");
    let unauthorized = SokoClientBuilder::new(EndpointConfig {
        endpoint_url: format!("http://{}", server.addr),
        region: "us-east-1".into(),
        addressing: AddressingMode::PathStyle,
    })
    .credentials(Credentials {
        access_key_id: "test-key".into(),
        secret_access_key: "wrong-secret".into(),
        session_token: None,
    })
    .build()
    .unwrap();
    assert!(
        matches!(unauthorized.get_object(&source, &key).await, Err(ClientError::S3(error)) if error.status == 403)
    );
    assert!(
        String::from_utf8_lossy(&client.list_objects_v2(&source, "prefix/").await.unwrap())
            .contains("prefix/object")
    );
    client
        .copy_object(&source, &key, &dest, &copy)
        .await
        .unwrap();
    assert_eq!(client.get_object(&dest, &copy).await.unwrap(), "payload");
    let deleted = client
        .delete_objects(&source, vec!["prefix/object".into()])
        .await
        .unwrap();
    assert!(String::from_utf8_lossy(&deleted).contains("prefix/object"));
    client.delete_object(&dest, &copy).await.unwrap();
    client.delete_bucket(&source).await.unwrap();
    client.delete_bucket(&dest).await.unwrap();
    let readonly = SokoClientBuilder::new(EndpointConfig {
        endpoint_url: format!("http://{}", server.addr),
        region: "us-east-1".into(),
        addressing: AddressingMode::PathStyle,
    })
    .read_only()
    .build()
    .unwrap();
    assert!(matches!(
        readonly.create_bucket(&source).await,
        Err(ClientError::CapabilityDenied(_))
    ));
    server.shutdown().await.unwrap();
}

#[tokio::test]
async fn live_multipart_download_reader_and_cache() {
    let (dir, server, client) = fixture().await;
    let bucket = BucketName::new("large-bucket").unwrap();
    let key = ObjectKey::new("large").unwrap();
    client.create_bucket(&bucket).await.unwrap();
    let data: Vec<u8> = (0..12 * 1024 * 1024).map(|n| (n % 251) as u8).collect();
    let input = dir.path().join("input");
    let output = dir.path().join("output");
    tokio::fs::write(&input, &data).await.unwrap();
    let upload = UploadOptions {
        part_size: 5 * 1024 * 1024,
        multipart_threshold: 4 * 1024 * 1024,
        concurrency: 2,
        ..UploadOptions::default()
    };
    client
        .upload_file(&input, &bucket, &key, &upload)
        .await
        .unwrap();
    assert!(
        client
            .head_object(&bucket, &key)
            .await
            .unwrap()
            .etag
            .unwrap()
            .opaque_tag
            .ends_with("-3")
    );
    let download = DownloadOptions {
        chunk_size: 2 * 1024 * 1024,
        parallel_threshold: 4 * 1024 * 1024,
        concurrency: 4,
        ..DownloadOptions::default()
    };
    client
        .download_file(&bucket, &key, &output, &download)
        .await
        .unwrap();
    assert_eq!(tokio::fs::read(&output).await.unwrap(), data);
    assert!(std::fs::read_dir(dir.path()).unwrap().all(|entry| {
        !entry
            .unwrap()
            .file_name()
            .to_string_lossy()
            .contains(".soko-part-")
    }));
    let mut reader = AsyncObjectReader::open(
        client.clone(),
        bucket.clone(),
        key.clone(),
        CoalesceConfig {
            gap_bytes: 0,
            max_merged_span_bytes: 1024,
            max_overfetch_bytes: 0,
        },
    )
    .await
    .unwrap();
    let ranges = reader
        .read_ranges_batch(&[(0, 8), (4, 8), (0, 8)])
        .await
        .unwrap();
    assert_eq!(&ranges[0][..], &data[0..8]);
    assert_eq!(&ranges[1][..], &data[4..12]);
    assert_eq!(ranges[0], ranges[2]);
    assert_eq!(
        &reader.prefetch_tail(16).await.unwrap()[..],
        &data[data.len() - 16..]
    );
    let cache = CachedClient::new(client, dir.path().join("cache"), "test-scope".into());
    assert_eq!(
        &cache
            .get_object(&bucket, &key, Some((0, 15)))
            .await
            .unwrap()[..],
        &data[..16]
    );
    assert_eq!(
        &cache
            .get_object(&bucket, &key, Some((0, 15)))
            .await
            .unwrap()[..],
        &data[..16]
    );
    server.shutdown().await.unwrap();
}

#[tokio::test]
async fn presigned_get_ranges_and_conditionals_on_live_server() {
    use http::{Method, Request, StatusCode, header};
    use http_body_util::{BodyExt, Empty};
    use hyper::client::conn::http1;
    use hyper_util::rt::TokioIo;

    let (_dir, server, client) = fixture().await;
    let bucket = BucketName::new("range-bucket").unwrap();
    let key = ObjectKey::new("item").unwrap();
    client.create_bucket(&bucket).await.unwrap();
    client
        .put_object(&bucket, &key, Bytes::from_static(b"0123456789"))
        .await
        .unwrap();
    let url = client
        .presign_url(Method::GET, &bucket, &key, 3600)
        .unwrap();
    let uri: http::Uri = url.parse().unwrap();
    let path = uri.path_and_query().unwrap().as_str();
    let stream = tokio::net::TcpStream::connect(server.addr).await.unwrap();
    let (mut connection, driver) = http1::handshake(TokioIo::new(stream)).await.unwrap();
    let driver = tokio::spawn(driver);
    let request = |extra: Option<(&str, &str)>| {
        let mut builder = Request::builder()
            .method(Method::GET)
            .uri(path)
            .header(header::HOST, server.addr.to_string());
        if let Some((name, value)) = extra {
            builder = builder.header(name, value);
        }
        builder.body(Empty::<Bytes>::new()).unwrap()
    };
    let response = connection
        .send_request(request(Some(("range", "bytes=0-3"))))
        .await
        .unwrap();
    assert_eq!(response.status(), StatusCode::PARTIAL_CONTENT);
    assert_eq!(response.headers()[header::CONTENT_RANGE], "bytes 0-3/10");
    let etag = response.headers()[header::ETAG]
        .to_str()
        .unwrap()
        .to_owned();
    assert_eq!(
        response.into_body().collect().await.unwrap().to_bytes(),
        "0123"
    );
    let response = connection
        .send_request(request(Some(("range", "bytes=100-"))))
        .await
        .unwrap();
    assert_eq!(response.status(), StatusCode::RANGE_NOT_SATISFIABLE);
    response.into_body().collect().await.unwrap();
    for (range, status, body) in [
        ("bytes=5-", StatusCode::PARTIAL_CONTENT, "56789"),
        ("bytes=-3", StatusCode::PARTIAL_CONTENT, "789"),
        ("bytes=8-3", StatusCode::RANGE_NOT_SATISFIABLE, ""),
        ("bytes=bad", StatusCode::OK, "0123456789"),
        ("bytes=0-1,3-4", StatusCode::OK, "0123456789"),
    ] {
        let response = connection
            .send_request(request(Some(("range", range))))
            .await
            .unwrap();
        assert_eq!(response.status(), status);
        let bytes = response.into_body().collect().await.unwrap().to_bytes();
        if status != StatusCode::RANGE_NOT_SATISFIABLE {
            assert_eq!(bytes, body);
        }
    }
    let response = connection
        .send_request(request(Some(("if-none-match", &etag))))
        .await
        .unwrap();
    assert_eq!(response.status(), StatusCode::NOT_MODIFIED);
    assert!(
        response
            .into_body()
            .collect()
            .await
            .unwrap()
            .to_bytes()
            .is_empty()
    );
    let response = connection
        .send_request(request(Some(("if-match", "\"different\""))))
        .await
        .unwrap();
    assert_eq!(response.status(), StatusCode::PRECONDITION_FAILED);
    response.into_body().collect().await.unwrap();
    let response = connection
        .send_request(
            Request::builder()
                .method(Method::GET)
                .uri(path)
                .header(header::HOST, server.addr.to_string())
                .header(header::RANGE, "bytes=0-3")
                .header(header::IF_RANGE, &etag)
                .body(Empty::<Bytes>::new())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(response.status(), StatusCode::PARTIAL_CONTENT);
    assert_eq!(
        response.into_body().collect().await.unwrap().to_bytes(),
        "0123"
    );
    drop(connection);
    driver.await.unwrap().unwrap();
    server.shutdown().await.unwrap();
}

struct ObservedTransport {
    inner: soko_client::transport::HyperTransport,
    overwrite: tokio::sync::Mutex<Option<(SokoClient, BucketName, ObjectKey, Bytes)>>,
    precondition_failures: std::sync::atomic::AtomicUsize,
    not_modified: std::sync::atomic::AtomicUsize,
}

impl soko_client::AsyncTransport for ObservedTransport {
    fn send(
        &self,
        request: soko_client::TransportRequest,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<Output = Result<soko_client::TransportResponse, ClientError>>
                + Send
                + '_,
        >,
    > {
        Box::pin(async move {
            if request
                .head
                .headers
                .iter()
                .any(|(name, _)| name.eq_ignore_ascii_case("range"))
            {
                let mut overwrite = self.overwrite.lock().await;
                if let Some((client, bucket, key, data)) = overwrite.take() {
                    client.put_object(&bucket, &key, data).await?;
                }
            }
            let response = self.inner.send(request).await?;
            match response.head.status {
                412 => {
                    self.precondition_failures
                        .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                }
                304 => {
                    self.not_modified
                        .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                }
                _ => {}
            }
            Ok(response)
        })
    }
}

#[tokio::test]
async fn live_parallel_overwrite_retries_and_cache_observes_304() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    let (dir, server, writer) = fixture().await;
    let bucket = BucketName::new("retry-bucket").unwrap();
    let key = ObjectKey::new("object").unwrap();
    writer.create_bucket(&bucket).await.unwrap();
    let initial = Bytes::from(vec![b'a'; 2 * 1024 * 1024]);
    let replacement = Bytes::from(vec![b'b'; 2 * 1024 * 1024]);
    writer.put_object(&bucket, &key, initial).await.unwrap();
    let transport = Arc::new(ObservedTransport {
        inner: soko_client::transport::HyperTransport::new(8),
        overwrite: tokio::sync::Mutex::new(Some((
            writer,
            bucket.clone(),
            key.clone(),
            replacement.clone(),
        ))),
        precondition_failures: AtomicUsize::new(0),
        not_modified: AtomicUsize::new(0),
    });
    let client = SokoClientBuilder::new(EndpointConfig {
        endpoint_url: format!("http://{}", server.addr),
        region: "us-east-1".into(),
        addressing: AddressingMode::PathStyle,
    })
    .credentials(Credentials {
        access_key_id: "test-key".into(),
        secret_access_key: "test-secret".into(),
        session_token: None,
    })
    .transport(transport.clone())
    .build()
    .unwrap();
    let output = dir.path().join("retry-output");
    tokio::fs::write(&output, b"old destination").await.unwrap();
    let options = DownloadOptions {
        chunk_size: 512 * 1024,
        parallel_threshold: 1,
        concurrency: 4,
        ..DownloadOptions::default()
    };
    client
        .download_file(&bucket, &key, &output, &options)
        .await
        .unwrap();
    assert!(transport.precondition_failures.load(Ordering::SeqCst) > 0);
    assert_eq!(tokio::fs::read(&output).await.unwrap(), replacement);
    assert!(std::fs::read_dir(dir.path()).unwrap().all(|entry| {
        !entry
            .unwrap()
            .file_name()
            .to_string_lossy()
            .contains(".soko-part-")
    }));
    let cache = CachedClient::new(
        client,
        dir.path().join("observed-cache"),
        "test-scope".into(),
    );
    assert_eq!(
        cache
            .get_object(&bucket, &key, Some((0, 15)))
            .await
            .unwrap(),
        replacement.slice(..16)
    );
    assert_eq!(
        cache
            .get_object(&bucket, &key, Some((0, 15)))
            .await
            .unwrap(),
        replacement.slice(..16)
    );
    assert!(transport.not_modified.load(Ordering::SeqCst) > 0);
    server.shutdown().await.unwrap();
}

#[tokio::test]
async fn fixed_clock_presign_put_policy_and_head_reuse() {
    use http::{Method, Request, StatusCode, header};
    use http_body_util::{BodyExt, Full};
    use hyper::client::conn::http1;
    use hyper_util::rt::TokioIo;
    use soko_s3_core::types::Timestamp;
    use std::sync::atomic::{AtomicI64, Ordering};

    const NOW: i64 = 1_445_412_480;
    for allow_unsigned in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let engine = Arc::new(StorageEngine::open(StorageConfig::new(dir.path().into())).unwrap());
        engine.create_bucket("clock-bucket", false).unwrap();
        let mut config = ServerConfig {
            listen: "127.0.0.1:0".parse().unwrap(),
            allow_unsigned_payload: allow_unsigned,
            ..ServerConfig::default()
        };
        config.add_bootstrap_key("test-key".into(), "test-secret".into());
        let time = Arc::new(AtomicI64::new(NOW));
        let server_time = time.clone();
        let server = soko_server::server::start_server_with_clock(
            config,
            engine,
            Arc::new(move || Timestamp(server_time.load(Ordering::SeqCst))),
        )
        .await
        .unwrap();
        let client = SokoClientBuilder::new(EndpointConfig {
            endpoint_url: format!("http://{}", server.addr),
            region: "us-east-1".into(),
            addressing: AddressingMode::PathStyle,
        })
        .credentials(Credentials {
            access_key_id: "test-key".into(),
            secret_access_key: "test-secret".into(),
            session_token: None,
        })
        .clock(Arc::new(|| Timestamp(NOW)))
        .build()
        .unwrap();
        let bucket = BucketName::new("clock-bucket").unwrap();
        let key = ObjectKey::new("item").unwrap();
        client
            .put_object(&bucket, &key, Bytes::from_static(b"data"))
            .await
            .unwrap();
        let stream = tokio::net::TcpStream::connect(server.addr).await.unwrap();
        let (mut connection, driver) = http1::handshake(TokioIo::new(stream)).await.unwrap();
        let driver = tokio::spawn(driver);
        let request = |method, path: &str, body| {
            Request::builder()
                .method(method)
                .uri(path)
                .header(header::HOST, server.addr.to_string())
                .body(Full::new(body))
                .unwrap()
        };
        for (expires, offset, expected) in [
            (3600, 1800, StatusCode::OK),
            (60, 61, StatusCode::FORBIDDEN),
        ] {
            let url = client
                .presign_url(Method::GET, &bucket, &key, expires)
                .unwrap();
            let uri: http::Uri = url.parse().unwrap();
            time.store(NOW + offset, Ordering::SeqCst);
            let response = connection
                .send_request(request(
                    Method::GET,
                    uri.path_and_query().unwrap().as_str(),
                    Bytes::new(),
                ))
                .await
                .unwrap();
            assert_eq!(response.status(), expected);
            let body = response.into_body().collect().await.unwrap().to_bytes();
            if expected == StatusCode::OK {
                assert_eq!(body, "data");
            }
        }
        time.store(NOW, Ordering::SeqCst);
        let missing = ObjectKey::new("missing").unwrap();
        let head_url: http::Uri = client
            .presign_url(Method::HEAD, &bucket, &missing, 3600)
            .unwrap()
            .parse()
            .unwrap();
        let response = connection
            .send_request(request(
                Method::HEAD,
                head_url.path_and_query().unwrap().as_str(),
                Bytes::new(),
            ))
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::NOT_FOUND);
        assert!(
            response
                .into_body()
                .collect()
                .await
                .unwrap()
                .to_bytes()
                .is_empty()
        );
        let response = connection
            .send_request(request(Method::HEAD, "/clock-bucket/item", Bytes::new()))
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::FORBIDDEN);
        assert!(
            response
                .into_body()
                .collect()
                .await
                .unwrap()
                .to_bytes()
                .is_empty()
        );
        let url: http::Uri = client
            .presign_url(Method::GET, &bucket, &key, 3600)
            .unwrap()
            .parse()
            .unwrap();
        let response = connection
            .send_request(request(
                Method::GET,
                url.path_and_query().unwrap().as_str(),
                Bytes::new(),
            ))
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(
            response.into_body().collect().await.unwrap().to_bytes(),
            "data"
        );
        let put: http::Uri = client
            .presign_url(Method::PUT, &bucket, &key, 3600)
            .unwrap()
            .parse()
            .unwrap();
        let response = connection
            .send_request(request(
                Method::PUT,
                put.path_and_query().unwrap().as_str(),
                Bytes::from_static(b"updated"),
            ))
            .await
            .unwrap();
        assert_eq!(
            response.status(),
            if allow_unsigned {
                StatusCode::OK
            } else {
                StatusCode::FORBIDDEN
            }
        );
        response.into_body().collect().await.unwrap();
        if allow_unsigned {
            assert_eq!(client.get_object(&bucket, &key).await.unwrap(), "updated");
        }
        drop(connection);
        driver.await.unwrap().unwrap();
        server.shutdown().await.unwrap();
    }
}

async fn signed_wire(
    addr: std::net::SocketAddr,
    method: http::Method,
    path: &str,
    body: Bytes,
    headers: &[(&str, &str)],
) -> (soko_s3_core::types::HttpResponseHead, Bytes) {
    use sha2::{Digest, Sha256};
    use soko_client::AsyncTransport;
    use soko_s3_core::{
        sigv4::{PayloadHashMode, sign_request},
        types::{HttpRequestHead, Timestamp},
    };
    let seconds = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs() as i64;
    let mut head = HttpRequestHead {
        method,
        uri: format!("http://{addr}{path}"),
        headers: vec![("host".into(), addr.to_string())],
    };
    head.headers.extend(
        headers
            .iter()
            .map(|(name, value)| ((*name).into(), (*value).into())),
    );
    sign_request(
        &mut head,
        &Credentials {
            access_key_id: "test-key".into(),
            secret_access_key: "test-secret".into(),
            session_token: None,
        },
        "us-east-1",
        &PayloadHashMode::ExactSha256(hex::encode(Sha256::digest(&body))),
        Timestamp(seconds),
    )
    .unwrap();
    soko_client::transport::HyperTransport::new(1)
        .send(soko_client::TransportRequest { head, body })
        .await
        .unwrap()
        .bytes()
        .await
        .unwrap()
}

#[tokio::test]
async fn live_range_listing_and_multipart_abort_edges() {
    use http::Method;
    let (dir, server, client) = fixture().await;
    macro_rules! wire {
        ($method:expr, $path:expr) => {
            signed_wire(server.addr, $method, $path, Bytes::new(), &[]).await
        };
        ($method:expr, $path:expr, $body:expr, $headers:expr) => {
            signed_wire(server.addr, $method, $path, $body, $headers).await
        };
    }
    let bucket = BucketName::new("edge-bucket").unwrap();
    let key = ObjectKey::new("item").unwrap();
    let empty = ObjectKey::new("empty").unwrap();
    client.create_bucket(&bucket).await.unwrap();
    client
        .put_object(&bucket, &empty, Bytes::new())
        .await
        .unwrap();
    let (head, _) = wire!(
        Method::GET,
        "/edge-bucket/empty",
        Bytes::new(),
        &[("range", "bytes=0-0")]
    );
    assert_eq!(head.status, 416);
    let mut same_second = None;
    for _ in 0..3 {
        client
            .put_object(&bucket, &key, Bytes::from_static(b"first"))
            .await
            .unwrap();
        let (head, _) = wire!(Method::HEAD, "/edge-bucket/item");
        let date = head
            .headers
            .iter()
            .find(|(k, _)| k == "last-modified")
            .unwrap()
            .1
            .clone();
        client
            .put_object(&bucket, &key, Bytes::from_static(b"second"))
            .await
            .unwrap();
        let (head, _) = wire!(Method::HEAD, "/edge-bucket/item");
        if head
            .headers
            .iter()
            .any(|(k, v)| k == "last-modified" && v == &date)
        {
            same_second = Some(date);
            break;
        }
    }
    let date = same_second.expect("same-second overwrite");
    let (head, body) = wire!(
        Method::GET,
        "/edge-bucket/item",
        Bytes::new(),
        &[("range", "bytes=0-1"), ("if-range", &date)]
    );
    assert_eq!(head.status, 200);
    assert_eq!(body, "second");
    for name in ["dir/a", "dir/b", "other"] {
        client
            .put_object(
                &bucket,
                &ObjectKey::new(name).unwrap(),
                Bytes::from_static(b"x"),
            )
            .await
            .unwrap();
    }
    let (head, body) = wire!(
        Method::GET,
        "/edge-bucket?list-type=2&delimiter=%2F&prefix=dir%2F&max-keys=1"
    );
    assert_eq!(head.status, 200);
    let text = String::from_utf8(body.to_vec()).unwrap();
    assert!(text.contains("<IsTruncated>true</IsTruncated>"));
    let token = text
        .split("<NextContinuationToken>")
        .nth(1)
        .unwrap()
        .split("</NextContinuationToken>")
        .next()
        .unwrap();
    let path =
        format!("/edge-bucket?list-type=2&prefix=dir%2F&max-keys=1&continuation-token={token}");
    let (head, body) = wire!(Method::GET, &path);
    assert_eq!(head.status, 200);
    assert!(String::from_utf8_lossy(&body).contains("dir/b"));
    let (head, body) = wire!(Method::GET, "/edge-bucket?list-type=2&delimiter=%2F");
    assert_eq!(head.status, 200);
    assert!(String::from_utf8_lossy(&body).contains("<Prefix>dir/</Prefix>"));
    let (head, body) = wire!(Method::POST, "/edge-bucket/abort?uploads=");
    assert_eq!(head.status, 200);
    let upload = soko_s3_core::xml::parse_create_multipart_xml(std::str::from_utf8(&body).unwrap())
        .unwrap()
        .upload_id;
    let path = format!("/edge-bucket/abort?partNumber=1&uploadId={upload}");
    let (head, _) = wire!(Method::PUT, &path, Bytes::from_static(b"part-data"), &[]);
    assert_eq!(head.status, 200);
    let tmp = dir.path().join("tmp");
    assert!(std::fs::read_dir(&tmp).unwrap().next().is_some());
    let abort = format!("/edge-bucket/abort?uploadId={upload}");
    let (head, _) = wire!(Method::DELETE, &abort);
    assert_eq!(head.status, 204);
    let (head, _) = wire!(Method::PUT, &path, Bytes::from_static(b"part-data"), &[]);
    assert_eq!(head.status, 404);
    server.shutdown().await.unwrap();
    let engine = StorageEngine::open(StorageConfig::new(dir.path().into())).unwrap();
    engine.run_gc().unwrap();
    assert!(std::fs::read_dir(&tmp).unwrap().next().is_none());
}

#[tokio::test]
async fn loopback_put_get_download_with_meta_roundtrip() {
    use soko_client::PutObjectOptions;
    let (dir, server, client) = fixture().await;
    let bucket = BucketName::new("meta-bucket").unwrap();
    let key = ObjectKey::new("docs/readme.md").unwrap();
    client.create_bucket(&bucket).await.unwrap();

    let options = PutObjectOptions {
        content_type: Some("text/markdown".into()),
        ..PutObjectOptions::default()
    };
    let put = client
        .put_object_with_options(&bucket, &key, Bytes::from_static(b"# hi"), &options)
        .await
        .unwrap();
    let etag = put.etag.expect("put returns ETag");

    let (meta, body) = client.get_object_with_meta(&bucket, &key).await.unwrap();
    assert_eq!(body.as_ref(), b"# hi");
    assert_eq!(meta.content_type.as_deref(), Some("text/markdown"));
    assert_eq!(meta.etag.as_ref(), Some(&etag));

    let dest = dir.path().join("downloaded.md");
    let (_, dl_meta) = client
        .download_file_with_meta(&bucket, &key, &dest, &DownloadOptions::default())
        .await
        .unwrap();
    assert_eq!(std::fs::read(&dest).unwrap(), b"# hi");
    assert_eq!(dl_meta.content_type.as_deref(), Some("text/markdown"));
    assert_eq!(dl_meta.etag.as_ref(), Some(&etag));

    let big = dir.path().join("big.bin");
    std::fs::write(&big, vec![7_u8; 5_242_880 + 3]).unwrap();
    let multipart = client
        .upload_file_with_output(
            &big,
            &bucket,
            &ObjectKey::new("big.bin").unwrap(),
            &UploadOptions {
                part_size: 5_242_880,
                multipart_threshold: 1,
                concurrency: 2,
                content_type: Some("application/octet-stream".into()),
            },
        )
        .await
        .unwrap();
    let head = client
        .head_object(&bucket, &ObjectKey::new("big.bin").unwrap())
        .await
        .unwrap();
    assert_eq!(multipart.etag, head.etag);
    server.shutdown().await.unwrap();
}
