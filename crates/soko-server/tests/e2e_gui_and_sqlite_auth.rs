//! E2E HTTP & S3 integration tests for the embedded Web GUI (`/_soko/`),
//! JSON management API (`/_soko/api/*`), SQLite session/role authorization,
//! and dynamic LocalDir/SFTP mounts + S3 access keys.

use std::{fs, net::SocketAddr, sync::Arc};

use bytes::Bytes;
use http::Method;
use serde_json::{Value, json};
use soko_adapters::mock_sftp::{MockSftpConfig, MockSftpServer};
use soko_client::{
    AsyncTransport, ClientError, GetObjectStreamOptions, HyperTransport, SokoClient,
    SokoClientBuilder, TransportRequest,
};
use soko_s3_core::{
    range::RangeSpec,
    types::{AddressingMode, BucketName, Credentials, EndpointConfig, HttpRequestHead, ObjectKey},
};
use soko_server::{
    config::ServerConfig,
    server::{RunningServer, start_server},
};
use soko_storage::{StorageConfig, StorageEngine};
use tempfile::{TempDir, tempdir};

struct TestHarness {
    _dir: TempDir,
    server: RunningServer,
    transport: HyperTransport,
}

impl TestHarness {
    async fn start() -> Self {
        let dir = tempdir().expect("tempdir");
        let data_dir = dir.path().join("data");
        let auth_db = dir.path().join("auth.db");
        let cfg = ServerConfig {
            listen: SocketAddr::from(([127, 0, 0, 1], 0)),
            data_dir: data_dir.clone(),
            auth_db: Some(auth_db),
            gui_enabled: true,
            compact_interval_secs: 0,
            ..Default::default()
        };
        let engine =
            Arc::new(StorageEngine::open(StorageConfig::new(data_dir)).expect("open engine"));
        let server = start_server(cfg, engine).await.expect("start server");
        Self {
            _dir: dir,
            server,
            transport: HyperTransport::new(4),
        }
    }

    async fn req(
        &self,
        method: Method,
        path: &str,
        cookie: Option<&str>,
        extra_headers: Vec<(String, String)>,
        body: Bytes,
    ) -> (u16, Vec<(String, String)>, Bytes) {
        let host = self.server.addr.to_string();
        let mut headers = extra_headers;
        headers.push(("host".into(), host.clone()));
        if let Some(c) = cookie {
            headers.push(("cookie".into(), c.to_owned()));
        }
        let head = HttpRequestHead {
            method,
            uri: format!("http://{host}{path}"),
            headers,
        };
        let resp = self
            .transport
            .send(TransportRequest { head, body })
            .await
            .expect("send request");
        let (resp_head, resp_body) = resp.bytes().await.expect("read body");
        (resp_head.status, resp_head.headers, resp_body)
    }

    async fn json_req(
        &self,
        method: Method,
        path: &str,
        cookie: Option<&str>,
        payload: Option<Value>,
    ) -> (u16, Vec<(String, String)>, Value) {
        let (headers, body) = match payload {
            Some(v) => (
                vec![("content-type".into(), "application/json".into())],
                Bytes::from(serde_json::to_vec(&v).expect("encode json")),
            ),
            None => (Vec::new(), Bytes::new()),
        };
        let (status, resp_headers, resp_body) = self.req(method, path, cookie, headers, body).await;
        let parsed = if resp_body.is_empty() {
            Value::Null
        } else {
            serde_json::from_slice(&resp_body).unwrap_or(Value::Null)
        };
        (status, resp_headers, parsed)
    }

    fn s3_client(&self, access_key_id: &str, secret_access_key: &str) -> SokoClient {
        let endpoint = EndpointConfig {
            endpoint_url: format!("http://{}", self.server.addr),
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
            .expect("build s3 client")
    }
}

fn extract_cookie_pair(headers: &[(String, String)]) -> Option<String> {
    headers
        .iter()
        .find(|(k, _)| k.eq_ignore_ascii_case("set-cookie"))
        .and_then(|(_, v)| v.split(';').next())
        .map(ToOwned::to_owned)
}

fn header_value<'a>(headers: &'a [(String, String)], name: &str) -> Option<&'a str> {
    headers
        .iter()
        .find(|(k, _)| k.eq_ignore_ascii_case(name))
        .map(|(_, v)| v.as_str())
}

#[tokio::test]
async fn static_assets_and_browser_root_redirect_preserve_s3_list_buckets() {
    let h = TestHarness::start().await;

    // 1. Static GUI assets
    let (status, headers, html) = h
        .req(Method::GET, "/_soko/", None, Vec::new(), Bytes::new())
        .await;
    assert_eq!(status, 200);
    assert!(
        header_value(&headers, "content-type")
            .unwrap_or("")
            .contains("text/html")
    );
    assert!(std::str::from_utf8(&html).unwrap().contains("Soko Console"));

    let (status, headers, css) = h
        .req(
            Method::GET,
            "/_soko/style.css",
            None,
            Vec::new(),
            Bytes::new(),
        )
        .await;
    assert_eq!(status, 200);
    assert!(
        header_value(&headers, "content-type")
            .unwrap_or("")
            .contains("text/css")
    );
    assert!(!css.is_empty());

    let (status, headers, js) = h
        .req(Method::GET, "/_soko/app.js", None, Vec::new(), Bytes::new())
        .await;
    assert_eq!(status, 200);
    assert!(
        header_value(&headers, "content-type")
            .unwrap_or("")
            .contains("javascript")
    );
    assert!(!js.is_empty());

    // /_soko redirects to /_soko/
    let (status, headers, _) = h
        .req(Method::GET, "/_soko", None, Vec::new(), Bytes::new())
        .await;
    assert_eq!(status, 302);
    assert_eq!(header_value(&headers, "location"), Some("/_soko/"));

    // 2. Browser GET / with Accept: text/html redirects to /_soko/
    let (status, headers, _) = h
        .req(
            Method::GET,
            "/",
            None,
            vec![("accept".into(), "text/html,application/xhtml+xml".into())],
            Bytes::new(),
        )
        .await;
    assert_eq!(status, 302);
    assert_eq!(header_value(&headers, "location"), Some("/_soko/"));

    // 3. S3 GET / without text/html routes to S3 ListBuckets (403 AccessDenied when unauthenticated, NOT 302)
    let (status, headers, body) = h
        .req(
            Method::GET,
            "/",
            None,
            vec![("accept".into(), "application/xml".into())],
            Bytes::new(),
        )
        .await;
    assert_eq!(status, 403);
    assert!(header_value(&headers, "location").is_none());
    assert!(std::str::from_utf8(&body).unwrap().contains("<Error>"));

    h.server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn setup_session_roles_and_logout_enforce_lean_invariants() {
    let h = TestHarness::start().await;

    // Uninitialized status
    let (status, _, body) = h
        .json_req(Method::GET, "/_soko/api/auth/status", None, None)
        .await;
    assert_eq!(status, 200);
    assert_eq!(body["initialized"], false);
    assert_eq!(body["authenticated"], false);

    // Protected endpoints deny missing / invalid session (Lean: protected_endpoint_denies_invalid_session)
    for (method, path) in [
        (Method::GET, "/_soko/api/buckets"),
        (Method::GET, "/_soko/api/keys"),
        (Method::GET, "/_soko/api/mounts"),
        (Method::GET, "/_soko/api/users"),
        (Method::POST, "/_soko/api/auth/logout"),
    ] {
        let (st_none, _, _) = h.json_req(method.clone(), path, None, None).await;
        assert_eq!(st_none, 401, "expected 401 without cookie for {path}");
        let (st_bad, _, _) = h
            .json_req(method, path, Some("soko_session=deadbeef"), None)
            .await;
        assert_eq!(st_bad, 401, "expected 401 with invalid cookie for {path}");
    }

    // Initial admin setup succeeds with Set-Cookie
    let (status, headers, body) = h
        .json_req(
            Method::POST,
            "/_soko/api/auth/setup",
            None,
            Some(json!({ "username": "admin", "password": "admin-secret-password" })),
        )
        .await;
    assert_eq!(status, 200);
    assert_eq!(body["user"]["username"], "admin");
    assert_eq!(body["user"]["role"], "admin");
    let admin_cookie = extract_cookie_pair(&headers).expect("admin session cookie");

    // Second setup attempt MUST fail with 409 Conflict (Lean: setup_denied_once_initialized)
    let (status, _, _) = h
        .json_req(
            Method::POST,
            "/_soko/api/auth/setup",
            None,
            Some(json!({ "username": "admin2", "password": "another-password" })),
        )
        .await;
    assert_eq!(status, 409);

    // Create a non-admin user via admin API
    let (status, _, created_user) = h
        .json_req(
            Method::POST,
            "/_soko/api/users",
            Some(&admin_cookie),
            Some(json!({
                "username": "bob",
                "password": "bob-password-123",
                "role": "user"
            })),
        )
        .await;
    assert_eq!(status, 201);
    assert_eq!(created_user["role"], "user");

    // Login as non-admin user
    let (status, headers, _) = h
        .json_req(
            Method::POST,
            "/_soko/api/auth/login",
            None,
            Some(json!({ "username": "bob", "password": "bob-password-123" })),
        )
        .await;
    assert_eq!(status, 200);
    let bob_cookie = extract_cookie_pair(&headers).expect("bob session cookie");

    // Non-admin can access /api/buckets (200)
    let (status, _, _) = h
        .json_req(Method::GET, "/_soko/api/buckets", Some(&bob_cookie), None)
        .await;
    assert_eq!(status, 200);

    // Non-admin MUST be denied on admin endpoints with 403 (Lean: admin_endpoint_denies_non_admin)
    for path in ["/_soko/api/keys", "/_soko/api/mounts", "/_soko/api/users"] {
        let (status, _, _) = h.json_req(Method::GET, path, Some(&bob_cookie), None).await;
        assert_eq!(status, 403, "expected 403 for non-admin on {path}");
    }

    // Logout revokes SQLite session so reusing the cookie returns 401
    let (status, _, _) = h
        .json_req(
            Method::POST,
            "/_soko/api/auth/logout",
            Some(&bob_cookie),
            None,
        )
        .await;
    assert_eq!(status, 200);

    let (status, _, _) = h
        .json_req(Method::GET, "/_soko/api/buckets", Some(&bob_cookie), None)
        .await;
    assert_eq!(status, 401);

    h.server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn dynamic_local_dir_mount_and_s3_keys_work_immediately_via_gui_and_s3() {
    let h = TestHarness::start().await;

    // Setup admin
    let (status, headers, _) = h
        .json_req(
            Method::POST,
            "/_soko/api/auth/setup",
            None,
            Some(json!({ "username": "admin", "password": "secret-password" })),
        )
        .await;
    assert_eq!(status, 200);
    let admin_cookie = extract_cookie_pair(&headers).expect("admin cookie");

    // Create a local directory with sample files
    let mount_dir = tempdir().expect("mount dir");
    fs::create_dir_all(mount_dir.path().join("docs")).expect("mkdir");
    fs::write(mount_dir.path().join("docs/readme.txt"), b"hello local dir").expect("write");

    // 1. Create dynamic read-only LocalDir mount via GUI API
    let (status, _, mount_resp) = h
        .json_req(
            Method::POST,
            "/_soko/api/mounts",
            Some(&admin_cookie),
            Some(json!({
                "bucket": "local-mount",
                "public_read": false,
                "config": {
                    "kind": "local_dir",
                    "root_path": mount_dir.path(),
                    "read_only": true
                }
            })),
        )
        .await;
    assert_eq!(status, 201);
    assert_eq!(mount_resp["bucket"], "local-mount");
    assert_eq!(mount_resp["read_only"], true);

    // 2. Test Connection succeeds
    let (status, _, test_body) = h
        .json_req(
            Method::POST,
            "/_soko/api/mounts/local-mount/test",
            Some(&admin_cookie),
            None,
        )
        .await;
    assert_eq!(status, 200);
    assert_eq!(test_body["ok"], true);

    // 3. Browse mounted bucket via GUI API (/objects & /object)
    let (status, _, list_body) = h
        .json_req(
            Method::GET,
            "/_soko/api/buckets/local-mount/objects?delimiter=/",
            Some(&admin_cookie),
            None,
        )
        .await;
    assert_eq!(status, 200);
    assert_eq!(list_body["common_prefixes"], json!(["docs/"]));

    let (status, _, obj_bytes) = h
        .req(
            Method::GET,
            "/_soko/api/buckets/local-mount/object?key=docs%2Freadme.txt",
            Some(&admin_cookie),
            Vec::new(),
            Bytes::new(),
        )
        .await;
    assert_eq!(status, 200);
    assert_eq!(obj_bytes, Bytes::from_static(b"hello local dir"));

    // 4. Lean invariants: read-only mount denies PUT/DELETE (403); native create/delete bucket returns 409
    let (status, _, _) = h
        .req(
            Method::PUT,
            "/_soko/api/buckets/local-mount/object?key=new.txt",
            Some(&admin_cookie),
            Vec::new(),
            Bytes::from_static(b"nope"),
        )
        .await;
    assert_eq!(status, 403);

    let (status, _, _) = h
        .req(
            Method::DELETE,
            "/_soko/api/buckets/local-mount/object?key=docs%2Freadme.txt",
            Some(&admin_cookie),
            Vec::new(),
            Bytes::new(),
        )
        .await;
    assert_eq!(status, 403);

    let (status, _, _) = h
        .json_req(
            Method::POST,
            "/_soko/api/buckets",
            Some(&admin_cookie),
            Some(json!({ "name": "local-mount" })),
        )
        .await;
    assert_eq!(status, 409);

    let (status, _, _) = h
        .json_req(
            Method::DELETE,
            "/_soko/api/buckets/local-mount",
            Some(&admin_cookie),
            None,
        )
        .await;
    assert_eq!(status, 409);

    // 5. Create dynamic S3 access key via GUI API -> immediately authenticates soko-client!
    let (status, _, created_key) = h
        .json_req(
            Method::POST,
            "/_soko/api/keys",
            Some(&admin_cookie),
            Some(json!({
                "description": "e2e-s3-key",
                "caps": {
                    "can_read": true,
                    "can_write": true,
                    "can_delete": true,
                    "can_list": true,
                    "can_admin": true
                },
                "scope": "*"
            })),
        )
        .await;
    assert_eq!(status, 201);
    let ak = created_key["access_key_id"]
        .as_str()
        .expect("access_key_id");
    let sk = created_key["secret_access_key"]
        .as_str()
        .expect("secret_access_key");

    let s3 = h.s3_client(ak, sk);

    // Immediately read LocalDir mount via S3 protocol
    let local_bucket = BucketName::new("local-mount").expect("bucket");
    let local_key = ObjectKey::new("docs/readme.txt").expect("key");
    let fetched = s3
        .get_object(&local_bucket, &local_key)
        .await
        .expect("s3 get on local mount");
    assert_eq!(fetched, Bytes::from_static(b"hello local dir"));

    // Create native bucket & PUT/GET via S3 protocol
    let native_bucket = BucketName::new("native-bkt").expect("bucket");
    let native_key = ObjectKey::new("item.txt").expect("key");
    s3.create_bucket(&native_bucket)
        .await
        .expect("create native bucket");
    s3.put_object(
        &native_bucket,
        &native_key,
        Bytes::from_static(b"native-ok"),
    )
    .await
    .expect("put native");
    assert_eq!(
        s3.get_object(&native_bucket, &native_key)
            .await
            .expect("get native"),
        Bytes::from_static(b"native-ok")
    );

    // 6. Revoke S3 access key via GUI API -> subsequent S3 request immediately denied with 403
    let (status, _, _) = h
        .json_req(
            Method::DELETE,
            &format!("/_soko/api/keys/{ak}"),
            Some(&admin_cookie),
            None,
        )
        .await;
    assert_eq!(status, 204);

    let err = s3
        .get_object(&native_bucket, &native_key)
        .await
        .expect_err("revoked key must fail");
    match err {
        ClientError::S3(s3_err) => assert_eq!(s3_err.status, 403),
        other => panic!("expected 403 S3 error, got {other:?}"),
    }

    h.server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn dynamic_sftp_mount_redacts_secrets_and_serves_s3_range_reads() {
    let h = TestHarness::start().await;

    // Setup admin
    let (status, headers, _) = h
        .json_req(
            Method::POST,
            "/_soko/api/auth/setup",
            None,
            Some(json!({ "username": "admin", "password": "secret-password" })),
        )
        .await;
    assert_eq!(status, 200);
    let admin_cookie = extract_cookie_pair(&headers).expect("admin cookie");

    // Start in-process MockSftpServer
    let sftp_root = tempdir().expect("sftp root");
    fs::write(sftp_root.path().join("payload.bin"), b"0123456789ABCDEF").expect("write");

    let env_var_name = "SOKO_E2E_GUI_MOCK_SFTP_PW";
    let sftp_password = "mock-sftp-password-xyz";
    // SAFETY: unique test env var set before SftpAdapter reads it.
    unsafe {
        std::env::set_var(env_var_name, sftp_password);
    }

    let mock_sftp = MockSftpServer::start(MockSftpConfig {
        root: sftp_root.path().to_path_buf(),
        username: "sftpuser".to_owned(),
        password: Some(sftp_password.to_owned()),
        authorized_public_keys: Vec::new(),
    })
    .await
    .expect("start mock sftp");

    // 1. Mount SFTP with PasswordEnv via GUI API
    let (status, _, created_mount) = h
        .json_req(
            Method::POST,
            "/_soko/api/mounts",
            Some(&admin_cookie),
            Some(json!({
                "bucket": "sftp-env-bkt",
                "public_read": false,
                "config": {
                    "kind": "sftp",
                    "host": "127.0.0.1",
                    "port": mock_sftp.addr.port(),
                    "username": "sftpuser",
                    "auth": {
                        "type": "password_env",
                        "env_var": env_var_name
                    },
                    "remote_root": "/",
                    "read_only": true,
                    "host_key_policy": {
                        "mode": "strict",
                        "sha256_fingerprint": mock_sftp.host_key_fingerprint
                    }
                }
            })),
        )
        .await;
    assert_eq!(status, 201);
    assert_eq!(
        created_mount["config"]["auth"],
        json!({ "type": "password_env", "env_var": env_var_name })
    );

    // 2. Also mount an SFTP with inline password to verify Lean redaction invariant
    let (status, _, inline_mount) = h
        .json_req(
            Method::POST,
            "/_soko/api/mounts",
            Some(&admin_cookie),
            Some(json!({
                "bucket": "sftp-inline-bkt",
                "public_read": false,
                "config": {
                    "kind": "sftp",
                    "host": "127.0.0.1",
                    "port": mock_sftp.addr.port(),
                    "username": "sftpuser",
                    "auth": {
                        "type": "password",
                        "password": "super-secret-inline-password"
                    },
                    "remote_root": "/",
                    "read_only": true,
                    "host_key_policy": { "mode": "accept_any" }
                }
            })),
        )
        .await;
    assert_eq!(status, 201);
    assert_eq!(
        inline_mount["config"]["auth"],
        json!({ "type": "password_env", "env_var": "<redacted>" })
    );

    // Verify GET /_soko/api/mounts preserves env_var and NEVER leaks inline secret
    // (Lean: redactSftpAuth_has_no_inline_secret & redactSftpAuth_preserves_env_auth)
    let (status, _, mounts_list) = h
        .json_req(Method::GET, "/_soko/api/mounts", Some(&admin_cookie), None)
        .await;
    assert_eq!(status, 200);
    let mounts_str = serde_json::to_string(&mounts_list).expect("serialize");
    assert!(!mounts_str.contains("super-secret-inline-password"));
    assert!(mounts_str.contains(env_var_name));

    // 3. Test Connection on SFTP mount succeeds
    let (status, _, test_resp) = h
        .json_req(
            Method::POST,
            "/_soko/api/mounts/sftp-env-bkt/test",
            Some(&admin_cookie),
            None,
        )
        .await;
    assert_eq!(status, 200);
    assert_eq!(test_resp["ok"], true);

    // 4. Create S3 key and read SFTP mount via S3 protocol (full GET + Range GET 206)
    let (status, _, key_resp) = h
        .json_req(
            Method::POST,
            "/_soko/api/keys",
            Some(&admin_cookie),
            Some(json!({
                "description": "sftp-reader",
                "caps": { "can_read": true, "can_list": true },
                "scope": ["sftp-env-bkt"]
            })),
        )
        .await;
    assert_eq!(status, 201);
    let s3 = h.s3_client(
        key_resp["access_key_id"].as_str().expect("ak"),
        key_resp["secret_access_key"].as_str().expect("sk"),
    );

    let bucket = BucketName::new("sftp-env-bkt").expect("bucket");
    let key = ObjectKey::new("payload.bin").expect("key");

    let full = s3.get_object(&bucket, &key).await.expect("s3 full get");
    assert_eq!(full, Bytes::from_static(b"0123456789ABCDEF"));

    let (head, resp) = s3
        .get_object_stream_with_options(
            &bucket,
            &key,
            &GetObjectStreamOptions {
                range: Some(RangeSpec::Closed {
                    first: 10,
                    last: 15,
                }),
                ..Default::default()
            },
        )
        .await
        .expect("s3 range get");
    assert_eq!(head.status, 206);
    let (_, partial) = resp.bytes().await.expect("read range bytes");
    assert_eq!(partial, Bytes::from_static(b"ABCDEF"));

    drop(mock_sftp);
    h.server.shutdown().await.expect("shutdown");
}
