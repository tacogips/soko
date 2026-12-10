use std::{collections::BTreeMap, net::SocketAddr, process::Command, sync::Arc, time::Duration};

use bytes::Bytes;
use http::{Method, Request};
use http_body_util::{BodyExt, Full};
use hyper::client::conn::http1;
use hyper_util::rt::TokioIo;
use sha2::{Digest, Sha256};
use soko_s3_core::{
    sigv4::{PayloadHashMode, sign_request},
    types::{Credentials, HttpRequestHead, Timestamp},
};
use soko_server::{
    config::{ServerConfig, ZeroCopyMode},
    server::{start_server, start_server_with_clock},
};
use soko_storage::{StorageConfig, StorageEngine};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
};

#[test]
fn invalid_bucket_arguments_are_rejected_before_storage_is_opened() {
    let dir = tempfile::tempdir().unwrap();
    let data = dir.path().join("missing-data");
    for command in ["create", "delete"] {
        let output = Command::new(env!("CARGO_BIN_EXE_soko-server"))
            .arg("--data-dir")
            .arg(&data)
            .args(["bucket", command, "BAD_NAME"])
            .output()
            .unwrap();
        assert_eq!(
            output.status.code(),
            Some(2),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(!data.exists());
    }
    let output = Command::new(env!("CARGO_BIN_EXE_soko-server"))
        .args(["key", "generate", "--buckets", "*,photos"])
        .output()
        .unwrap();
    assert_eq!(
        output.status.code(),
        Some(2),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
}

#[tokio::test]
async fn packed_put_times_out_when_write_maintenance_pool_is_full() {
    let dir = tempfile::tempdir().unwrap();
    let mut storage_config = StorageConfig::new(dir.path().to_path_buf());
    storage_config.max_write_maintenance_fds = Some(2);
    storage_config.fd_wait_timeout_ms = 50;
    let engine = Arc::new(StorageEngine::open(storage_config).unwrap());
    engine.create_bucket("target", false).unwrap();
    let permit = engine
        .write_maintenance_pool()
        .try_acquire_batch(2)
        .unwrap()
        .unwrap();
    let mut config = ServerConfig {
        listen: "127.0.0.1:0".parse().unwrap(),
        packed_threshold: 1024,
        compact_interval_secs: 0,
        ..ServerConfig::default()
    };
    config.add_bootstrap_key("admin".into(), "secret".into());
    let server = start_server_with_clock(
        config,
        Arc::clone(&engine),
        Arc::new(|| Timestamp(1_445_412_480)),
    )
    .await
    .unwrap();
    let mut head = HttpRequestHead {
        method: Method::PUT,
        uri: "/target/item".into(),
        headers: vec![
            ("host".into(), server.addr.to_string()),
            ("content-length".into(), "4".into()),
        ],
    };
    sign_request(
        &mut head,
        &Credentials {
            access_key_id: "admin".into(),
            secret_access_key: "secret".into(),
            session_token: None,
        },
        "us-east-1",
        &PayloadHashMode::ExactSha256(hex::encode(Sha256::digest(b"body"))),
        Timestamp(1_445_412_480),
    )
    .unwrap();
    let mut builder = Request::builder().method(Method::PUT).uri("/target/item");
    for (name, value) in head.headers {
        builder = builder.header(name, value);
    }
    let stream = TcpStream::connect(server.addr).await.unwrap();
    let (mut client, connection) = http1::handshake(TokioIo::new(stream)).await.unwrap();
    let task = tokio::spawn(connection);
    let response = tokio::time::timeout(
        Duration::from_secs(3),
        client.send_request(
            builder
                .body(Full::new(Bytes::from_static(b"body")))
                .unwrap(),
        ),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(response.status(), 503);
    let body = response.into_body().collect().await.unwrap().to_bytes();
    assert!(String::from_utf8_lossy(&body).contains("SlowDown"));
    assert!(engine.get_pinned("target", "item").unwrap().is_none());
    drop(permit);
    drop(client);
    task.await.unwrap().unwrap();
    server.shutdown().await.unwrap();
}

#[tokio::test]
async fn oversized_streaming_xml_is_rejected_before_stream_verification() {
    let dir = tempfile::tempdir().unwrap();
    let engine =
        Arc::new(StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap());
    engine.create_bucket("target", false).unwrap();
    let mut config = ServerConfig {
        listen: "127.0.0.1:0".parse().unwrap(),
        compact_interval_secs: 0,
        ..ServerConfig::default()
    };
    config.add_bootstrap_key("admin".into(), "secret".into());
    let server = start_server_with_clock(config, engine, Arc::new(|| Timestamp(1_445_412_480)))
        .await
        .unwrap();
    let mut head = HttpRequestHead {
        method: Method::POST,
        uri: "/target?delete".into(),
        headers: vec![("host".into(), server.addr.to_string())],
    };
    sign_request(
        &mut head,
        &Credentials {
            access_key_id: "admin".into(),
            secret_access_key: "secret".into(),
            session_token: None,
        },
        "us-east-1",
        &PayloadHashMode::StreamingAws4HmacSha256 {
            content_len: 4 * 1024 * 1024 + 1,
        },
        Timestamp(1_445_412_480),
    )
    .unwrap();
    let mut builder = Request::builder()
        .method(Method::POST)
        .uri("/target?delete");
    for (name, value) in head.headers {
        builder = builder.header(name, value);
    }
    let stream = TcpStream::connect(server.addr).await.unwrap();
    let (mut client, connection) = http1::handshake(TokioIo::new(stream)).await.unwrap();
    let task = tokio::spawn(connection);
    let response = tokio::time::timeout(
        Duration::from_secs(3),
        client.send_request(builder.body(Full::new(Bytes::new())).unwrap()),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(response.status(), 400);
    let body = response.into_body().collect().await.unwrap().to_bytes();
    assert!(String::from_utf8_lossy(&body).contains("MalformedXML"));
    drop(client);
    task.await.unwrap().unwrap();
    server.shutdown().await.unwrap();
}

#[tokio::test]
async fn duplicate_bucket_error_has_matching_request_id() {
    let dir = tempfile::tempdir().unwrap();
    let engine =
        Arc::new(StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap());
    engine.create_bucket("target", false).unwrap();
    let mut config = ServerConfig {
        listen: "127.0.0.1:0".parse().unwrap(),
        compact_interval_secs: 0,
        ..ServerConfig::default()
    };
    config.add_bootstrap_key("admin".into(), "secret".into());
    let server = start_server_with_clock(config, engine, Arc::new(|| Timestamp(1_445_412_480)))
        .await
        .unwrap();
    let mut head = HttpRequestHead {
        method: Method::PUT,
        uri: "/target".into(),
        headers: vec![("host".into(), server.addr.to_string())],
    };
    sign_request(
        &mut head,
        &Credentials {
            access_key_id: "admin".into(),
            secret_access_key: "secret".into(),
            session_token: None,
        },
        "us-east-1",
        &PayloadHashMode::ExactSha256(hex::encode(Sha256::digest([]))),
        Timestamp(1_445_412_480),
    )
    .unwrap();
    let mut builder = Request::builder().method(Method::PUT).uri("/target");
    for (name, value) in head.headers {
        builder = builder.header(name, value);
    }
    let stream = TcpStream::connect(server.addr).await.unwrap();
    let (mut client, connection) = http1::handshake(TokioIo::new(stream)).await.unwrap();
    let task = tokio::spawn(connection);
    let response = client
        .send_request(builder.body(Full::new(Bytes::new())).unwrap())
        .await
        .unwrap();
    assert_eq!(response.status(), 409);
    let id = response
        .headers()
        .get("x-amz-request-id")
        .unwrap()
        .to_str()
        .unwrap()
        .to_owned();
    assert!(!id.is_empty());
    let body = response.into_body().collect().await.unwrap().to_bytes();
    let body = String::from_utf8_lossy(&body);
    assert!(body.contains("BucketAlreadyOwnedByYou"));
    assert!(body.contains(&format!("<RequestId>{id}</RequestId>")));
    drop(client);
    task.await.unwrap().unwrap();
    server.shutdown().await.unwrap();
}

#[tokio::test]
async fn conditional_errors_include_matching_request_ids_in_both_modes() {
    for mode in [ZeroCopyMode::Auto, ZeroCopyMode::Off] {
        let dir = tempfile::tempdir().unwrap();
        let engine =
            Arc::new(StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap());
        engine.create_bucket("pub", true).unwrap();
        engine
            .put_packed(
                "pub",
                "item",
                b"body",
                "text/plain".into(),
                BTreeMap::new(),
                None,
                |_| Ok(()),
            )
            .unwrap();
        let config = ServerConfig {
            listen: SocketAddr::from(([127, 0, 0, 1], 0)),
            data_dir: dir.path().to_path_buf(),
            zero_copy: mode,
            compact_interval_secs: 0,
            ..ServerConfig::default()
        };
        let server = start_server(config, engine).await.unwrap();
        for (request_header, status) in [
            ("If-Match: \"not-the-etag\"", 412),
            ("Range: bytes=100-200", 416),
        ] {
            let mut stream = TcpStream::connect(server.addr).await.unwrap();
            let request = format!(
                "GET /pub/item HTTP/1.1\r\nHost: localhost\r\n{request_header}\r\nConnection: close\r\n\r\n"
            );
            stream.write_all(request.as_bytes()).await.unwrap();
            let mut bytes = Vec::new();
            tokio::time::timeout(Duration::from_secs(3), stream.read_to_end(&mut bytes))
                .await
                .unwrap()
                .unwrap();
            let text = String::from_utf8(bytes).unwrap();
            let (headers, body) = text.split_once("\r\n\r\n").unwrap();
            assert!(
                headers.starts_with(&format!("HTTP/1.1 {status}")),
                "{mode:?}: {text}"
            );
            let id = headers
                .lines()
                .find_map(|line| {
                    let (name, value) = line.split_once(':')?;
                    name.eq_ignore_ascii_case("x-amz-request-id")
                        .then(|| value.trim())
                })
                .unwrap();
            assert!(!id.is_empty());
            assert!(
                body.contains(&format!("<RequestId>{id}</RequestId>")),
                "{text}"
            );
        }
        server.shutdown().await.unwrap();
    }
}
