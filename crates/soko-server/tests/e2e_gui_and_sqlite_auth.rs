//! E2E HTTP & S3 integration tests for the dedicated JSON management API listener
//! (`--admin-listen` -> `/api/*`), strict S3-only public listener (`--listen`),
//! SQLite session/role authorization, and dynamic LocalDir/SFTP mounts + S3 access keys.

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
    async fn start(admin_listen: Option<SocketAddr>) -> Self {
        let dir = tempdir().expect("tempdir");
        let data_dir = dir.path().join("data");
        let auth_db = dir.path().join("auth.db");
        let cfg = ServerConfig {
            listen: SocketAddr::from(([127, 0, 0, 1], 0)),
            data_dir: data_dir.clone(),
            auth_db: Some(auth_db),
            admin_listen,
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

    async fn start_with_admin() -> Self {
        Self::start(Some(SocketAddr::from(([127, 0, 0, 1], 0)))).await
    }

    async fn raw_req(
        &self,
        addr: SocketAddr,
        method: Method,
        path: &str,
        cookie: Option<&str>,
        extra_headers: Vec<(String, String)>,
        body: Bytes,
    ) -> (u16, Vec<(String, String)>, Bytes) {
        let host = addr.to_string();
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

    async fn s3_req(
        &self,
        method: Method,
        path: &str,
        extra_headers: Vec<(String, String)>,
        body: Bytes,
    ) -> (u16, Vec<(String, String)>, Bytes) {
        self.raw_req(self.server.addr, method, path, None, extra_headers, body)
            .await
    }

    async fn admin_req(
        &self,
        method: Method,
        path: &str,
        cookie: Option<&str>,
        extra_headers: Vec<(String, String)>,
        body: Bytes,
    ) -> (u16, Vec<(String, String)>, Bytes) {
        let admin_addr = self.server.admin_addr().expect("admin listener enabled");
        self.raw_req(admin_addr, method, path, cookie, extra_headers, body)
            .await
    }

    async fn admin_json_req(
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
        let (status, resp_headers, resp_body) =
            self.admin_req(method, path, cookie, headers, body).await;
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
async fn s3_listener_is_strictly_s3_and_admin_listener_is_disabled_by_default() {
    // 1. Default admin_listen = None: no admin listener is bound.
    let h = TestHarness::start(None).await;
    assert!(h.server.admin_addr().is_none());

    // Even with browser Accept: text/html, GET / routes strictly to S3 ListBuckets (403 XML, never 302).
    let (status, headers, body) = h
        .s3_req(
            Method::GET,
            "/",
            vec![("accept".into(), "text/html,application/xhtml+xml".into())],
            Bytes::new(),
        )
        .await;
    assert_eq!(status, 403);
    assert!(header_value(&headers, "location").is_none());
    assert!(std::str::from_utf8(&body).unwrap().contains("<Error>"));

    // /api/auth/status and /_soko/ are NOT served as GUI/admin on the S3 listener.
    for path in ["/api/auth/status", "/_soko/", "/_soko/api/auth/status"] {
        let (status, headers, body) = h.s3_req(Method::GET, path, Vec::new(), Bytes::new()).await;
        assert_ne!(status, 200, "S3 port must not serve admin/GUI path {path}");
        assert!(header_value(&headers, "location").is_none());
        let text = std::str::from_utf8(&body).unwrap_or("");
        assert!(
            text.contains("<Error>"),
            "expected S3 XML error on S3 port for {path}, got status={status} body={text}"
        );
    }

    h.server.shutdown().await.expect("shutdown s3-only server");

    // 2. With admin_listen enabled, admin runs on a separate socket and serves JSON only (no HTML).
    let h_admin = TestHarness::start_with_admin().await;
    let admin_addr = h_admin.server.admin_addr().expect("admin addr");
    assert_ne!(admin_addr, h_admin.server.addr);

    // Unknown paths on admin listener return 404 JSON (no HTML).
    for unknown in ["/", "/_soko/", "/index.html", "/unknown"] {
        let (status, headers, body) = h_admin
            .admin_json_req(Method::GET, unknown, None, None)
            .await;
        assert_eq!(status, 404, "expected 404 on admin listener for {unknown}");
        assert!(
            header_value(&headers, "content-type")
                .unwrap_or("")
                .contains("application/json")
        );
        assert!(body["error"].is_string());
    }

    // S3 listener remains strictly S3 even when admin_listen is active.
    let (status, headers, body) = h_admin
        .s3_req(
            Method::GET,
            "/",
            vec![("accept".into(), "text/html".into())],
            Bytes::new(),
        )
        .await;
    assert_eq!(status, 403);
    assert!(header_value(&headers, "location").is_none());
    assert!(std::str::from_utf8(&body).unwrap().contains("<Error>"));

    h_admin.server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn setup_session_roles_and_logout_enforce_lean_invariants() {
    let h = TestHarness::start_with_admin().await;

    // Uninitialized status
    let (status, _, body) = h
        .admin_json_req(Method::GET, "/api/auth/status", None, None)
        .await;
    assert_eq!(status, 200);
    assert_eq!(body["initialized"], false);
    assert_eq!(body["authenticated"], false);

    // Protected endpoints deny missing / invalid session (Lean: protected_endpoint_denies_invalid_session)
    for (method, path) in [
        (Method::GET, "/api/buckets"),
        (Method::GET, "/api/keys"),
        (Method::GET, "/api/mounts"),
        (Method::GET, "/api/users"),
        (Method::POST, "/api/auth/logout"),
    ] {
        let (st_none, _, _) = h.admin_json_req(method.clone(), path, None, None).await;
        assert_eq!(st_none, 401, "expected 401 without cookie for {path}");
        let (st_bad, _, _) = h
            .admin_json_req(method, path, Some("soko_session=deadbeef"), None)
            .await;
        assert_eq!(st_bad, 401, "expected 401 with invalid cookie for {path}");
    }

    // Initial admin setup succeeds with Set-Cookie using Path=/
    let (status, headers, body) = h
        .admin_json_req(
            Method::POST,
            "/api/auth/setup",
            None,
            Some(json!({ "username": "admin", "password": "admin-secret-password" })),
        )
        .await;
    assert_eq!(status, 200);
    assert_eq!(body["user"]["username"], "admin");
    assert_eq!(body["user"]["role"], "admin");
    let raw_set_cookie = header_value(&headers, "set-cookie").expect("set-cookie header");
    assert!(
        raw_set_cookie.contains("Path=/;"),
        "expected Path=/ in Set-Cookie, got: {raw_set_cookie}"
    );
    let admin_cookie = extract_cookie_pair(&headers).expect("admin session cookie");

    // Second setup attempt MUST fail with 409 Conflict (Lean: setup_denied_once_initialized)
    let (status, _, _) = h
        .admin_json_req(
            Method::POST,
            "/api/auth/setup",
            None,
            Some(json!({ "username": "admin2", "password": "another-password" })),
        )
        .await;
    assert_eq!(status, 409);

    // Create a non-admin user via admin API
    let (status, _, created_user) = h
        .admin_json_req(
            Method::POST,
            "/api/users",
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
        .admin_json_req(
            Method::POST,
            "/api/auth/login",
            None,
            Some(json!({ "username": "bob", "password": "bob-password-123" })),
        )
        .await;
    assert_eq!(status, 200);
    let bob_cookie = extract_cookie_pair(&headers).expect("bob session cookie");

    // Non-admin can access /api/buckets (200)
    let (status, _, _) = h
        .admin_json_req(Method::GET, "/api/buckets", Some(&bob_cookie), None)
        .await;
    assert_eq!(status, 200);

    // Non-admin MUST be denied on admin endpoints with 403 (Lean: admin_endpoint_denies_non_admin)
    for path in ["/api/keys", "/api/mounts", "/api/users"] {
        let (status, _, _) = h
            .admin_json_req(Method::GET, path, Some(&bob_cookie), None)
            .await;
        assert_eq!(status, 403, "expected 403 for non-admin on {path}");
    }

    // Logout revokes SQLite session so reusing the cookie returns 401
    let (status, _, _) = h
        .admin_json_req(Method::POST, "/api/auth/logout", Some(&bob_cookie), None)
        .await;
    assert_eq!(status, 200);

    let (status, _, _) = h
        .admin_json_req(Method::GET, "/api/buckets", Some(&bob_cookie), None)
        .await;
    assert_eq!(status, 401);

    h.server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn dynamic_local_dir_mount_and_s3_keys_work_immediately_via_admin_and_s3() {
    let h = TestHarness::start_with_admin().await;

    // Setup admin
    let (status, headers, _) = h
        .admin_json_req(
            Method::POST,
            "/api/auth/setup",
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

    // 1. Create dynamic read-only LocalDir mount via Admin API
    let (status, _, mount_resp) = h
        .admin_json_req(
            Method::POST,
            "/api/mounts",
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
        .admin_json_req(
            Method::POST,
            "/api/mounts/local-mount/test",
            Some(&admin_cookie),
            None,
        )
        .await;
    assert_eq!(status, 200);
    assert_eq!(test_body["ok"], true);

    // 3. Browse mounted bucket via Admin API (/objects & /object)
    let (status, _, list_body) = h
        .admin_json_req(
            Method::GET,
            "/api/buckets/local-mount/objects?delimiter=/",
            Some(&admin_cookie),
            None,
        )
        .await;
    assert_eq!(status, 200);
    assert_eq!(list_body["common_prefixes"], json!(["docs/"]));

    let (status, _, obj_bytes) = h
        .admin_req(
            Method::GET,
            "/api/buckets/local-mount/object?key=docs%2Freadme.txt",
            Some(&admin_cookie),
            Vec::new(),
            Bytes::new(),
        )
        .await;
    assert_eq!(status, 200);
    assert_eq!(obj_bytes, Bytes::from_static(b"hello local dir"));

    // 4. Lean invariants: read-only mount denies PUT/DELETE (403); native create/delete bucket returns 409
    let (status, _, _) = h
        .admin_req(
            Method::PUT,
            "/api/buckets/local-mount/object?key=new.txt",
            Some(&admin_cookie),
            Vec::new(),
            Bytes::from_static(b"nope"),
        )
        .await;
    assert_eq!(status, 403);

    let (status, _, _) = h
        .admin_req(
            Method::DELETE,
            "/api/buckets/local-mount/object?key=docs%2Freadme.txt",
            Some(&admin_cookie),
            Vec::new(),
            Bytes::new(),
        )
        .await;
    assert_eq!(status, 403);

    let (status, _, _) = h
        .admin_json_req(
            Method::POST,
            "/api/buckets",
            Some(&admin_cookie),
            Some(json!({ "name": "local-mount" })),
        )
        .await;
    assert_eq!(status, 409);

    let (status, _, _) = h
        .admin_json_req(
            Method::DELETE,
            "/api/buckets/local-mount",
            Some(&admin_cookie),
            None,
        )
        .await;
    assert_eq!(status, 409);

    // 5. Create dynamic S3 access key via Admin API -> immediately authenticates soko-client on S3 listener!
    let (status, _, created_key) = h
        .admin_json_req(
            Method::POST,
            "/api/keys",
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

    // 6. Revoke S3 access key via Admin API -> subsequent S3 request immediately denied with 403
    let (status, _, _) = h
        .admin_json_req(
            Method::DELETE,
            &format!("/api/keys/{ak}"),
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
    let h = TestHarness::start_with_admin().await;

    // Setup admin
    let (status, headers, _) = h
        .admin_json_req(
            Method::POST,
            "/api/auth/setup",
            None,
            Some(json!({ "username": "admin", "password": "secret-password" })),
        )
        .await;
    assert_eq!(status, 200);
    let admin_cookie = extract_cookie_pair(&headers).expect("admin cookie");

    // Start in-process MockSftpServer
    let sftp_root = tempdir().expect("sftp root");
    fs::write(sftp_root.path().join("payload.bin"), b"0123456789ABCDEF").expect("write");

    let env_var_name = "SOKO_E2E_ADMIN_MOCK_SFTP_PW";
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

    // 1. Mount SFTP with PasswordEnv via Admin API
    let (status, _, created_mount) = h
        .admin_json_req(
            Method::POST,
            "/api/mounts",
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
        .admin_json_req(
            Method::POST,
            "/api/mounts",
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

    // Verify GET /api/mounts preserves env_var and NEVER leaks inline secret
    // (Lean: redactSftpAuth_has_no_inline_secret & redactSftpAuth_preserves_env_auth)
    let (status, _, mounts_list) = h
        .admin_json_req(Method::GET, "/api/mounts", Some(&admin_cookie), None)
        .await;
    assert_eq!(status, 200);
    let mounts_str = serde_json::to_string(&mounts_list).expect("serialize");
    assert!(!mounts_str.contains("super-secret-inline-password"));
    assert!(mounts_str.contains(env_var_name));

    // 3. Test Connection on SFTP mount succeeds
    let (status, _, test_resp) = h
        .admin_json_req(
            Method::POST,
            "/api/mounts/sftp-env-bkt/test",
            Some(&admin_cookie),
            None,
        )
        .await;
    assert_eq!(status, 200);
    assert_eq!(test_resp["ok"], true);

    // 4. Create S3 key and read SFTP mount via S3 protocol (full GET + Range GET 206)
    let (status, _, key_resp) = h
        .admin_json_req(
            Method::POST,
            "/api/keys",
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

#[tokio::test]
async fn admin_security_and_mounted_object_meta_regressions() {
    let h = TestHarness::start_with_admin().await;

    // Setup initial admin
    let (status, headers, _) = h
        .admin_json_req(
            Method::POST,
            "/api/auth/setup",
            None,
            Some(json!({ "username": "admin", "password": "secret-password" })),
        )
        .await;
    assert_eq!(status, 200);
    let admin_cookie = extract_cookie_pair(&headers).expect("admin cookie");

    // 1. Admin self-delete returns 400 and cannot lock out the admin
    let (status, _, body) = h
        .admin_json_req(
            Method::DELETE,
            "/api/users/admin",
            Some(&admin_cookie),
            None,
        )
        .await;
    assert_eq!(status, 400);
    assert!(
        body["error"]
            .as_str()
            .unwrap_or("")
            .contains("cannot delete the currently signed-in user")
    );

    // Admin session remains valid and admin user is still present
    let (status, _, users_body) = h
        .admin_json_req(Method::GET, "/api/users", Some(&admin_cookie), None)
        .await;
    assert_eq!(status, 200);
    assert_eq!(
        users_body["users"].as_array().expect("users array").len(),
        1
    );

    // 2. Create native bucket and upload an HTML file -> verify CSP sandbox & nosniff headers
    let (status, _, _) = h
        .admin_json_req(
            Method::POST,
            "/api/buckets",
            Some(&admin_cookie),
            Some(json!({ "name": "native-docs" })),
        )
        .await;
    assert_eq!(status, 201);

    let (status, _, _) = h
        .admin_req(
            Method::PUT,
            "/api/buckets/native-docs/object?key=index.html",
            Some(&admin_cookie),
            vec![("content-type".into(), "text/html".into())],
            Bytes::from_static(b"<script>alert(1)</script>"),
        )
        .await;
    assert_eq!(status, 200);

    let (status, resp_headers, resp_body) = h
        .admin_req(
            Method::GET,
            "/api/buckets/native-docs/object?key=index.html",
            Some(&admin_cookie),
            Vec::new(),
            Bytes::new(),
        )
        .await;
    assert_eq!(status, 200);
    assert_eq!(resp_body, Bytes::from_static(b"<script>alert(1)</script>"));
    assert_eq!(
        header_value(&resp_headers, "content-security-policy"),
        Some("default-src 'none'; sandbox")
    );
    assert_eq!(
        header_value(&resp_headers, "x-content-type-options"),
        Some("nosniff")
    );

    // 3. Mounting over an existing native bucket name returns 409 Conflict (no shadowing)
    let shadow_dir = tempdir().expect("shadow dir");
    fs::write(shadow_dir.path().join("index.html"), b"shadowed").expect("write shadow");
    let (status, _, shadow_err) = h
        .admin_json_req(
            Method::POST,
            "/api/mounts",
            Some(&admin_cookie),
            Some(json!({
                "bucket": "native-docs",
                "public_read": false,
                "config": {
                    "kind": "local_dir",
                    "root_path": shadow_dir.path(),
                    "read_only": false
                }
            })),
        )
        .await;
    assert_eq!(status, 409);
    assert!(
        shadow_err["error"]
            .as_str()
            .unwrap_or("")
            .contains("native bucket")
    );

    // Native object is still served intact
    let (status, _, native_bytes) = h
        .admin_req(
            Method::GET,
            "/api/buckets/native-docs/object?key=index.html",
            Some(&admin_cookie),
            Vec::new(),
            Bytes::new(),
        )
        .await;
    assert_eq!(status, 200);
    assert_eq!(
        native_bytes,
        Bytes::from_static(b"<script>alert(1)</script>")
    );

    // 4. Writable LocalDir mount: PUT / GET / DELETE persists & clears SQLite object_meta Content-Type
    let rw_mount_dir = tempdir().expect("rw mount dir");
    let (status, _, _) = h
        .admin_json_req(
            Method::POST,
            "/api/mounts",
            Some(&admin_cookie),
            Some(json!({
                "bucket": "rw-local",
                "public_read": false,
                "config": {
                    "kind": "local_dir",
                    "root_path": rw_mount_dir.path(),
                    "read_only": false
                }
            })),
        )
        .await;
    assert_eq!(status, 201);

    // PUT with custom Content-Type on mounted LocalDir
    let (status, _, put_body) = h
        .admin_req(
            Method::PUT,
            "/api/buckets/rw-local/object?key=data.bin",
            Some(&admin_cookie),
            vec![("content-type".into(), "application/x-soko-custom".into())],
            Bytes::from_static(b"payload-bytes"),
        )
        .await;
    assert_eq!(status, 200);
    let put_json: Value = serde_json::from_slice(&put_body).expect("put json");
    assert_eq!(put_json["content_type"], "application/x-soko-custom");

    // GET overlays persisted Content-Type from SQLite object_meta + sets CSP sandbox & nosniff
    let (status, get_headers, get_body) = h
        .admin_req(
            Method::GET,
            "/api/buckets/rw-local/object?key=data.bin",
            Some(&admin_cookie),
            Vec::new(),
            Bytes::new(),
        )
        .await;
    assert_eq!(status, 200);
    assert_eq!(get_body, Bytes::from_static(b"payload-bytes"));
    assert_eq!(
        header_value(&get_headers, "content-type"),
        Some("application/x-soko-custom")
    );
    assert_eq!(
        header_value(&get_headers, "content-security-policy"),
        Some("default-src 'none'; sandbox")
    );
    assert_eq!(
        header_value(&get_headers, "x-content-type-options"),
        Some("nosniff")
    );

    // DELETE removes the file AND clears SQLite object_meta
    let (status, _, _) = h
        .admin_req(
            Method::DELETE,
            "/api/buckets/rw-local/object?key=data.bin",
            Some(&admin_cookie),
            Vec::new(),
            Bytes::new(),
        )
        .await;
    assert_eq!(status, 204);

    // Re-create data.bin directly on disk without object_meta -> GET must NOT serve stale custom Content-Type
    fs::write(rw_mount_dir.path().join("data.bin"), b"fresh-bytes").expect("write fresh");
    let (status, fresh_headers, fresh_body) = h
        .admin_req(
            Method::GET,
            "/api/buckets/rw-local/object?key=data.bin",
            Some(&admin_cookie),
            Vec::new(),
            Bytes::new(),
        )
        .await;
    assert_eq!(status, 200);
    assert_eq!(fresh_body, Bytes::from_static(b"fresh-bytes"));
    assert_ne!(
        header_value(&fresh_headers, "content-type"),
        Some("application/x-soko-custom")
    );

    h.server.shutdown().await.expect("shutdown");
}
