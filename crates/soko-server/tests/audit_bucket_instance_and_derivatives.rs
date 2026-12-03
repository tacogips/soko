use std::{net::SocketAddr, sync::Arc, time::Duration};

use bytes::Bytes;
use http::{Method, Request};
use http_body_util::{BodyExt, Full};
use hyper::client::conn::http1;
use hyper_util::rt::TokioIo;
use sha2::{Digest, Sha256};
use soko_s3_core::{
    sigv4::{PayloadHashMode, sign_request},
    types::{BucketScope, Capabilities, Credentials, HttpRequestHead, KeyEntry, Timestamp},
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

#[tokio::test]
async fn missing_bucket_requires_read_authorization_before_revealing_absence() {
    for mode in [ZeroCopyMode::Auto, ZeroCopyMode::Off] {
        for public_read in [false, true] {
            let dir = tempfile::tempdir().unwrap();
            let engine = Arc::new(
                StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap(),
            );
            let config = ServerConfig {
                listen: SocketAddr::from(([127, 0, 0, 1], 0)),
                data_dir: dir.path().to_path_buf(),
                zero_copy: mode,
                public_read,
                compact_interval_secs: 0,
                ..ServerConfig::default()
            };
            let server = start_server(config, engine).await.unwrap();
            for method in ["GET", "HEAD"] {
                let mut stream = TcpStream::connect(server.addr).await.unwrap();
                let request = format!(
                    "{method} /missing/item HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
                );
                stream.write_all(request.as_bytes()).await.unwrap();
                let mut bytes = Vec::new();
                tokio::time::timeout(Duration::from_secs(3), stream.read_to_end(&mut bytes))
                    .await
                    .unwrap()
                    .unwrap();
                let text = String::from_utf8(bytes).unwrap();
                let (headers, body) = text.split_once("\r\n\r\n").unwrap();
                let expected_status = if public_read { "404" } else { "403" };
                assert!(
                    headers.starts_with(&format!("HTTP/1.1 {expected_status}")),
                    "{mode:?} public_read={public_read}: {text}"
                );
                if method == "HEAD" {
                    assert!(body.is_empty());
                } else {
                    assert!(
                        body.contains(if public_read {
                            "NoSuchBucket"
                        } else {
                            "AccessDenied"
                        }),
                        "{text}"
                    );
                }
            }
            server.shutdown().await.unwrap();
        }
    }
}

#[tokio::test]
async fn public_read_allows_missing_copy_source_to_be_reported() {
    let dir = tempfile::tempdir().unwrap();
    let engine =
        Arc::new(StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap());
    engine.create_bucket("target", false).unwrap();
    let mut config = ServerConfig {
        listen: "127.0.0.1:0".parse().unwrap(),
        public_read: true,
        compact_interval_secs: 0,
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
            ("x-amz-copy-source".into(), "/missing/item".into()),
        ],
    };
    sign_request(
        &mut head,
        &Credentials {
            access_key_id: "writer".into(),
            secret_access_key: "writer-secret".into(),
            session_token: None,
        },
        "us-east-1",
        &PayloadHashMode::ExactSha256(hex::encode(Sha256::digest([]))),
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
    let response = client
        .send_request(builder.body(Full::new(Bytes::new())).unwrap())
        .await
        .unwrap();
    assert_eq!(response.status(), 404);
    let body = response.into_body().collect().await.unwrap().to_bytes();
    assert!(String::from_utf8_lossy(&body).contains("NoSuchBucket"));
    assert!(engine.get_pinned("target", "item").unwrap().is_none());
    drop(client);
    task.await.unwrap().unwrap();
    server.shutdown().await.unwrap();
}

#[test]
fn generic_binary_media_requires_a_filename_extension() {
    use soko_server::derivatives_codec::{DerivativeMediaKind, detect_media_kind};

    assert_eq!(detect_media_kind("application/octet-stream", "png"), None);
    assert_eq!(detect_media_kind("application/octet-stream", "pdf"), None);
    assert_eq!(
        detect_media_kind("application/octet-stream", "a.png"),
        Some(DerivativeMediaKind::Image)
    );
}

#[test]
fn oversized_qpdf_output_is_rejected_before_loading() {
    use soko_server::derivatives_codec::{LinearizeOutcome, linearize_pdf};
    use std::os::unix::fs::PermissionsExt;

    let dir = tempfile::tempdir().unwrap();
    let helper = dir.path().join("qpdf");
    std::fs::write(&helper, "#!/bin/sh\nprintf 123456789 > \"$3\"\n").unwrap();
    std::fs::set_permissions(&helper, std::fs::Permissions::from_mode(0o700)).unwrap();

    assert!(matches!(
        linearize_pdf(b"pdf", &helper, Duration::from_secs(10), 4),
        LinearizeOutcome::Failed(message) if message.contains("output exceeds size limit")
    ));
    assert!(matches!(
        linearize_pdf(b"pdf", &helper, Duration::from_secs(10), 5),
        LinearizeOutcome::Produced(artifact) if artifact.bytes == b"123456789"
    ));
}

#[tokio::test]
async fn derivative_worker_rejects_recreated_destination_instances() {
    use soko_server::derivatives::spawn_derivative_worker;
    use std::{collections::BTreeMap, os::unix::fs::PermissionsExt, path::Path};
    use tokio::sync::oneshot;

    async fn wait_for(path: &Path) {
        tokio::time::timeout(Duration::from_secs(5), async {
            while !path.exists() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("worker did not reach synchronization point");
    }

    for dedicated in [false, true] {
        for threshold in [0, 1024] {
            let dir = tempfile::tempdir().unwrap();
            let helper = dir.path().join("qpdf");
            std::fs::write(
                &helper,
                "#!/bin/sh\nbase=${0%/*}\nif [ ! -e \"$base/ready\" ]; then\n  : > \"$base/ready\"\n  while [ ! -e \"$base/release\" ]; do sleep 0.01; done\nelse\n  : > \"$base/second\"\nfi\nprintf output > \"$3\"\n",
            )
            .unwrap();
            std::fs::set_permissions(&helper, std::fs::Permissions::from_mode(0o700)).unwrap();
            let mut storage = StorageConfig::new(dir.path().join("data"));
            storage.derivatives_enabled = true;
            storage.packed_threshold_bytes = threshold;
            let engine = Arc::new(StorageEngine::open(storage).unwrap());
            engine.create_bucket("source", false).unwrap();
            if dedicated {
                engine.create_bucket("destination", false).unwrap();
            }
            engine.create_bucket("probe", true).unwrap();
            let put = |bucket: &str, key: &str| {
                engine
                    .put_packed(
                        bucket,
                        key,
                        b"pdf",
                        "application/pdf".into(),
                        BTreeMap::new(),
                        None,
                        |_| Ok(()),
                    )
                    .unwrap()
            };
            let source = put("source", "item.pdf");
            let probe = put("probe", "probe.pdf");
            let mut config = ServerConfig::default();
            config.derivatives.enabled = true;
            config.derivatives.max_concurrency = 1;
            config.derivatives.qpdf_bin = helper;
            if dedicated {
                config.derivatives.target_bucket = Some("destination".into());
            }
            let (stop, rx) = oneshot::channel();
            let (handle, worker) =
                spawn_derivative_worker(Arc::new(config), Arc::clone(&engine), rx);
            handle.enqueue_if_eligible(
                "source".into(),
                "item.pdf".into(),
                source.generation,
                "application/pdf".into(),
            );
            wait_for(&dir.path().join("ready")).await;
            let target = if dedicated { "destination" } else { "source" };
            if !dedicated {
                engine
                    .delete_object("source", "item.pdf", |_| Ok(()))
                    .unwrap();
            }
            let old_id = engine.head_bucket(target).unwrap().bucket_id;
            engine.delete_bucket(target).unwrap();
            engine.create_bucket(target, true).unwrap();
            assert_ne!(old_id, engine.head_bucket(target).unwrap().bucket_id);
            std::fs::write(dir.path().join("release"), b"").unwrap();
            handle.enqueue_if_eligible(
                "probe".into(),
                "probe.pdf".into(),
                probe.generation,
                "application/pdf".into(),
            );
            wait_for(&dir.path().join("second")).await;
            let key = if dedicated {
                "source/item.pdf/linearized.pdf"
            } else {
                "_soko_derived/item.pdf/linearized.pdf"
            };
            assert!(
                engine.get_pinned(target, key).unwrap().is_none(),
                "dedicated={dedicated} threshold={threshold}"
            );
            let _ = stop.send(());
            worker.await.unwrap();
        }
    }
}

struct PublicToPrivateSwapHook {
    engine: std::sync::OnceLock<std::sync::Weak<StorageEngine>>,
    armed: std::sync::atomic::AtomicBool,
    swapped: std::sync::atomic::AtomicBool,
}

impl PublicToPrivateSwapHook {
    fn new() -> Self {
        Self {
            engine: std::sync::OnceLock::new(),
            armed: std::sync::atomic::AtomicBool::new(false),
            swapped: std::sync::atomic::AtomicBool::new(false),
        }
    }
}

impl soko_storage::MultipartCommitHook for PublicToPrivateSwapHook {
    fn on_read_snapshot_between_bucket_and_object(&self, bucket: &str, key: &str) {
        use std::{collections::BTreeMap, sync::atomic::Ordering};

        if bucket != "shared" || key != "secret" || !self.armed.swap(false, Ordering::AcqRel) {
            return;
        }
        let engine = self
            .engine
            .get()
            .and_then(std::sync::Weak::upgrade)
            .expect("storage engine handle");
        let old_id = engine.head_bucket("shared").unwrap().bucket_id;
        engine
            .delete_object("shared", "secret", |_| Ok(()))
            .unwrap();
        engine.delete_bucket("shared").unwrap();
        engine.create_bucket("shared", false).unwrap();
        let new_id = engine.head_bucket("shared").unwrap().bucket_id;
        assert_ne!(old_id, new_id);
        engine
            .put_packed(
                "shared",
                "secret",
                b"top-secret-instance-b",
                "text/plain".into(),
                BTreeMap::new(),
                None,
                |_| Ok(()),
            )
            .unwrap();
        self.swapped.store(true, Ordering::Release);
    }
}

#[tokio::test]
async fn public_to_private_bucket_replacement_during_snapshot_blocks_get_head_and_copy() {
    use std::{collections::BTreeMap, sync::atomic::Ordering};

    for mode in [ZeroCopyMode::Auto, ZeroCopyMode::Off] {
        for method in ["GET", "HEAD"] {
            let dir = tempfile::tempdir().unwrap();
            let hook = Arc::new(PublicToPrivateSwapHook::new());
            let engine = Arc::new(
                StorageEngine::open_with_hooks(
                    StorageConfig::new(dir.path().to_path_buf()),
                    Arc::new(soko_storage::NativePlatformIo),
                    Arc::clone(&hook) as Arc<dyn soko_storage::MultipartCommitHook>,
                )
                .unwrap(),
            );
            let _ = hook.engine.set(Arc::downgrade(&engine));
            engine.create_bucket("shared", true).unwrap();
            engine
                .put_packed(
                    "shared",
                    "secret",
                    b"public-instance-a",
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
                public_read: false,
                compact_interval_secs: 0,
                ..ServerConfig::default()
            };
            let server = start_server(config, Arc::clone(&engine)).await.unwrap();
            hook.armed.store(true, Ordering::Release);

            let mut stream = TcpStream::connect(server.addr).await.unwrap();
            let request = format!(
                "{method} /shared/secret HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
            );
            stream.write_all(request.as_bytes()).await.unwrap();
            let mut bytes = Vec::new();
            tokio::time::timeout(Duration::from_secs(3), stream.read_to_end(&mut bytes))
                .await
                .unwrap()
                .unwrap();
            assert!(
                hook.swapped.load(Ordering::Acquire),
                "bucket replacement hook did not fire for {mode:?} {method}"
            );
            let text = String::from_utf8(bytes).unwrap();
            let (headers, body) = text.split_once("\r\n\r\n").unwrap();
            assert!(
                headers.starts_with("HTTP/1.1 403"),
                "expected 403 for {mode:?} {method}, got: {text}"
            );
            assert!(!text.contains("top-secret-instance-b"));
            assert!(!text.contains("public-instance-a"));
            assert!(
                !headers.to_ascii_lowercase().contains("\netag:"),
                "unexpected etag header on 403 {mode:?} {method}: {headers}"
            );
            if method == "HEAD" {
                assert!(body.is_empty());
            } else {
                assert!(body.contains("AccessDenied"), "{text}");
            }
            server.shutdown().await.unwrap();
        }
    }

    let dir = tempfile::tempdir().unwrap();
    let hook = Arc::new(PublicToPrivateSwapHook::new());
    let engine = Arc::new(
        StorageEngine::open_with_hooks(
            StorageConfig::new(dir.path().to_path_buf()),
            Arc::new(soko_storage::NativePlatformIo),
            Arc::clone(&hook) as Arc<dyn soko_storage::MultipartCommitHook>,
        )
        .unwrap(),
    );
    let _ = hook.engine.set(Arc::downgrade(&engine));
    engine.create_bucket("shared", true).unwrap();
    engine.create_bucket("target", false).unwrap();
    engine
        .put_packed(
            "shared",
            "secret",
            b"public-instance-a",
            "text/plain".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();

    let mut config = ServerConfig {
        listen: "127.0.0.1:0".parse().unwrap(),
        public_read: false,
        compact_interval_secs: 0,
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
    let server = start_server_with_clock(
        config,
        Arc::clone(&engine),
        Arc::new(|| Timestamp(1_445_412_480)),
    )
    .await
    .unwrap();
    hook.armed.store(true, Ordering::Release);

    let mut head = HttpRequestHead {
        method: Method::PUT,
        uri: "/target/copied".into(),
        headers: vec![
            ("host".into(), server.addr.to_string()),
            ("x-amz-copy-source".into(), "/shared/secret".into()),
        ],
    };
    sign_request(
        &mut head,
        &Credentials {
            access_key_id: "writer".into(),
            secret_access_key: "writer-secret".into(),
            session_token: None,
        },
        "us-east-1",
        &PayloadHashMode::ExactSha256(hex::encode(Sha256::digest([]))),
        Timestamp(1_445_412_480),
    )
    .unwrap();
    let mut builder = Request::builder().method(Method::PUT).uri("/target/copied");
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
    assert!(hook.swapped.load(Ordering::Acquire));
    assert_eq!(response.status(), 403);
    let body = response.into_body().collect().await.unwrap().to_bytes();
    let body_text = String::from_utf8_lossy(&body);
    assert!(body_text.contains("AccessDenied"), "{body_text}");
    assert!(!body_text.contains("top-secret-instance-b"));
    assert!(engine.get_pinned("target", "copied").unwrap().is_none());
    drop(client);
    task.await.unwrap().unwrap();
    server.shutdown().await.unwrap();
}
