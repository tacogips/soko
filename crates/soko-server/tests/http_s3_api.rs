use bytes::Bytes;
use http::{Method, Request, StatusCode, header};
use http_body_util::{BodyExt, Full};
use hyper::client::conn::http1;
use hyper_util::rt::TokioIo;
use sha2::{Digest, Sha256};
use soko_s3_core::{
    sigv4::{PayloadHashMode, sign_request},
    types::{BucketScope, Capabilities, Credentials, HttpRequestHead, KeyEntry, Timestamp},
};
use soko_server::{config::ServerConfig, server::start_server_with_clock};
use soko_storage::{StorageConfig, StorageEngine};
use std::sync::Arc;

const NOW: Timestamp = Timestamp(1_445_412_480);
fn credentials() -> Credentials {
    Credentials {
        access_key_id: "test-key".into(),
        secret_access_key: "test-secret".into(),
        session_token: None,
    }
}
fn signed(
    addr: std::net::SocketAddr,
    method: Method,
    path: &str,
    body: &[u8],
    extra: &[(&str, String)],
) -> Request<Full<Bytes>> {
    let mut head = HttpRequestHead {
        method: method.clone(),
        uri: path.into(),
        headers: vec![("host".into(), addr.to_string())],
    };
    head.headers.extend(
        extra
            .iter()
            .map(|(name, value)| ((*name).to_owned(), value.clone())),
    );
    let digest = hex::encode(Sha256::digest(body));
    sign_request(
        &mut head,
        &credentials(),
        "us-east-1",
        &PayloadHashMode::ExactSha256(digest),
        NOW,
    )
    .expect("sign");
    let mut builder = Request::builder().method(method).uri(path);
    for (name, value) in head.headers {
        builder = builder.header(name, value);
    }
    builder
        .body(Full::new(Bytes::copy_from_slice(body)))
        .expect("request")
}

#[tokio::test]
async fn keep_alive_head_and_if_range() {
    let dir = tempfile::tempdir().expect("temporary directory");
    let engine =
        Arc::new(StorageEngine::open(StorageConfig::new(dir.path().into())).expect("storage"));
    engine.create_bucket("photos", false).expect("bucket");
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
    let server = start_server_with_clock(config, engine, Arc::new(|| NOW))
        .await
        .expect("server");
    let stream = tokio::net::TcpStream::connect(server.addr)
        .await
        .expect("connect");
    let (mut client, connection) = http1::handshake(TokioIo::new(stream))
        .await
        .expect("handshake");
    let task = tokio::spawn(connection);
    let head = client
        .send_request(signed(
            server.addr,
            Method::HEAD,
            "/photos/missing",
            b"",
            &[],
        ))
        .await
        .expect("HEAD");
    assert_eq!(head.status(), StatusCode::NOT_FOUND);
    assert!(head.headers().contains_key("x-amz-request-id"));
    assert!(
        head.into_body()
            .collect()
            .await
            .expect("body")
            .to_bytes()
            .is_empty()
    );
    let missing_bucket = client
        .send_request(signed(
            server.addr,
            Method::HEAD,
            "/missing-bucket",
            b"",
            &[],
        ))
        .await
        .expect("HEAD bucket");
    assert_eq!(missing_bucket.status(), StatusCode::NOT_FOUND);
    assert!(missing_bucket.headers().contains_key("x-amz-request-id"));
    assert!(
        missing_bucket
            .into_body()
            .collect()
            .await
            .expect("body")
            .to_bytes()
            .is_empty()
    );
    let missing = client
        .send_request(signed(
            server.addr,
            Method::GET,
            "/photos/missing",
            b"",
            &[],
        ))
        .await
        .expect("GET");
    assert_eq!(missing.status(), StatusCode::NOT_FOUND);
    assert!(
        String::from_utf8_lossy(
            &missing
                .into_body()
                .collect()
                .await
                .expect("body")
                .to_bytes()
        )
        .contains("<Code>NoSuchKey</Code>")
    );
    let mut previous_date = None;
    for _ in 0..3 {
        let first = client
            .send_request(signed(
                server.addr,
                Method::PUT,
                "/photos/item",
                b"ABCD",
                &[],
            ))
            .await
            .expect("first PUT");
        assert_eq!(first.status(), StatusCode::OK);
        first.into_body().collect().await.expect("body");
        let head = client
            .send_request(signed(server.addr, Method::HEAD, "/photos/item", b"", &[]))
            .await
            .expect("first HEAD");
        let date = head.headers()[header::LAST_MODIFIED]
            .to_str()
            .expect("date")
            .to_owned();
        head.into_body().collect().await.expect("body");
        let second = client
            .send_request(signed(
                server.addr,
                Method::PUT,
                "/photos/item",
                b"WXYZ",
                &[],
            ))
            .await
            .expect("second PUT");
        assert_eq!(second.status(), StatusCode::OK);
        let etag = second.headers()[header::ETAG]
            .to_str()
            .expect("ETag")
            .to_owned();
        second.into_body().collect().await.expect("body");
        let head = client
            .send_request(signed(server.addr, Method::HEAD, "/photos/item", b"", &[]))
            .await
            .expect("second HEAD");
        let current = head.headers()[header::LAST_MODIFIED]
            .to_str()
            .expect("date")
            .to_owned();
        head.into_body().collect().await.expect("body");
        if date == current {
            previous_date = Some((date, etag));
            break;
        }
    }
    let (previous_date, etag) = previous_date.expect("same-second overwrite");
    let get = client
        .send_request(signed(
            server.addr,
            Method::GET,
            "/photos/item",
            b"",
            &[("range", "bytes=2-3".into()), ("if-range", etag.clone())],
        ))
        .await
        .expect("range GET");
    assert_eq!(get.status(), StatusCode::PARTIAL_CONTENT);
    assert_eq!(
        &get.into_body().collect().await.expect("body").to_bytes()[..],
        b"YZ"
    );
    let get = client
        .send_request(signed(
            server.addr,
            Method::GET,
            "/photos/item",
            b"",
            &[("range", "bytes=2-3".into()), ("if-range", previous_date)],
        ))
        .await
        .expect("range GET");
    assert_eq!(get.status(), StatusCode::OK);
    assert_eq!(
        &get.into_body().collect().await.expect("body").to_bytes()[..],
        b"WXYZ"
    );
    for (range, expected) in [
        ("bytes=100-200", StatusCode::RANGE_NOT_SATISFIABLE),
        ("items=1-2", StatusCode::OK),
        ("bytes=0-1,2-3", StatusCode::OK),
    ] {
        let response = client
            .send_request(signed(
                server.addr,
                Method::GET,
                "/photos/item",
                b"",
                &[("range", range.into())],
            ))
            .await
            .expect("range");
        assert_eq!(response.status(), expected);
        response.into_body().collect().await.expect("body");
    }
    for (name, value, expected) in [
        ("if-none-match", etag.as_str(), StatusCode::NOT_MODIFIED),
        ("if-match", "\"different\"", StatusCode::PRECONDITION_FAILED),
    ] {
        let response = client
            .send_request(signed(
                server.addr,
                Method::GET,
                "/photos/item",
                b"",
                &[(name, value.into())],
            ))
            .await
            .expect("conditional");
        assert_eq!(response.status(), expected);
        response.into_body().collect().await.expect("body");
    }
    drop(client);
    task.await.expect("connection task").expect("connection");
    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn fixed_clock_presign_expiry_and_header_skew() {
    use soko_s3_core::{
        sigv4::presign_url,
        types::{AddressingMode, BucketName, EndpointConfig, ObjectKey},
    };
    use std::sync::atomic::{AtomicI64, Ordering};
    let dir = tempfile::tempdir().expect("temporary directory");
    let engine =
        Arc::new(StorageEngine::open(StorageConfig::new(dir.path().into())).expect("storage"));
    engine.create_bucket("photos", false).expect("bucket");
    let mut config = ServerConfig {
        listen: "127.0.0.1:0".parse().expect("address"),
        ..ServerConfig::default()
    };
    config.add_bootstrap_key("test-key".into(), "test-secret".into());
    let time = Arc::new(AtomicI64::new(NOW.0));
    let clock = time.clone();
    let server = start_server_with_clock(
        config,
        engine,
        Arc::new(move || Timestamp(clock.load(Ordering::SeqCst))),
    )
    .await
    .expect("server");
    let stream = tokio::net::TcpStream::connect(server.addr)
        .await
        .expect("connect");
    let (mut client, connection) = http1::handshake(TokioIo::new(stream))
        .await
        .expect("handshake");
    let task = tokio::spawn(connection);
    let response = client
        .send_request(signed(
            server.addr,
            Method::PUT,
            "/photos/item",
            b"data",
            &[],
        ))
        .await
        .expect("put");
    assert_eq!(response.status(), StatusCode::OK);
    response.into_body().collect().await.expect("body");
    let endpoint = EndpointConfig {
        endpoint_url: format!("http://{}", server.addr),
        region: "us-east-1".into(),
        addressing: AddressingMode::PathStyle,
    };
    let bucket = BucketName::new("photos").expect("bucket");
    let key = ObjectKey::new("item").expect("key");
    for (expires, offset, expected) in [
        (3600, 1800, StatusCode::OK),
        (60, 61, StatusCode::FORBIDDEN),
    ] {
        let url = presign_url(
            &endpoint,
            &credentials(),
            Method::GET,
            &bucket,
            &key,
            expires,
            NOW,
        )
        .expect("presign");
        let uri: http::Uri = url.parse().expect("URL");
        time.store(NOW.0 + offset, Ordering::SeqCst);
        let request = Request::builder()
            .method(Method::GET)
            .uri(uri.path_and_query().expect("path").as_str())
            .header(header::HOST, server.addr.to_string())
            .body(Full::new(Bytes::new()))
            .expect("request");
        let response = client
            .send_request(request)
            .await
            .expect("presigned request");
        assert_eq!(response.status(), expected);
        response.into_body().collect().await.expect("body");
    }
    time.store(NOW.0 + 901, Ordering::SeqCst);
    let response = client
        .send_request(signed(server.addr, Method::GET, "/photos/item", b"", &[]))
        .await
        .expect("header auth");
    assert_eq!(response.status(), StatusCode::FORBIDDEN);
    assert!(
        String::from_utf8_lossy(
            &response
                .into_body()
                .collect()
                .await
                .expect("body")
                .to_bytes()
        )
        .contains("RequestTimeTooSkewed")
    );
    drop(client);
    task.await.expect("connection task").expect("connection");
    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn multipart_successful_lifecycle() {
    let dir = tempfile::tempdir().expect("temporary directory");
    let engine =
        Arc::new(StorageEngine::open(StorageConfig::new(dir.path().into())).expect("storage"));
    engine.create_bucket("photos", false).expect("bucket");
    let mut config = ServerConfig {
        listen: "127.0.0.1:0".parse().expect("address"),
        ..ServerConfig::default()
    };
    config.add_bootstrap_key("test-key".into(), "test-secret".into());
    let server = start_server_with_clock(config, engine, Arc::new(|| NOW))
        .await
        .expect("server");
    let stream = tokio::net::TcpStream::connect(server.addr)
        .await
        .expect("connect");
    let (mut client, connection) = http1::handshake(TokioIo::new(stream))
        .await
        .expect("handshake");
    let task = tokio::spawn(connection);
    let response = client
        .send_request(signed(
            server.addr,
            Method::POST,
            "/photos/item?uploads",
            b"",
            &[],
        ))
        .await
        .expect("create");
    assert_eq!(response.status(), StatusCode::OK);
    let bytes = response
        .into_body()
        .collect()
        .await
        .expect("body")
        .to_bytes();
    let upload =
        soko_s3_core::xml::parse_create_multipart_xml(std::str::from_utf8(&bytes).expect("UTF-8"))
            .expect("upload XML");
    let path = format!("/photos/item?partNumber=1&uploadId={}", upload.upload_id);
    let response = client
        .send_request(signed(server.addr, Method::PUT, &path, b"payload", &[]))
        .await
        .expect("upload");
    assert_eq!(response.status(), StatusCode::OK);
    let etag = response.headers()[header::ETAG]
        .to_str()
        .expect("ETag")
        .to_owned();
    response.into_body().collect().await.expect("body");
    let xml = soko_s3_core::xml::encode_complete_multipart_request_xml(&[
        soko_s3_core::xml::CompletedPart {
            part_number: 1,
            etag,
        },
    ])
    .expect("XML");
    let completion = format!("/photos/item?uploadId={}", upload.upload_id);
    let body = xml.as_bytes();
    let response = client
        .send_request(signed(server.addr, Method::POST, &completion, body, &[]))
        .await
        .expect("complete");
    assert_eq!(response.status(), StatusCode::OK);
    let bytes = response
        .into_body()
        .collect()
        .await
        .expect("body")
        .to_bytes();
    soko_s3_core::xml::parse_complete_multipart_result_xml(
        200,
        std::str::from_utf8(&bytes).expect("UTF-8"),
    )
    .expect("completed XML");
    let response = client
        .send_request(signed(server.addr, Method::GET, "/photos/item", b"", &[]))
        .await
        .expect("get");
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(
        &response
            .into_body()
            .collect()
            .await
            .expect("body")
            .to_bytes()[..],
        b"payload"
    );
    drop(client);
    task.await.expect("connection task").expect("connection");
    server.shutdown().await.expect("shutdown");
}

fn signed_as(
    addr: std::net::SocketAddr,
    credentials: &Credentials,
    method: Method,
    path: &str,
    body: &[u8],
    extra: &[(&str, String)],
) -> Request<Full<Bytes>> {
    let mut head = HttpRequestHead {
        method: method.clone(),
        uri: path.into(),
        headers: vec![("host".into(), addr.to_string())],
    };
    head.headers.extend(
        extra
            .iter()
            .map(|(name, value)| ((*name).into(), value.clone())),
    );
    sign_request(
        &mut head,
        credentials,
        "us-east-1",
        &PayloadHashMode::ExactSha256(hex::encode(Sha256::digest(body))),
        NOW,
    )
    .expect("sign");
    let mut builder = Request::builder().method(method).uri(path);
    for (name, value) in head.headers {
        builder = builder.header(name, value);
    }
    builder
        .body(Full::new(Bytes::copy_from_slice(body)))
        .expect("request")
}

#[tokio::test]
async fn copy_checks_both_bucket_scopes_and_public_source() {
    let dir = tempfile::tempdir().expect("temporary directory");
    let engine =
        Arc::new(StorageEngine::open(StorageConfig::new(dir.path().into())).expect("storage"));
    engine.create_bucket("private", false).expect("bucket");
    engine.create_bucket("public", true).expect("bucket");
    engine.create_bucket("target", false).expect("bucket");
    let mut config = ServerConfig {
        listen: "127.0.0.1:0".parse().expect("address"),
        ..ServerConfig::default()
    };
    config.add_bootstrap_key("test-key".into(), "test-secret".into());
    config.keys.insert(
        "writer".into(),
        KeyEntry {
            access_key_id: "writer".into(),
            secret_access_key: "writer-secret".into(),
            caps: Capabilities {
                can_write: true,
                ..Capabilities::default()
            },
            scope: BucketScope::AllowList(vec!["target".into()]),
        },
    );
    let server = start_server_with_clock(config, engine, Arc::new(|| NOW))
        .await
        .expect("server");
    let stream = tokio::net::TcpStream::connect(server.addr)
        .await
        .expect("connect");
    let (mut client, connection) = http1::handshake(TokioIo::new(stream))
        .await
        .expect("handshake");
    let task = tokio::spawn(connection);
    for path in ["/private/item", "/public/item"] {
        let response = client
            .send_request(signed(server.addr, Method::PUT, path, b"data", &[]))
            .await
            .expect("put");
        assert_eq!(response.status(), StatusCode::OK);
        response.into_body().collect().await.expect("body");
    }
    let writer = Credentials {
        access_key_id: "writer".into(),
        secret_access_key: "writer-secret".into(),
        session_token: None,
    };
    for (source, expected) in [
        ("/private/item", StatusCode::FORBIDDEN),
        ("/public/item", StatusCode::OK),
    ] {
        let response = client
            .send_request(signed_as(
                server.addr,
                &writer,
                Method::PUT,
                "/target/copy",
                b"",
                &[("x-amz-copy-source", source.into())],
            ))
            .await
            .expect("copy");
        assert_eq!(response.status(), expected);
        response.into_body().collect().await.expect("body");
    }
    let response = client
        .send_request(signed(server.addr, Method::GET, "/target/copy", b"", &[]))
        .await
        .expect("get");
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(
        &response
            .into_body()
            .collect()
            .await
            .expect("body")
            .to_bytes()[..],
        b"data"
    );
    drop(client);
    task.await.expect("connection task").expect("connection");
    server.shutdown().await.expect("shutdown");
}

fn unsigned_put(addr: std::net::SocketAddr, path: &str, body: &[u8]) -> Request<Full<Bytes>> {
    let mut head = HttpRequestHead {
        method: Method::PUT,
        uri: path.into(),
        headers: vec![("host".into(), addr.to_string())],
    };
    sign_request(
        &mut head,
        &credentials(),
        "us-east-1",
        &PayloadHashMode::UnsignedPayload,
        NOW,
    )
    .expect("sign");
    let mut builder = Request::builder().method(Method::PUT).uri(path);
    for (name, value) in head.headers {
        builder = builder.header(name, value);
    }
    builder
        .body(Full::new(Bytes::copy_from_slice(body)))
        .expect("request")
}

#[tokio::test]
async fn put_digest_and_unsigned_policy() {
    for allow_unsigned in [false, true] {
        let dir = tempfile::tempdir().expect("temporary directory");
        let engine =
            Arc::new(StorageEngine::open(StorageConfig::new(dir.path().into())).expect("storage"));
        engine.create_bucket("photos", false).expect("bucket");
        let mut config = ServerConfig {
            listen: "127.0.0.1:0".parse().expect("address"),
            allow_unsigned_payload: allow_unsigned,
            ..ServerConfig::default()
        };
        config.add_bootstrap_key("test-key".into(), "test-secret".into());
        let server = start_server_with_clock(config, engine, Arc::new(|| NOW))
            .await
            .expect("server");
        let stream = tokio::net::TcpStream::connect(server.addr)
            .await
            .expect("connect");
        let (mut client, connection) = http1::handshake(TokioIo::new(stream))
            .await
            .expect("handshake");
        let task = tokio::spawn(connection);
        let (parts, _) =
            signed(server.addr, Method::PUT, "/photos/bad", b"signed", &[]).into_parts();
        let response = client
            .send_request(Request::from_parts(
                parts,
                Full::new(Bytes::from_static(b"wrong!")),
            ))
            .await
            .expect("put");
        assert_eq!(response.status(), StatusCode::BAD_REQUEST);
        response.into_body().collect().await.expect("body");
        let response = client
            .send_request(signed(server.addr, Method::GET, "/photos/bad", b"", &[]))
            .await
            .expect("get");
        assert_eq!(response.status(), StatusCode::NOT_FOUND);
        response.into_body().collect().await.expect("body");
        let response = client
            .send_request(unsigned_put(server.addr, "/photos/unsigned", b"data"))
            .await
            .expect("put");
        assert_eq!(
            response.status(),
            if allow_unsigned {
                StatusCode::OK
            } else {
                StatusCode::FORBIDDEN
            }
        );
        response.into_body().collect().await.expect("body");
        drop(client);
        task.await.expect("connection task").expect("connection");
        server.shutdown().await.expect("shutdown");
    }
}

#[tokio::test]
async fn listing_respects_bucket_scope() {
    let dir = tempfile::tempdir().expect("temporary directory");
    let engine =
        Arc::new(StorageEngine::open(StorageConfig::new(dir.path().into())).expect("storage"));
    engine.create_bucket("photos", false).expect("bucket");
    engine.create_bucket("private", false).expect("bucket");
    let mut config = ServerConfig {
        listen: "127.0.0.1:0".parse().expect("address"),
        ..ServerConfig::default()
    };
    config.add_bootstrap_key("test-key".into(), "test-secret".into());
    config.keys.insert(
        "list-key".into(),
        KeyEntry {
            access_key_id: "list-key".into(),
            secret_access_key: "list-secret".into(),
            caps: Capabilities {
                can_list: true,
                ..Capabilities::default()
            },
            scope: BucketScope::AllowList(vec!["photos".into()]),
        },
    );
    let server = start_server_with_clock(config, engine, Arc::new(|| NOW))
        .await
        .expect("server");
    let stream = tokio::net::TcpStream::connect(server.addr)
        .await
        .expect("connect");
    let (mut client, connection) = http1::handshake(TokioIo::new(stream))
        .await
        .expect("handshake");
    let task = tokio::spawn(connection);
    let response = client
        .send_request(signed(
            server.addr,
            Method::PUT,
            "/photos/item",
            b"data",
            &[],
        ))
        .await
        .expect("put");
    assert_eq!(response.status(), StatusCode::OK);
    response.into_body().collect().await.expect("body");
    let list_credentials = Credentials {
        access_key_id: "list-key".into(),
        secret_access_key: "list-secret".into(),
        session_token: None,
    };
    let response = client
        .send_request(signed_as(
            server.addr,
            &list_credentials,
            Method::GET,
            "/",
            b"",
            &[],
        ))
        .await
        .expect("list buckets");
    assert_eq!(response.status(), StatusCode::OK);
    let bytes = response
        .into_body()
        .collect()
        .await
        .expect("body")
        .to_bytes();
    let buckets =
        soko_s3_core::xml::parse_list_buckets_xml(std::str::from_utf8(&bytes).expect("UTF-8"))
            .expect("XML");
    assert_eq!(
        buckets
            .iter()
            .map(|item| item.name.as_str())
            .collect::<Vec<_>>(),
        vec!["photos"]
    );
    let response = client
        .send_request(signed_as(
            server.addr,
            &list_credentials,
            Method::GET,
            "/photos?list-type=2",
            b"",
            &[],
        ))
        .await
        .expect("list objects");
    assert_eq!(response.status(), StatusCode::OK);
    let bytes = response
        .into_body()
        .collect()
        .await
        .expect("body")
        .to_bytes();
    let objects =
        soko_s3_core::xml::parse_list_objects_v2_xml(std::str::from_utf8(&bytes).expect("UTF-8"))
            .expect("XML");
    assert_eq!(objects.contents[0].key, "item");
    drop(client);
    task.await.expect("connection task").expect("connection");
    server.shutdown().await.expect("shutdown");
}
