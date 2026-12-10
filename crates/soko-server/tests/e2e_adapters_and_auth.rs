//! E2E tests for SQLite S3 credentials, `LocalDir`/`SFTP` mounts over S3 protocol,
//! and `soko user` CLI subcommands.

mod common_sftp;

use std::{
    fs,
    net::SocketAddr,
    process::Command,
    sync::Arc,
    time::{SystemTime, UNIX_EPOCH},
};

use bytes::Bytes;
use http::Method;
use sha2::{Digest, Sha256};
use soko_adapters::{
    LocalDirMountConfig, MountBackendConfig, SftpAuthConfig, SftpHostKeyPolicy, SftpMountConfig,
};
use soko_auth::{AuthStore, MountRecord};
use soko_client::{
    AsyncTransport, ClientError, GetObjectStreamOptions, HyperTransport, ListObjectsV2Input,
    SokoClient, SokoClientBuilder, TransportRequest,
};
use soko_s3_core::{
    range::RangeSpec,
    sigv4::{self, PayloadHashMode},
    types::{
        AddressingMode, BucketName, BucketScope, Capabilities, Credentials, EndpointConfig,
        HttpRequestHead, ObjectKey, Timestamp,
    },
    xml::parse_list_buckets_xml,
};
use soko_server::{
    config::{MountEntryConfig, ServerConfig},
    server::start_server,
};
use soko_storage::{StorageConfig, StorageEngine};
use tempfile::tempdir;

fn all_caps() -> Capabilities {
    Capabilities {
        can_read: true,
        can_write: true,
        can_delete: true,
        can_list: true,
        can_admin: true,
    }
}

fn build_client(addr: SocketAddr, access_key_id: &str, secret_access_key: &str) -> SokoClient {
    let endpoint = EndpointConfig {
        endpoint_url: format!("http://{addr}"),
        region: "us-east-1".into(),
        addressing: AddressingMode::PathStyle,
    };
    SokoClientBuilder::new(endpoint)
        .credentials(Credentials {
            access_key_id: access_key_id.to_owned(),
            secret_access_key: secret_access_key.to_owned(),
            session_token: None,
        })
        .max_retries(0)
        .build()
        .expect("build client")
}

fn now_ts() -> Timestamp {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    Timestamp(i64::try_from(secs).unwrap_or(i64::MAX))
}

async fn signed_raw_request(
    addr: SocketAddr,
    creds: &Credentials,
    method: Method,
    path: &str,
    extra_headers: Vec<(String, String)>,
    body: Bytes,
) -> (u16, Vec<(String, String)>, Bytes) {
    let host = addr.to_string();
    let mut headers = extra_headers;
    headers.push(("host".into(), host.clone()));
    let mut head = HttpRequestHead {
        method,
        uri: format!("http://{host}{path}"),
        headers,
    };
    let hash = hex::encode(Sha256::digest(&body));
    sigv4::sign_request(
        &mut head,
        creds,
        "us-east-1",
        &PayloadHashMode::ExactSha256(hash),
        now_ts(),
    )
    .expect("sign request");

    let transport = HyperTransport::new(4);
    let resp = transport
        .send(TransportRequest { head, body })
        .await
        .expect("send request");
    let (resp_head, resp_body) = resp.bytes().await.expect("read response");
    (resp_head.status, resp_head.headers, resp_body)
}

#[tokio::test]
async fn sqlite_s3_key_auth_and_revocation() {
    let dir = tempdir().expect("tempdir");
    let data_dir = dir.path().join("data");
    let auth_db = dir.path().join("auth.db");

    let cfg = ServerConfig {
        listen: SocketAddr::from(([127, 0, 0, 1], 0)),
        data_dir: data_dir.clone(),
        auth_db: Some(auth_db),
        compact_interval_secs: 0,
        ..Default::default()
    };

    let engine = Arc::new(StorageEngine::open(StorageConfig::new(data_dir)).expect("open engine"));
    let server = start_server(cfg, engine).await.expect("start server");

    let store = server.auth_store().expect("auth store enabled").clone();
    let created = store
        .create_access_key(all_caps(), BucketScope::All, None, "e2e-key")
        .expect("create access key");

    let client = build_client(
        server.addr,
        &created.access_key_id,
        &created.secret_access_key,
    );
    let bucket = BucketName::new("dyn-bucket").expect("bucket");
    let key = ObjectKey::new("hello.txt").expect("key");

    client.create_bucket(&bucket).await.expect("create bucket");
    client
        .put_object(&bucket, &key, Bytes::from_static(b"0123456789abcdef"))
        .await
        .expect("put object");

    let head = client.head_object(&bucket, &key).await.expect("head");
    assert_eq!(head.content_length, Some(16));

    let full = client.get_object(&bucket, &key).await.expect("get");
    assert_eq!(full, Bytes::from_static(b"0123456789abcdef"));

    let (range_head, range_resp) = client
        .get_object_stream_with_options(
            &bucket,
            &key,
            &GetObjectStreamOptions {
                range: Some(RangeSpec::Closed { first: 4, last: 9 }),
                ..Default::default()
            },
        )
        .await
        .expect("range get");
    assert_eq!(range_head.status, 206);
    assert_eq!(
        range_resp.bytes().await.expect("range bytes").1,
        Bytes::from_static(b"456789")
    );

    let listed = client
        .list_objects_v2_page(&bucket, &ListObjectsV2Input::default())
        .await
        .expect("list");
    assert_eq!(listed.contents.len(), 1);
    assert_eq!(listed.contents[0].key, "hello.txt");

    // Disable key -> immediate 403 AccessDenied.
    store
        .set_access_key_enabled(&created.access_key_id, false)
        .expect("disable key");
    let err = client
        .get_object(&bucket, &key)
        .await
        .expect_err("disabled key denied");
    assert!(matches!(err, ClientError::S3(ref s3) if s3.status == 403));

    // Re-enable -> works again.
    store
        .set_access_key_enabled(&created.access_key_id, true)
        .expect("re-enable key");
    assert_eq!(
        client.get_object(&bucket, &key).await.expect("get again"),
        Bytes::from_static(b"0123456789abcdef")
    );

    client.delete_object(&bucket, &key).await.expect("delete");

    // Delete key -> immediate 403 AccessDenied.
    assert!(
        store
            .delete_access_key(&created.access_key_id)
            .expect("delete key")
    );
    let err = client.list_buckets().await.expect_err("deleted key denied");
    assert!(matches!(err, ClientError::S3(ref s3) if s3.status == 403));

    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn local_dir_mount_over_s3_protocol() {
    let dir = tempdir().expect("tempdir");
    let data_dir = dir.path().join("data");
    let auth_db = dir.path().join("auth.db");
    let rw_root = dir.path().join("local-rw");
    let ro_root = dir.path().join("local-ro");
    fs::create_dir_all(rw_root.join("docs")).expect("mkdir rw");
    fs::create_dir_all(&ro_root).expect("mkdir ro");
    fs::write(rw_root.join("top.txt"), b"top-level").expect("write top");
    fs::write(rw_root.join("docs/a.txt"), b"alpha-0123456789").expect("write a");
    fs::write(rw_root.join("docs/b.txt"), b"beta").expect("write b");
    fs::write(ro_root.join("readonly.txt"), b"immutable-content").expect("write ro");

    // Pre-register the read-only mount in SQLite to verify startup loading from auth.db.
    {
        let store = AuthStore::open(&auth_db).expect("open auth db");
        let ro_cfg = MountBackendConfig::LocalDir(LocalDirMountConfig {
            root_path: ro_root.clone(),
            read_only: true,
        });
        store
            .upsert_mount(&MountRecord {
                bucket: "local-ro".into(),
                adapter_kind: "local_dir".into(),
                config_json: serde_json::to_string(&ro_cfg).expect("json"),
                public_read: false,
                enabled: true,
                created_at: 1_700_000_000,
                updated_at: 1_700_000_000,
            })
            .expect("upsert ro mount");
    }

    let cfg = ServerConfig {
        listen: SocketAddr::from(([127, 0, 0, 1], 0)),
        data_dir: data_dir.clone(),
        auth_db: Some(auth_db),
        compact_interval_secs: 0,
        mounts: vec![MountEntryConfig {
            bucket: "local-rw".into(),
            public_read: false,
            config: MountBackendConfig::LocalDir(LocalDirMountConfig {
                root_path: rw_root.clone(),
                read_only: false,
            }),
        }],
        ..Default::default()
    };

    let engine = Arc::new(StorageEngine::open(StorageConfig::new(data_dir)).expect("open engine"));
    let server = start_server(cfg, engine).await.expect("start server");

    let store = server.auth_store().expect("auth store").clone();
    let created = store
        .create_access_key(all_caps(), BucketScope::All, None, "mount-key")
        .expect("create key");
    let creds = Credentials {
        access_key_id: created.access_key_id.clone(),
        secret_access_key: created.secret_access_key.clone(),
        session_token: None,
    };
    let client = build_client(
        server.addr,
        &created.access_key_id,
        &created.secret_access_key,
    );

    let rw_bucket = BucketName::new("local-rw").expect("rw");
    let ro_bucket = BucketName::new("local-ro").expect("ro");
    let native_bucket = BucketName::new("native-dst").expect("native");

    client
        .create_bucket(&native_bucket)
        .await
        .expect("create native bucket");

    // ListBuckets merges native + mounted buckets, sorted.
    let list_xml = client.list_buckets().await.expect("list buckets");
    let buckets = parse_list_buckets_xml(std::str::from_utf8(&list_xml).expect("utf8"))
        .expect("parse buckets");
    let names: Vec<&str> = buckets.iter().map(|b| b.name.as_str()).collect();
    assert_eq!(names, vec!["local-ro", "local-rw", "native-dst"]);

    // HeadBucket succeeds on mounted buckets; CreateBucket/DeleteBucket reject collisions with 409.
    client.head_bucket(&rw_bucket).await.expect("head rw");
    client.head_bucket(&ro_bucket).await.expect("head ro");
    let create_err = client
        .create_bucket(&rw_bucket)
        .await
        .expect_err("create collision");
    assert!(matches!(create_err, ClientError::S3(ref s3) if s3.status == 409));
    let delete_err = client
        .delete_bucket(&rw_bucket)
        .await
        .expect_err("delete collision");
    assert!(matches!(delete_err, ClientError::S3(ref s3) if s3.status == 409));

    // ListObjectsV2 with delimiter returns CommonPrefixes.
    let page = client
        .list_objects_v2_page(
            &rw_bucket,
            &ListObjectsV2Input {
                delimiter: Some("/".into()),
                ..Default::default()
            },
        )
        .await
        .expect("list delimiter");
    assert_eq!(page.contents.len(), 1);
    assert_eq!(page.contents[0].key, "top.txt");
    assert_eq!(page.common_prefixes, vec!["docs/".to_owned()]);

    // HeadObject, GetObject, Range GET 206, and If-None-Match 304.
    let key_a = ObjectKey::new("docs/a.txt").expect("key a");
    let head = client
        .head_object(&rw_bucket, &key_a)
        .await
        .expect("head a");
    assert_eq!(head.content_length, Some(16));
    assert_eq!(
        client.get_object(&rw_bucket, &key_a).await.expect("get a"),
        Bytes::from_static(b"alpha-0123456789")
    );

    let (range_head, range_resp) = client
        .get_object_stream_with_options(
            &rw_bucket,
            &key_a,
            &GetObjectStreamOptions {
                range: Some(RangeSpec::Closed { first: 6, last: 11 }),
                ..Default::default()
            },
        )
        .await
        .expect("range get");
    assert_eq!(range_head.status, 206);
    assert_eq!(
        range_resp.bytes().await.expect("range bytes").1,
        Bytes::from_static(b"012345")
    );

    let etag_header = head.etag.as_ref().expect("etag").to_string();
    let not_mod = client
        .get_object_stream_with_options(
            &rw_bucket,
            &key_a,
            &GetObjectStreamOptions {
                if_none_match: Some(etag_header),
                ..Default::default()
            },
        )
        .await;
    assert!(matches!(not_mod, Err(ClientError::NotModified304)));

    // PutObject with custom Content-Type + x-amz-meta-* persisted in SQLite.
    let (put_status, _, _) = signed_raw_request(
        server.addr,
        &creds,
        Method::PUT,
        "/local-rw/uploaded.bin",
        vec![
            ("content-type".into(), "application/x-custom".into()),
            ("x-amz-meta-author".into(), "alice".into()),
        ],
        Bytes::from_static(b"custom-payload"),
    )
    .await;
    assert_eq!(put_status, 200);

    let (head_status, head_headers, _) = signed_raw_request(
        server.addr,
        &creds,
        Method::HEAD,
        "/local-rw/uploaded.bin",
        vec![],
        Bytes::new(),
    )
    .await;
    assert_eq!(head_status, 200);
    assert!(
        head_headers
            .iter()
            .any(|(k, v)| k.eq_ignore_ascii_case("content-type") && v == "application/x-custom")
    );
    assert!(
        head_headers
            .iter()
            .any(|(k, v)| k.eq_ignore_ascii_case("x-amz-meta-author") && v == "alice")
    );

    // CopyObject from LocalDir -> native bucket preserves body & metadata.
    let uploaded_key = ObjectKey::new("uploaded.bin").expect("uploaded");
    let copied_key = ObjectKey::new("copied-from-local.bin").expect("copied");
    client
        .copy_object(&rw_bucket, &uploaded_key, &native_bucket, &copied_key)
        .await
        .expect("copy local -> native");
    assert_eq!(
        client
            .get_object(&native_bucket, &copied_key)
            .await
            .expect("get copied"),
        Bytes::from_static(b"custom-payload")
    );
    let (native_head_status, native_head_headers, _) = signed_raw_request(
        server.addr,
        &creds,
        Method::HEAD,
        "/native-dst/copied-from-local.bin",
        vec![],
        Bytes::new(),
    )
    .await;
    assert_eq!(native_head_status, 200);
    assert!(
        native_head_headers
            .iter()
            .any(|(k, v)| k.eq_ignore_ascii_case("x-amz-meta-author") && v == "alice")
    );

    // DeleteObject removes file and clears SQLite object_meta.
    client
        .delete_object(&rw_bucket, &uploaded_key)
        .await
        .expect("delete uploaded");
    assert!(
        store
            .get_object_meta("local-rw", "uploaded.bin")
            .expect("check meta")
            .is_none()
    );

    // Read-only mount allows GET but rejects PUT and DELETE with 403.
    let ro_key = ObjectKey::new("readonly.txt").expect("ro key");
    assert_eq!(
        client
            .get_object(&ro_bucket, &ro_key)
            .await
            .expect("get ro"),
        Bytes::from_static(b"immutable-content")
    );
    let ro_put_err = client
        .put_object(&ro_bucket, &ro_key, Bytes::from_static(b"nope"))
        .await
        .expect_err("ro put denied");
    assert!(matches!(ro_put_err, ClientError::S3(ref s3) if s3.status == 403));
    let ro_del_err = client
        .delete_object(&ro_bucket, &ro_key)
        .await
        .expect_err("ro delete denied");
    assert!(matches!(ro_del_err, ClientError::S3(ref s3) if s3.status == 403));

    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn sftp_mount_over_s3_protocol() {
    let dir = tempdir().expect("tempdir");
    let sftp_root = dir.path().join("sftp-root");
    fs::create_dir_all(&sftp_root).expect("mkdir sftp root");
    let (sftp_port, fingerprint, sftp_task) = common_sftp::start_mock_sftp_server(&sftp_root).await;

    let data_dir = dir.path().join("data");
    let mut cfg = ServerConfig {
        listen: SocketAddr::from(([127, 0, 0, 1], 0)),
        data_dir: data_dir.clone(),
        compact_interval_secs: 0,
        mounts: vec![MountEntryConfig {
            bucket: "sftp-bucket".into(),
            public_read: false,
            config: MountBackendConfig::Sftp(SftpMountConfig {
                host: "127.0.0.1".into(),
                port: sftp_port,
                username: common_sftp::SFTP_USER.into(),
                auth: SftpAuthConfig::Password {
                    password: common_sftp::SFTP_PASS.into(),
                },
                remote_root: "/".into(),
                read_only: false,
                host_key_policy: SftpHostKeyPolicy::Strict {
                    sha256_fingerprint: fingerprint,
                },
            }),
        }],
        ..Default::default()
    };
    cfg.add_bootstrap_key("AKIASFTP".into(), "SECRETSFTP".into());

    let engine = Arc::new(StorageEngine::open(StorageConfig::new(data_dir)).expect("open engine"));
    let server = start_server(cfg, engine).await.expect("start server");
    let client = build_client(server.addr, "AKIASFTP", "SECRETSFTP");

    let bucket = BucketName::new("sftp-bucket").expect("bucket");
    let key = ObjectKey::new("nested/hello.txt").expect("key");

    client.head_bucket(&bucket).await.expect("head sftp bucket");
    client
        .put_object(&bucket, &key, Bytes::from_static(b"sftp-hello-world!"))
        .await
        .expect("put over sftp");

    let page = client
        .list_objects_v2_page(&bucket, &ListObjectsV2Input::default())
        .await
        .expect("list over sftp");
    assert_eq!(page.contents.len(), 1);
    assert_eq!(page.contents[0].key, "nested/hello.txt");

    let head = client.head_object(&bucket, &key).await.expect("head sftp");
    assert_eq!(head.content_length, Some(17));

    let full = client.get_object(&bucket, &key).await.expect("get sftp");
    assert_eq!(full, Bytes::from_static(b"sftp-hello-world!"));

    let (range_head, range_resp) = client
        .get_object_stream_with_options(
            &bucket,
            &key,
            &GetObjectStreamOptions {
                range: Some(RangeSpec::Closed { first: 5, last: 9 }),
                ..Default::default()
            },
        )
        .await
        .expect("range get over sftp");
    assert_eq!(range_head.status, 206);
    assert_eq!(
        range_resp.bytes().await.expect("range bytes").1,
        Bytes::from_static(b"hello")
    );

    client
        .delete_object(&bucket, &key)
        .await
        .expect("delete over sftp");
    let missing = client
        .head_object(&bucket, &key)
        .await
        .expect_err("deleted sftp object missing");
    assert!(matches!(missing, ClientError::S3(ref s3) if s3.status == 404));

    server.shutdown().await.expect("shutdown");
    sftp_task.abort();
}

#[test]
fn cli_user_subcommands() {
    let dir = tempdir().expect("tempdir");
    let auth_db = dir.path().join("auth.db");
    let bin = env!("CARGO_BIN_EXE_soko-server");

    let out = Command::new(bin)
        .args([
            "user",
            "create",
            "alice",
            "--password",
            "secret-admin",
            "--role",
            "admin",
            "--auth-db",
        ])
        .arg(&auth_db)
        .output()
        .expect("run user create alice");
    assert!(
        out.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );

    let out = Command::new(bin)
        .args([
            "user",
            "create",
            "bob",
            "--password",
            "pw-one",
            "--role",
            "user",
            "--auth-db",
        ])
        .arg(&auth_db)
        .output()
        .expect("run user create bob");
    assert!(
        out.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );

    let list = Command::new(bin)
        .args(["user", "list", "--auth-db"])
        .arg(&auth_db)
        .output()
        .expect("run user list");
    assert!(list.status.success());
    let stdout = String::from_utf8_lossy(&list.stdout);
    assert!(stdout.contains("alice\tadmin\tenabled"));
    assert!(stdout.contains("bob\tuser\tenabled"));

    let passwd = Command::new(bin)
        .args(["user", "passwd", "bob", "--password", "pw-two", "--auth-db"])
        .arg(&auth_db)
        .output()
        .expect("run user passwd");
    assert!(passwd.status.success());

    let store = AuthStore::open(&auth_db).expect("open auth db");
    assert!(
        store
            .verify_user("bob", "pw-one")
            .expect("verify old")
            .is_none()
    );
    assert!(
        store
            .verify_user("bob", "pw-two")
            .expect("verify new")
            .is_some()
    );

    let del = Command::new(bin)
        .args(["user", "delete", "bob", "--auth-db"])
        .arg(&auth_db)
        .output()
        .expect("run user delete");
    assert!(del.status.success());
    assert!(
        store
            .verify_user("bob", "pw-two")
            .expect("verify deleted")
            .is_none()
    );
}
