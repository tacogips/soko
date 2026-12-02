use bytes::Bytes;
use http::{Method, Request, StatusCode};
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

fn request(
    addr: std::net::SocketAddr,
    id: &str,
    secret: &str,
    method: Method,
    path: &str,
    data: &[u8],
    headers: &[(&str, &str)],
) -> Request<Full<Bytes>> {
    let mut head = HttpRequestHead {
        method: method.clone(),
        uri: path.into(),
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
            access_key_id: id.into(),
            secret_access_key: secret.into(),
            session_token: None,
        },
        "us-east-1",
        &PayloadHashMode::ExactSha256(hex::encode(Sha256::digest(data))),
        Timestamp(1_445_412_480),
    )
    .expect("sign");
    let mut builder = Request::builder().method(method).uri(path);
    for (name, value) in head.headers {
        builder = builder.header(name, value);
    }
    builder
        .body(Full::new(Bytes::copy_from_slice(data)))
        .expect("request")
}

#[tokio::test]
async fn bucket_object_and_scoped_copy_operations() {
    let dir = tempfile::tempdir().expect("temporary directory");
    let engine =
        Arc::new(StorageEngine::open(StorageConfig::new(dir.path().into())).expect("storage"));
    let mut config = ServerConfig {
        listen: "127.0.0.1:0".parse().expect("address"),
        ..ServerConfig::default()
    };
    config.add_bootstrap_key("admin".into(), "admin-secret".into());
    config.keys.insert(
        "scoped".into(),
        KeyEntry {
            access_key_id: "scoped".into(),
            secret_access_key: "scoped-secret".into(),
            caps: Capabilities {
                can_read: true,
                can_write: true,
                ..Capabilities::default()
            },
            scope: BucketScope::AllowList(vec!["source".into(), "target".into()]),
        },
    );
    let server = start_server_with_clock(config, engine, Arc::new(|| Timestamp(1_445_412_480)))
        .await
        .expect("server");
    let stream = tokio::net::TcpStream::connect(server.addr)
        .await
        .expect("connect");
    let (mut client, connection) = http1::handshake(TokioIo::new(stream))
        .await
        .expect("handshake");
    let task = tokio::spawn(connection);
    for bucket in ["/source", "/target"] {
        let response = client
            .send_request(request(
                server.addr,
                "admin",
                "admin-secret",
                Method::PUT,
                bucket,
                b"",
                &[],
            ))
            .await
            .expect("create bucket");
        assert_eq!(response.status(), StatusCode::OK);
        response.into_body().collect().await.expect("body");
    }
    let response = client
        .send_request(request(
            server.addr,
            "admin",
            "admin-secret",
            Method::PUT,
            "/source/object",
            b"payload",
            &[],
        ))
        .await
        .expect("put");
    assert_eq!(response.status(), StatusCode::OK);
    response.into_body().collect().await.expect("body");
    let response = client
        .send_request(request(
            server.addr,
            "scoped",
            "scoped-secret",
            Method::PUT,
            "/target/object",
            b"",
            &[("x-amz-copy-source", "/source/object")],
        ))
        .await
        .expect("copy");
    assert_eq!(response.status(), StatusCode::OK);
    response.into_body().collect().await.expect("body");
    let response = client
        .send_request(request(
            server.addr,
            "admin",
            "admin-secret",
            Method::GET,
            "/target/object",
            b"",
            &[],
        ))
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
    for path in ["/source/object", "/target/object"] {
        let response = client
            .send_request(request(
                server.addr,
                "admin",
                "admin-secret",
                Method::DELETE,
                path,
                b"",
                &[],
            ))
            .await
            .expect("delete object");
        assert_eq!(response.status(), StatusCode::NO_CONTENT);
        response.into_body().collect().await.expect("body");
    }
    for bucket in ["/source", "/target"] {
        let response = client
            .send_request(request(
                server.addr,
                "admin",
                "admin-secret",
                Method::DELETE,
                bucket,
                b"",
                &[],
            ))
            .await
            .expect("delete bucket");
        assert_eq!(response.status(), StatusCode::NO_CONTENT);
        response.into_body().collect().await.expect("body");
    }
    drop(client);
    task.await.expect("connection task").expect("connection");
    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn missing_copy_source_is_hidden_from_destination_only_key() {
    let dir = tempfile::tempdir().expect("temporary directory");
    let engine =
        Arc::new(StorageEngine::open(StorageConfig::new(dir.path().into())).expect("storage"));
    engine.create_bucket("target", false).expect("bucket");
    let mut config = ServerConfig {
        listen: "127.0.0.1:0".parse().expect("address"),
        ..ServerConfig::default()
    };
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
    config.keys.insert(
        "reader".into(),
        KeyEntry {
            access_key_id: "reader".into(),
            secret_access_key: "reader-secret".into(),
            caps: Capabilities {
                can_read: true,
                can_write: true,
                ..Capabilities::default()
            },
            scope: BucketScope::AllowList(vec!["target".into(), "missing".into()]),
        },
    );
    let server = start_server_with_clock(config, engine, Arc::new(|| Timestamp(1_445_412_480)))
        .await
        .expect("server");
    let stream = tokio::net::TcpStream::connect(server.addr)
        .await
        .expect("connect");
    let (mut client, connection) = http1::handshake(TokioIo::new(stream))
        .await
        .expect("handshake");
    let task = tokio::spawn(connection);
    for (id, secret, expected, code) in [
        (
            "writer",
            "writer-secret",
            StatusCode::FORBIDDEN,
            "AccessDenied",
        ),
        (
            "reader",
            "reader-secret",
            StatusCode::NOT_FOUND,
            "NoSuchBucket",
        ),
    ] {
        let response = client
            .send_request(request(
                server.addr,
                id,
                secret,
                Method::PUT,
                "/target/object",
                b"",
                &[("x-amz-copy-source", "/missing/object")],
            ))
            .await
            .expect("copy");
        assert_eq!(response.status(), expected);
        let body = response
            .into_body()
            .collect()
            .await
            .expect("body")
            .to_bytes();
        let error = soko_s3_core::xml::parse_error_xml(
            expected.as_u16(),
            std::str::from_utf8(&body).expect("UTF-8"),
        )
        .expect("error XML");
        assert_eq!(error.code, code);
    }
    drop(client);
    task.await.expect("connection task").expect("connection");
    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn malformed_etag_preconditions_fail_without_mutation() {
    let dir = tempfile::tempdir().expect("temporary directory");
    let engine =
        Arc::new(StorageEngine::open(StorageConfig::new(dir.path().into())).expect("storage"));
    engine.create_bucket("photos", false).expect("bucket");
    let mut config = ServerConfig {
        listen: "127.0.0.1:0".parse().expect("address"),
        ..ServerConfig::default()
    };
    config.add_bootstrap_key("admin".into(), "admin-secret".into());
    let server = start_server_with_clock(config, engine, Arc::new(|| Timestamp(1_445_412_480)))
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
        .send_request(request(
            server.addr,
            "admin",
            "admin-secret",
            Method::PUT,
            "/photos/item",
            b"original",
            &[],
        ))
        .await
        .expect("put");
    assert_eq!(response.status(), StatusCode::OK);
    let etag = response.headers()[http::header::ETAG]
        .to_str()
        .expect("ETag")
        .to_owned();
    response.into_body().collect().await.expect("body");
    for method in [Method::GET, Method::HEAD, Method::PUT, Method::DELETE] {
        for (name, value) in [
            ("if-match", "bad"),
            ("if-none-match", ""),
            ("if-match", "\"broken"),
        ] {
            let payload = if method == Method::PUT {
                b"replacement".as_slice()
            } else {
                b"".as_slice()
            };
            let response = client
                .send_request(request(
                    server.addr,
                    "admin",
                    "admin-secret",
                    method.clone(),
                    "/photos/item",
                    payload,
                    &[(name, value)],
                ))
                .await
                .expect("conditional");
            assert_eq!(response.status(), StatusCode::BAD_REQUEST);
            let body = response
                .into_body()
                .collect()
                .await
                .expect("body")
                .to_bytes();
            if method == Method::HEAD {
                assert!(body.is_empty());
            } else {
                assert_eq!(
                    soko_s3_core::xml::parse_error_xml(
                        400,
                        std::str::from_utf8(&body).expect("UTF-8")
                    )
                    .expect("error")
                    .code,
                    "InvalidRequest"
                );
            }
        }
    }
    for (name, value) in [
        ("x-amz-copy-source-if-match", "bad"),
        ("x-amz-copy-source-if-none-match", ""),
        ("if-match", "bad"),
    ] {
        let response = client
            .send_request(request(
                server.addr,
                "admin",
                "admin-secret",
                Method::PUT,
                "/photos/copy",
                b"",
                &[("x-amz-copy-source", "/photos/item"), (name, value)],
            ))
            .await
            .expect("copy");
        assert_eq!(response.status(), StatusCode::BAD_REQUEST);
        response.into_body().collect().await.expect("body");
    }
    for (name, value, expected) in [
        ("if-match", "*".to_owned(), StatusCode::OK),
        (
            "if-none-match",
            format!("W/{etag}"),
            StatusCode::NOT_MODIFIED,
        ),
        (
            "if-none-match",
            format!("\"one,two\", {etag}"),
            StatusCode::NOT_MODIFIED,
        ),
    ] {
        let response = client
            .send_request(request(
                server.addr,
                "admin",
                "admin-secret",
                Method::GET,
                "/photos/item",
                b"",
                &[(name, &value)],
            ))
            .await
            .expect("valid condition");
        assert_eq!(response.status(), expected);
        response.into_body().collect().await.expect("body");
    }
    let response = client
        .send_request(request(
            server.addr,
            "admin",
            "admin-secret",
            Method::GET,
            "/photos/item",
            b"",
            &[],
        ))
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
        b"original"
    );
    let response = client
        .send_request(request(
            server.addr,
            "admin",
            "admin-secret",
            Method::GET,
            "/photos/copy",
            b"",
            &[],
        ))
        .await
        .expect("get copy");
    assert_eq!(response.status(), StatusCode::NOT_FOUND);
    response.into_body().collect().await.expect("body");
    drop(client);
    task.await.expect("connection task").expect("connection");
    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn missing_copy_source_with_global_public_read_returns_not_found() {
    let dir = tempfile::tempdir().expect("temporary directory");
    let engine =
        Arc::new(StorageEngine::open(StorageConfig::new(dir.path().into())).expect("storage"));
    engine.create_bucket("target", false).expect("bucket");
    let mut config = ServerConfig {
        listen: "127.0.0.1:0".parse().expect("address"),
        public_read: true,
        ..ServerConfig::default()
    };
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
    let server = start_server_with_clock(config, engine, Arc::new(|| Timestamp(1_445_412_480)))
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
        .send_request(request(
            server.addr,
            "writer",
            "writer-secret",
            Method::PUT,
            "/target/object",
            b"",
            &[("x-amz-copy-source", "/missing/object")],
        ))
        .await
        .expect("copy");
    assert_eq!(response.status(), StatusCode::NOT_FOUND);
    let body = response
        .into_body()
        .collect()
        .await
        .expect("body")
        .to_bytes();
    assert_eq!(
        soko_s3_core::xml::parse_error_xml(404, std::str::from_utf8(&body).expect("UTF-8"))
            .expect("error XML")
            .code,
        "NoSuchBucket"
    );
    drop(client);
    task.await.expect("connection task").expect("connection");
    server.shutdown().await.expect("shutdown");
}
