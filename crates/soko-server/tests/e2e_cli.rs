use std::{
    io::Write,
    process::{Command, Output, Stdio},
    sync::Arc,
};

use bytes::Bytes;
use http_body_util::{BodyExt, Empty};
use hyper::client::conn::http1;
use hyper_util::rt::TokioIo;
use soko_s3_core::types::{BucketScope, Capabilities, KeyEntry};
use soko_server::{config::ServerConfig, server::start_server};
use soko_storage::{StorageConfig, StorageEngine};

fn client(endpoint: &str, args: &[&str], input: Option<&[u8]>, bad_key: bool) -> Output {
    let binary =
        std::path::Path::new(env!("CARGO_BIN_EXE_soko-server")).with_file_name("soko-client");
    let mut command = Command::new(binary);
    command
        .env(
            "SOKO_ACCESS_KEY_ID",
            if bad_key { "wrong" } else { "test-key" },
        )
        .env("SOKO_SECRET_ACCESS_KEY", "test-secret")
        .env_remove("AWS_SESSION_TOKEN")
        .args(["--endpoint", endpoint])
        .args(args)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    if input.is_some() {
        command.stdin(Stdio::piped());
    }
    let mut child = command.spawn().expect("start client");
    if let Some(data) = input {
        child
            .stdin
            .take()
            .expect("stdin")
            .write_all(data)
            .expect("write stdin");
    }
    child.wait_with_output().expect("wait for client")
}

fn assert_code(output: &Output, expected: i32) {
    assert_eq!(
        output.status.code(),
        Some(expected),
        "stdout: {} stderr: {}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn cli_live_lifecycle() {
    let dir = tempfile::tempdir().expect("temporary directory");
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
    let server = start_server(config, engine.clone()).await.expect("server");
    let endpoint = format!("http://{}", server.addr);
    let input = dir.path().join("input");
    let dest = dir.path().join("download");
    let cache = dir.path().join("cache");
    let bytes = b"0123456789abcdefghijklmnop";
    std::fs::write(&input, bytes).expect("input");
    let input = input.to_str().expect("input path");
    let dest = dest.to_str().expect("destination path");
    let cache = cache.to_str().expect("cache path");
    let uri = "s3://photos/object";
    assert_code(&client(&endpoint, &["mb", "photos"], None, false), 0);
    assert_code(&client(&endpoint, &["put", input, uri], None, false), 0);
    assert_code(
        &client(
            &endpoint,
            &["put", "-", "s3://photos/stdin"],
            Some(b"stdin data"),
            false,
        ),
        0,
    );
    let head = client(&endpoint, &["--json", "head", uri], None, false);
    assert_code(&head, 0);
    let head_json: serde_json::Value = serde_json::from_slice(&head.stdout).expect("head JSON");
    let etag = head_json["etag"].as_str().expect("etag");
    assert_eq!(head_json["content_length"].as_str(), Some("26"));
    let listing = client(&endpoint, &["--json", "ls", "s3://photos/"], None, false);
    assert_code(&listing, 0);
    let listing: serde_json::Value = serde_json::from_slice(&listing.stdout).expect("listing JSON");
    assert!(
        listing
            .as_array()
            .expect("array")
            .iter()
            .any(|value| value["key"] == "object")
    );
    let range = client(
        &endpoint,
        &["--range", "bytes=0-15", "cat", uri],
        None,
        false,
    );
    assert_code(&range, 0);
    assert_eq!(range.stdout, &bytes[..16]);
    assert_code(&client(&endpoint, &["get", uri, dest], None, false), 0);
    assert_eq!(std::fs::read(dest).expect("download"), bytes);
    assert_code(
        &client(
            &endpoint,
            &["--if-none-match", etag, "get", uri, dest],
            None,
            false,
        ),
        0,
    );
    assert_code(
        &client(
            &endpoint,
            &["--if-none-match", etag, "--fail-on-304", "get", uri, dest],
            None,
            false,
        ),
        6,
    );
    assert_eq!(std::fs::read(dest).expect("preserved destination"), bytes);
    assert_code(
        &client(
            &endpoint,
            &["--cache-dir", cache, "get", uri, dest],
            None,
            false,
        ),
        0,
    );
    assert_code(
        &client(
            &endpoint,
            &["--cache-dir", cache, "get", uri, dest],
            None,
            false,
        ),
        0,
    );
    assert_eq!(std::fs::read(dest).expect("cached download"), bytes);
    let presigned = client(
        &endpoint,
        &["presign", uri, "--method", "GET", "--expires", "3600"],
        None,
        false,
    );
    assert_code(&presigned, 0);
    let url = std::str::from_utf8(&presigned.stdout).expect("URL").trim();
    let stream = tokio::net::TcpStream::connect(server.addr)
        .await
        .expect("connect");
    let (mut sender, connection) = http1::handshake(TokioIo::new(stream))
        .await
        .expect("handshake");
    let connection_task = tokio::spawn(connection);
    let request = http::Request::get(url)
        .header("host", server.addr.to_string())
        .body(Empty::<Bytes>::new())
        .expect("request");
    let response = sender.send_request(request).await.expect("presigned GET");
    assert_eq!(response.status(), http::StatusCode::OK);
    assert_eq!(
        response
            .into_body()
            .collect()
            .await
            .expect("body")
            .to_bytes(),
        &bytes[..]
    );
    drop(sender);
    connection_task
        .await
        .expect("connection task")
        .expect("connection");
    let benchmark = client(
        &endpoint,
        &["--json", "bench-read", uri, "--iterations", "3"],
        None,
        false,
    );
    assert_code(&benchmark, 0);
    assert!(serde_json::from_slice::<serde_json::Value>(&benchmark.stdout).expect("benchmark JSON")["throughput_mb_s"].is_number());
    assert_code(&client(&endpoint, &["head", uri], None, true), 3);
    assert_code(
        &client(&endpoint, &["head", "s3://photos/missing"], None, false),
        4,
    );
    assert_code(
        &client(
            &endpoint,
            &["--range", "bytes=999-1000", "cat", uri],
            None,
            false,
        ),
        5,
    );
    assert_code(
        &client(&endpoint, &["presign", uri, "--expires", "0"], None, false),
        2,
    );
    assert_code(&client(&endpoint, &["rm", uri], None, false), 0);
    assert_code(
        &client(&endpoint, &["rm", "s3://photos/stdin"], None, false),
        0,
    );
    assert_code(&client(&endpoint, &["rb", "photos"], None, false), 0);
    server.shutdown().await.expect("shutdown");
    drop(engine);
    for action in ["verify", "gc"] {
        let output = Command::new(env!("CARGO_BIN_EXE_soko-server"))
            .args([
                "--data-dir",
                dir.path().to_str().expect("data path"),
                action,
            ])
            .output()
            .expect("maintenance");
        assert_code(&output, 0);
    }
}
