use std::{
    collections::BTreeMap,
    io::{Cursor, Write},
    net::SocketAddr,
    process::{Command, Output, Stdio},
    sync::Arc,
    time::Duration,
};

use bytes::Bytes;
use http::Method;
use http_body_util::{BodyExt, Full};
use hyper::client::conn::http1;
use hyper_util::rt::TokioIo;
use image::{DynamicImage, ImageFormat, RgbImage};
use sha2::{Digest, Sha256};
use soko_client::{ClientError, SokoClient, SokoClientBuilder};
use soko_s3_core::{
    sigv4::{PayloadHashMode, sign_request},
    types::{
        AddressingMode, BucketName, BucketScope, Capabilities, Credentials, EndpointConfig,
        HttpRequestHead, KeyEntry, ObjectKey, Timestamp,
    },
};
use soko_server::{
    config::{ServerConfig, ZeroCopyMode},
    server::{RunningServer, start_server, start_server_with_clock},
};
use soko_storage::{StorageConfig, StorageEngine};
use tokio::net::TcpStream;

fn full_caps() -> Capabilities {
    Capabilities {
        can_read: true,
        can_write: true,
        can_delete: true,
        can_list: true,
        can_admin: true,
    }
}

fn read_list_caps() -> Capabilities {
    Capabilities {
        can_read: true,
        can_list: true,
        ..Capabilities::default()
    }
}

fn key_entry(id: &str, secret: &str, scope: BucketScope, caps: Capabilities) -> KeyEntry {
    KeyEntry {
        access_key_id: id.into(),
        secret_access_key: secret.into(),
        caps,
        scope,
    }
}

fn run_client_cli(endpoint: &str, args: &[&str], input: Option<Vec<u8>>) -> Output {
    let binary =
        std::path::Path::new(env!("CARGO_BIN_EXE_soko-server")).with_file_name("soko-client");
    let mut command = Command::new(binary);
    command
        .env("SOKO_ACCESS_KEY_ID", "admin")
        .env("SOKO_SECRET_ACCESS_KEY", "admin-secret")
        .env_remove("AWS_SESSION_TOKEN")
        .args(["--endpoint", endpoint])
        .args(args)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    if input.is_some() {
        command.stdin(Stdio::piped());
    }
    let mut child = command.spawn().expect("spawn soko-client");
    let writer = input.map(|data| {
        let mut stdin = child.stdin.take().expect("child stdin");
        std::thread::spawn(move || {
            stdin.write_all(&data).expect("write stdin payload");
        })
    });
    let output = child.wait_with_output().expect("wait for soko-client");
    if let Some(handle) = writer {
        handle.join().expect("stdin writer thread");
    }
    output
}

fn assert_exit_code(output: &Output, expected: i32) {
    assert_eq!(
        output.status.code(),
        Some(expected),
        "stdout: {} stderr: {}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
}

fn build_sdk_client(addr: SocketAddr, id: &str, secret: &str) -> SokoClient {
    SokoClientBuilder::new(EndpointConfig {
        endpoint_url: format!("http://{addr}"),
        region: "us-east-1".into(),
        addressing: AddressingMode::PathStyle,
    })
    .credentials(Credentials {
        access_key_id: id.into(),
        secret_access_key: secret.into(),
        session_token: None,
    })
    .build()
    .expect("build soko client")
}

async fn start_admin_server(dir: &std::path::Path) -> (Arc<StorageEngine>, RunningServer) {
    let engine =
        Arc::new(StorageEngine::open(StorageConfig::new(dir.to_path_buf())).expect("open storage"));
    let mut config = ServerConfig {
        listen: "127.0.0.1:0".parse().expect("listen addr"),
        data_dir: dir.to_path_buf(),
        zero_copy: ZeroCopyMode::Auto,
        compact_interval_secs: 0,
        ..ServerConfig::default()
    };
    config.keys.insert(
        "admin".into(),
        key_entry("admin", "admin-secret", BucketScope::All, full_caps()),
    );
    let server = start_server(config, Arc::clone(&engine))
        .await
        .expect("start server");
    (engine, server)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn cli_put_stdin_single_and_multipart_roundtrips_exact_bytes() {
    let dir = tempfile::tempdir().expect("tempdir");
    let (_engine, server) = start_admin_server(dir.path()).await;
    let endpoint = format!("http://{}", server.addr);

    assert_exit_code(&run_client_cli(&endpoint, &["mb", "stdin-bucket"], None), 0);

    // 1) <= 8 MiB threshold: single PUT from stdin
    let single_payload: Vec<u8> = (0..4096_usize).map(|i| (i % 251) as u8).collect();
    assert_exit_code(
        &run_client_cli(
            &endpoint,
            &["put", "-", "s3://stdin-bucket/single.bin"],
            Some(single_payload.clone()),
        ),
        0,
    );
    let single_dest = dir.path().join("single-out.bin");
    assert_exit_code(
        &run_client_cli(
            &endpoint,
            &[
                "get",
                "s3://stdin-bucket/single.bin",
                single_dest.to_str().expect("single dest"),
            ],
            None,
        ),
        0,
    );
    assert_eq!(
        std::fs::read(&single_dest).expect("read single"),
        single_payload
    );

    // 2) > 8 MiB threshold: streaming multipart upload from stdin
    let multi_len = 8 * 1024 * 1024 + 4096;
    let multi_payload: Vec<u8> = (0..multi_len).map(|i| ((i * 31) % 251) as u8).collect();
    assert_exit_code(
        &run_client_cli(
            &endpoint,
            &["put", "-", "s3://stdin-bucket/multi.bin"],
            Some(multi_payload.clone()),
        ),
        0,
    );
    let multi_dest = dir.path().join("multi-out.bin");
    assert_exit_code(
        &run_client_cli(
            &endpoint,
            &[
                "get",
                "s3://stdin-bucket/multi.bin",
                multi_dest.to_str().expect("multi dest"),
            ],
            None,
        ),
        0,
    );
    let downloaded = std::fs::read(&multi_dest).expect("read multi");
    assert_eq!(downloaded.len(), multi_payload.len());
    assert_eq!(downloaded, multi_payload);

    server.shutdown().await.expect("shutdown");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn cli_ls_paginates_across_multiple_list_objects_v2_pages() {
    let dir = tempfile::tempdir().expect("tempdir");
    let (engine, server) = start_admin_server(dir.path()).await;
    let endpoint = format!("http://{}", server.addr);

    engine
        .create_bucket("many-keys", false)
        .expect("create bucket");
    let total_objects = 1005_usize;
    for idx in 0..total_objects {
        let key = format!("item-{idx:04}");
        engine
            .put_packed(
                "many-keys",
                &key,
                b"x",
                "application/octet-stream".into(),
                BTreeMap::new(),
                None,
                |_| Ok(()),
            )
            .expect("put packed object");
    }

    let output = run_client_cli(&endpoint, &["--json", "--bucket", "many-keys", "ls"], None);
    assert_exit_code(&output, 0);
    assert!(
        output.stderr.is_empty(),
        "unexpected stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let entries: serde_json::Value = serde_json::from_slice(&output.stdout).expect("parse ls JSON");
    let items = entries.as_array().expect("ls JSON array");
    assert_eq!(items.len(), total_objects);
    assert_eq!(
        items.first().and_then(|v| v["key"].as_str()),
        Some("item-0000")
    );
    assert_eq!(
        items.last().and_then(|v| v["key"].as_str()),
        Some("item-1004")
    );

    server.shutdown().await.expect("shutdown");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn cli_cat_range_returns_exact_slice_with_zero_stderr() {
    let dir = tempfile::tempdir().expect("tempdir");
    let (_engine, server) = start_admin_server(dir.path()).await;
    let endpoint = format!("http://{}", server.addr);

    assert_exit_code(&run_client_cli(&endpoint, &["mb", "range-bucket"], None), 0);
    let payload = b"0123456789abcdefghij".to_vec();
    assert_exit_code(
        &run_client_cli(
            &endpoint,
            &["put", "-", "s3://range-bucket/slice.txt"],
            Some(payload.clone()),
        ),
        0,
    );

    let output = run_client_cli(
        &endpoint,
        &[
            "cat",
            "--range",
            "bytes=4-11",
            "s3://range-bucket/slice.txt",
        ],
        None,
    );
    assert_exit_code(&output, 0);
    assert_eq!(output.stdout, &payload[4..=11]);
    assert!(
        output.stderr.is_empty(),
        "expected zero stderr noise, got: {}",
        String::from_utf8_lossy(&output.stderr)
    );

    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn duplicate_create_bucket_returns_409_with_matching_request_id() {
    let dir = tempfile::tempdir().expect("tempdir");
    let engine =
        Arc::new(StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap());
    let mut config = ServerConfig {
        listen: "127.0.0.1:0".parse().unwrap(),
        compact_interval_secs: 0,
        ..ServerConfig::default()
    };
    config.keys.insert(
        "admin".into(),
        key_entry("admin", "admin-secret", BucketScope::All, full_caps()),
    );
    let server = start_server_with_clock(
        config,
        Arc::clone(&engine),
        Arc::new(|| Timestamp(1_445_412_480)),
    )
    .await
    .unwrap();

    let send_create = || async {
        let mut head = HttpRequestHead {
            method: Method::PUT,
            uri: "/dup-bucket".into(),
            headers: vec![("host".into(), server.addr.to_string())],
        };
        sign_request(
            &mut head,
            &Credentials {
                access_key_id: "admin".into(),
                secret_access_key: "admin-secret".into(),
                session_token: None,
            },
            "us-east-1",
            &PayloadHashMode::ExactSha256(hex::encode(Sha256::digest([]))),
            Timestamp(1_445_412_480),
        )
        .unwrap();
        let mut builder = http::Request::builder()
            .method(Method::PUT)
            .uri("/dup-bucket");
        for (name, value) in head.headers {
            builder = builder.header(name, value);
        }
        let stream = TcpStream::connect(server.addr).await.unwrap();
        let (mut client, conn) = http1::handshake(TokioIo::new(stream)).await.unwrap();
        let task = tokio::spawn(conn);
        let resp = client
            .send_request(builder.body(Full::new(Bytes::new())).unwrap())
            .await
            .unwrap();
        let status = resp.status();
        let req_id = resp
            .headers()
            .get("x-amz-request-id")
            .and_then(|v| v.to_str().ok())
            .map(str::to_owned);
        let body = resp.into_body().collect().await.unwrap().to_bytes();
        drop(client);
        task.await.unwrap().unwrap();
        (status, req_id, String::from_utf8_lossy(&body).into_owned())
    };

    let (first_status, _, _) = send_create().await;
    assert_eq!(first_status, 200);

    let (second_status, second_req_id, second_body) = send_create().await;
    assert_eq!(second_status, 409);
    let req_id = second_req_id.expect("x-amz-request-id header");
    assert!(!req_id.is_empty());
    assert!(
        second_body.contains("<Code>BucketAlreadyOwnedByYou</Code>"),
        "{second_body}"
    );
    assert!(
        second_body.contains(&format!("<RequestId>{req_id}</RequestId>")),
        "expected matching <RequestId>{req_id}</RequestId> in {second_body}"
    );

    server.shutdown().await.unwrap();
}

fn encode_test_png() -> Vec<u8> {
    let mut cursor = Cursor::new(Vec::new());
    DynamicImage::ImageRgb8(RgbImage::from_pixel(32, 32, image::Rgb([40, 120, 200])))
        .write_to(&mut cursor, ImageFormat::Png)
        .expect("encode png");
    cursor.into_inner()
}

#[tokio::test]
async fn cross_bucket_derivative_isolation_persists_across_restart_and_recreation() {
    let dir = tempfile::tempdir().expect("tempdir");
    let data_dir = dir.path().join("data");
    let src_bucket = BucketName::new("src-media").unwrap();
    let dst_bucket = BucketName::new("derived-media").unwrap();
    let src_key = ObjectKey::new("photo.png").unwrap();
    let derived_key = ObjectKey::new("src-media/photo.png/thumb_256.webp").unwrap();

    // Phase 1: Start server 1, upload source image, wait for derivative in dedicated bucket.
    {
        let mut storage = StorageConfig::new(data_dir.clone());
        storage.derivatives_enabled = true;
        let engine = Arc::new(StorageEngine::open(storage).unwrap());
        engine.create_bucket(src_bucket.as_str(), false).unwrap();
        engine.create_bucket(dst_bucket.as_str(), false).unwrap();

        let mut config = ServerConfig {
            listen: "127.0.0.1:0".parse().unwrap(),
            data_dir: data_dir.clone(),
            compact_interval_secs: 0,
            ..ServerConfig::default()
        };
        config.derivatives.enabled = true;
        config.derivatives.target_bucket = Some(dst_bucket.as_str().into());
        config.derivatives.thumbnail_sizes = vec![256];
        config.keys.insert(
            "admin".into(),
            key_entry("admin", "admin-secret", BucketScope::All, full_caps()),
        );
        config.keys.insert(
            "both".into(),
            key_entry(
                "both",
                "both-secret",
                BucketScope::AllowList(vec![
                    src_bucket.as_str().into(),
                    dst_bucket.as_str().into(),
                ]),
                read_list_caps(),
            ),
        );

        let server = start_server(config, Arc::clone(&engine)).await.unwrap();
        let admin = build_sdk_client(server.addr, "admin", "admin-secret");
        admin
            .put_object(&src_bucket, &src_key, Bytes::from(encode_test_png()))
            .await
            .unwrap();

        tokio::time::timeout(Duration::from_secs(10), async {
            loop {
                if engine
                    .get_pinned(dst_bucket.as_str(), derived_key.as_str())
                    .unwrap()
                    .is_some()
                {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
        })
        .await
        .expect("derivative artifact did not appear");

        server.shutdown().await.unwrap();
        drop(engine);
    }

    // Phase 2: Restart server on the same data_dir with a derived-only key added,
    // verify read/list isolation before and after source bucket recreation.
    {
        let mut storage = StorageConfig::new(data_dir.clone());
        storage.derivatives_enabled = true;
        let engine = Arc::new(StorageEngine::open(storage).unwrap());
        let mut config = ServerConfig {
            listen: "127.0.0.1:0".parse().unwrap(),
            data_dir: data_dir.clone(),
            compact_interval_secs: 0,
            ..ServerConfig::default()
        };
        config.derivatives.enabled = true;
        config.derivatives.target_bucket = Some(dst_bucket.as_str().into());
        config.keys.insert(
            "admin".into(),
            key_entry("admin", "admin-secret", BucketScope::All, full_caps()),
        );
        config.keys.insert(
            "both".into(),
            key_entry(
                "both",
                "both-secret",
                BucketScope::AllowList(vec![
                    src_bucket.as_str().into(),
                    dst_bucket.as_str().into(),
                ]),
                read_list_caps(),
            ),
        );
        config.keys.insert(
            "derived-only".into(),
            key_entry(
                "derived-only",
                "derived-only-secret",
                BucketScope::AllowList(vec![dst_bucket.as_str().into()]),
                read_list_caps(),
            ),
        );

        let server = start_server(config, Arc::clone(&engine)).await.unwrap();
        let admin = build_sdk_client(server.addr, "admin", "admin-secret");
        let both = build_sdk_client(server.addr, "both", "both-secret");
        let derived_only = build_sdk_client(server.addr, "derived-only", "derived-only-secret");

        // After restart: authorized caller can read & list derivative; derived-only cannot.
        assert!(
            !both
                .get_object(&dst_bucket, &derived_key)
                .await
                .unwrap()
                .is_empty()
        );
        let both_list =
            String::from_utf8_lossy(&both.list_objects_v2(&dst_bucket, "").await.unwrap())
                .into_owned();
        assert!(both_list.contains(derived_key.as_str()), "{both_list}");

        assert!(matches!(
            derived_only.get_object(&dst_bucket, &derived_key).await,
            Err(ClientError::S3(error)) if error.status == 403
        ));
        let restricted_list =
            String::from_utf8_lossy(&derived_only.list_objects_v2(&dst_bucket, "").await.unwrap())
                .into_owned();
        assert!(
            !restricted_list.contains(derived_key.as_str()),
            "derived-only must not list cross-bucket derivative: {restricted_list}"
        );

        // Recreate source bucket (even as public_read = true) -> new bucket_id invalidates provenance.
        engine
            .delete_object(src_bucket.as_str(), src_key.as_str(), |_| Ok(()))
            .unwrap();
        engine.delete_bucket(src_bucket.as_str()).unwrap();
        engine.create_bucket(src_bucket.as_str(), true).unwrap();

        for client in [&admin, &both, &derived_only] {
            assert!(matches!(
                client.get_object(&dst_bucket, &derived_key).await,
                Err(ClientError::S3(error)) if error.status == 403
            ));
            let listed =
                String::from_utf8_lossy(&client.list_objects_v2(&dst_bucket, "").await.unwrap())
                    .into_owned();
            assert!(
                !listed.contains(derived_key.as_str()),
                "recreated source bucket must hide stale derivative from listing: {listed}"
            );
        }

        server.shutdown().await.unwrap();
    }
}
