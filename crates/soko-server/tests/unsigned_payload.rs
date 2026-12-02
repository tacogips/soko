use bytes::Bytes;
use http::{Method, Request, StatusCode, header};
use http_body_util::{BodyExt, Full};
use hyper::client::conn::http1;
use hyper_util::rt::TokioIo;
use sha2::{Digest, Sha256};
use soko_s3_core::{
    sigv4::{PayloadHashMode, sign_request},
    types::{Credentials, HttpRequestHead, Timestamp},
};
use soko_server::{config::ServerConfig, server::start_server_with_clock};
use soko_storage::{StorageConfig, StorageEngine};
use std::sync::Arc;

fn request(
    addr: std::net::SocketAddr,
    method: Method,
    path: &str,
    body: &[u8],
    unsigned: bool,
) -> Request<Full<Bytes>> {
    let mut head = HttpRequestHead {
        method: method.clone(),
        uri: path.into(),
        headers: vec![("host".into(), addr.to_string())],
    };
    let mode = if unsigned {
        PayloadHashMode::UnsignedPayload
    } else {
        PayloadHashMode::ExactSha256(hex::encode(Sha256::digest(body)))
    };
    sign_request(
        &mut head,
        &Credentials {
            access_key_id: "example".into(),
            secret_access_key: "example-secret".into(),
            session_token: None,
        },
        "us-east-1",
        &mode,
        Timestamp(1_445_412_480),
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
async fn unsigned_body_policy_for_multipart_and_delete_objects() {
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
        config.add_bootstrap_key("example".into(), "example-secret".into());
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
                Method::POST,
                "/photos/item?uploads",
                b"",
                false,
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
        let upload = soko_s3_core::xml::parse_create_multipart_xml(
            std::str::from_utf8(&bytes).expect("UTF-8"),
        )
        .expect("XML");
        let part_path = format!("/photos/item?partNumber=1&uploadId={}", upload.upload_id);
        let response = client
            .send_request(request(
                server.addr,
                Method::PUT,
                &part_path,
                b"payload",
                true,
            ))
            .await
            .expect("upload");
        assert_eq!(
            response.status(),
            if allow_unsigned {
                StatusCode::OK
            } else {
                StatusCode::FORBIDDEN
            }
        );
        let part_etag = response
            .headers()
            .get(header::ETAG)
            .and_then(|v| v.to_str().ok())
            .map(str::to_owned);
        response.into_body().collect().await.expect("body");
        let etag = if let Some(etag) = part_etag {
            etag
        } else {
            let response = client
                .send_request(request(
                    server.addr,
                    Method::PUT,
                    &part_path,
                    b"payload",
                    false,
                ))
                .await
                .expect("signed upload");
            assert_eq!(response.status(), StatusCode::OK);
            let etag = response.headers()[header::ETAG]
                .to_str()
                .expect("ETag")
                .to_owned();
            response.into_body().collect().await.expect("body");
            etag
        };
        let xml = soko_s3_core::xml::encode_complete_multipart_request_xml(&[
            soko_s3_core::xml::CompletedPart {
                part_number: 1,
                etag,
            },
        ])
        .expect("XML");
        let completion = format!("/photos/item?uploadId={}", upload.upload_id);
        let response = client
            .send_request(request(
                server.addr,
                Method::POST,
                &completion,
                xml.as_bytes(),
                true,
            ))
            .await
            .expect("complete");
        assert_eq!(
            response.status(),
            if allow_unsigned {
                StatusCode::OK
            } else {
                StatusCode::FORBIDDEN
            }
        );
        response.into_body().collect().await.expect("body");
        if allow_unsigned {
            let response = client
                .send_request(request(
                    server.addr,
                    Method::GET,
                    "/photos/item",
                    b"",
                    false,
                ))
                .await
                .expect("completed object");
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
        }
        let delete = b"<Delete><Object><Key>item</Key></Object></Delete>";
        let response = client
            .send_request(request(
                server.addr,
                Method::POST,
                "/photos?delete",
                delete,
                true,
            ))
            .await
            .expect("delete");
        assert_eq!(
            response.status(),
            if allow_unsigned {
                StatusCode::OK
            } else {
                StatusCode::FORBIDDEN
            }
        );
        let body = response
            .into_body()
            .collect()
            .await
            .expect("body")
            .to_bytes();
        if allow_unsigned {
            let result = soko_s3_core::xml::parse_delete_objects_result_xml(
                std::str::from_utf8(&body).expect("UTF-8"),
            )
            .expect("delete result");
            assert_eq!(result.deleted, vec!["item"]);
            assert!(result.errors.is_empty());
            let response = client
                .send_request(request(
                    server.addr,
                    Method::GET,
                    "/photos/item",
                    b"",
                    false,
                ))
                .await
                .expect("deleted object");
            assert_eq!(response.status(), StatusCode::NOT_FOUND);
            let bytes = response
                .into_body()
                .collect()
                .await
                .expect("body")
                .to_bytes();
            let error = soko_s3_core::xml::parse_error_xml(
                404,
                std::str::from_utf8(&bytes).expect("UTF-8"),
            )
            .expect("error XML");
            assert_eq!(error.code, "NoSuchKey");
        }
        drop(client);
        task.await.expect("connection task").expect("connection");
        server.shutdown().await.expect("shutdown");
    }
}

#[tokio::test]
async fn zero_key_server_denies_anonymous_access() {
    let dir = tempfile::tempdir().expect("temporary directory");
    let engine =
        Arc::new(StorageEngine::open(StorageConfig::new(dir.path().into())).expect("storage"));
    engine.create_bucket("photos", false).expect("bucket");
    let config = ServerConfig {
        listen: "127.0.0.1:0".parse().expect("address"),
        ..ServerConfig::default()
    };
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
    for method in [Method::GET, Method::PUT] {
        let request = Request::builder()
            .method(method)
            .uri("/photos/item")
            .header(header::HOST, server.addr.to_string())
            .body(Full::new(Bytes::new()))
            .expect("request");
        let response = client.send_request(request).await.expect("response");
        assert_eq!(response.status(), StatusCode::FORBIDDEN);
        response.into_body().collect().await.expect("body");
    }
    drop(client);
    task.await.expect("connection task").expect("connection");
    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn large_read_streams_complete_object() {
    let dir = tempfile::tempdir().expect("temporary directory");
    let mut storage = StorageConfig::new(dir.path().into());
    storage.max_concurrent_reads = 1;
    let engine = Arc::new(StorageEngine::open(storage).expect("storage"));
    engine.create_bucket("photos", false).expect("bucket");
    let mut config = ServerConfig {
        listen: "127.0.0.1:0".parse().expect("address"),
        inline_read_threshold: 4,
        ..ServerConfig::default()
    };
    config.add_bootstrap_key("example".into(), "example-secret".into());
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
    let data = vec![0x5a; 150_000];
    let response = client
        .send_request(request(
            server.addr,
            Method::PUT,
            "/photos/item",
            &data,
            false,
        ))
        .await
        .expect("put");
    assert_eq!(response.status(), StatusCode::OK);
    response.into_body().collect().await.expect("body");
    let response = tokio::time::timeout(
        std::time::Duration::from_secs(5),
        client.send_request(request(
            server.addr,
            Method::GET,
            "/photos/item",
            b"",
            false,
        )),
    )
    .await
    .expect("full GET timeout")
    .expect("get");
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(response.headers()[header::CONTENT_LENGTH], "150000");
    let body = tokio::time::timeout(
        std::time::Duration::from_secs(5),
        response.into_body().collect(),
    )
    .await
    .expect("full body timeout")
    .expect("body")
    .to_bytes();
    assert_eq!(&body[..], &data);
    let response = tokio::time::timeout(
        std::time::Duration::from_secs(5),
        client.send_request(ranged_request(
            server.addr,
            "/photos/item",
            "bytes=100-130000",
        )),
    )
    .await
    .expect("range GET timeout")
    .expect("get");
    assert_eq!(response.status(), StatusCode::PARTIAL_CONTENT);
    let body = tokio::time::timeout(
        std::time::Duration::from_secs(5),
        response.into_body().collect(),
    )
    .await
    .expect("range body timeout")
    .expect("body")
    .to_bytes();
    assert_eq!(&body[..], &data[100..=130000]);
    drop(client);
    task.await.expect("connection task").expect("connection");
    server.shutdown().await.expect("shutdown");
}

fn ranged_request(addr: std::net::SocketAddr, path: &str, range: &str) -> Request<Full<Bytes>> {
    let mut head = HttpRequestHead {
        method: Method::GET,
        uri: path.into(),
        headers: vec![
            ("host".into(), addr.to_string()),
            ("range".into(), range.into()),
        ],
    };
    sign_request(
        &mut head,
        &Credentials {
            access_key_id: "example".into(),
            secret_access_key: "example-secret".into(),
            session_token: None,
        },
        "us-east-1",
        &PayloadHashMode::ExactSha256(hex::encode(Sha256::digest(b""))),
        Timestamp(1_445_412_480),
    )
    .expect("sign");
    let mut builder = Request::builder().method(Method::GET).uri(path);
    for (name, value) in head.headers {
        builder = builder.header(name, value);
    }
    builder.body(Full::new(Bytes::new())).expect("request")
}
