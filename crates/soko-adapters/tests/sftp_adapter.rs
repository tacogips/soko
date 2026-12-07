use std::fs;
use std::path::PathBuf;
use std::sync::Mutex;

use bytes::Bytes;
use russh::keys::PrivateKey;
use russh::keys::ssh_key::LineEnding;
use russh::keys::ssh_key::private::Ed25519Keypair;
use soko_adapters::mock_sftp::{MockSftpConfig, MockSftpServer};
use soko_adapters::{
    AdapterError, AdapterKind, AdapterListRequest, BucketAdapter, LocalDirMountConfig,
    MountBackendConfig, SftpAdapter, SftpAuthConfig, SftpHostKeyPolicy, SftpMountConfig,
};
use tempfile::tempdir;

const TEST_USER: &str = "tester";
const TEST_PASS: &str = "s3cret-pass";

/// Serializes process-wide environment variable mutations in tests.
static ENV_LOCK: Mutex<()> = Mutex::new(());

fn generate_ephemeral_ed25519() -> (PrivateKey, String, String) {
    let mut seed = [0u8; 32];
    getrandom::fill(&mut seed).expect("fill ed25519 seed");
    let key = PrivateKey::from(Ed25519Keypair::from_seed(&seed));
    let public_openssh = key
        .public_key()
        .to_openssh()
        .expect("format openssh public key");
    let private_pem = key
        .to_openssh(LineEnding::LF)
        .expect("format openssh private key")
        .to_string();
    (key, public_openssh, private_pem)
}

#[tokio::test]
async fn sftp_adapter_end_to_end() {
    let dir = tempdir().expect("create tempdir");
    fs::create_dir_all(dir.path().join("data/docs")).expect("create seed dirs");
    fs::write(dir.path().join("data/hello.txt"), b"0123456789abcdef").expect("write seed");
    fs::write(dir.path().join("data/docs/guide.md"), b"# Guide").expect("write guide");

    let server = MockSftpServer::start(MockSftpConfig {
        root: dir.path().to_path_buf(),
        username: TEST_USER.to_owned(),
        password: Some(TEST_PASS.to_owned()),
        authorized_public_keys: Vec::new(),
    })
    .await
    .expect("start mock sftp server");
    let port = server.port();
    let fingerprint = server.host_key_fingerprint().to_owned();

    // 1. Strict host key policy + password auth.
    let adapter = SftpAdapter::new(SftpMountConfig {
        host: "127.0.0.1".to_owned(),
        port,
        username: TEST_USER.to_owned(),
        auth: SftpAuthConfig::Password {
            password: TEST_PASS.to_owned(),
        },
        remote_root: "/data".to_owned(),
        read_only: false,
        host_key_policy: SftpHostKeyPolicy::Strict {
            sha256_fingerprint: fingerprint.clone(),
        },
    })
    .expect("create sftp adapter");

    assert_eq!(adapter.kind(), AdapterKind::Sftp);
    assert!(!adapter.is_read_only());

    adapter.health_check().await.expect("health check");

    // 2. Head & full get.
    let head = adapter.head_object("hello.txt").await.expect("head object");
    assert_eq!(head.size, 16);
    assert_eq!(head.content_type, "text/plain; charset=utf-8");

    let (get_meta, body) = adapter
        .get_object("hello.txt", None)
        .await
        .expect("full get");
    assert_eq!(get_meta.etag, head.etag);
    assert_eq!(body.as_ref(), b"0123456789abcdef");

    // 3. Ranged get (valid & invalid).
    let (_, slice) = adapter
        .get_object("hello.txt", Some((4, 9)))
        .await
        .expect("ranged get");
    assert_eq!(slice.as_ref(), b"456789");

    assert!(matches!(
        adapter.get_object("hello.txt", Some((20, 25))).await,
        Err(AdapterError::RangeNotSatisfiable)
    ));

    // 4. Put (auto-creating nested parent directories) & verify.
    let put_meta = adapter
        .put_object(
            "uploads/2026/note.json",
            Bytes::from_static(br#"{"ok":true}"#),
            None,
        )
        .await
        .expect("put nested object");
    assert_eq!(put_meta.size, 11);
    assert_eq!(put_meta.content_type, "application/json");

    let (_, fetched) = adapter
        .get_object("uploads/2026/note.json", None)
        .await
        .expect("get uploaded object");
    assert_eq!(fetched.as_ref(), br#"{"ok":true}"#);

    // 5. Recursive list_objects_v2 with delimiter.
    let listed = adapter
        .list_objects_v2(&AdapterListRequest {
            prefix: String::new(),
            delimiter: Some("/".to_owned()),
            start_after: None,
            continuation_token: None,
            max_keys: 100,
        })
        .await
        .expect("list root");
    assert_eq!(
        listed
            .objects
            .iter()
            .map(|o| o.key.as_str())
            .collect::<Vec<_>>(),
        vec!["hello.txt"]
    );
    assert_eq!(
        listed.common_prefixes,
        vec!["docs/".to_owned(), "uploads/".to_owned()]
    );

    // 6. Delete & confirm NotFound.
    adapter
        .delete_object("uploads/2026/note.json")
        .await
        .expect("delete object");
    assert!(matches!(
        adapter.head_object("uploads/2026/note.json").await,
        Err(AdapterError::NotFound)
    ));

    // 7. Path traversal rejection (before network).
    assert!(matches!(
        adapter.head_object("../etc/passwd").await,
        Err(AdapterError::InvalidKey(_))
    ));
    assert!(matches!(
        adapter.get_object("a\\b", None).await,
        Err(AdapterError::InvalidKey(_))
    ));

    // 8. Read-only enforcement.
    let ro_adapter = SftpAdapter::new(SftpMountConfig {
        host: "127.0.0.1".to_owned(),
        port,
        username: TEST_USER.to_owned(),
        auth: SftpAuthConfig::Password {
            password: TEST_PASS.to_owned(),
        },
        remote_root: "/data".to_owned(),
        read_only: true,
        host_key_policy: SftpHostKeyPolicy::AcceptAny,
    })
    .expect("create ro sftp adapter");

    assert!(ro_adapter.is_read_only());
    assert!(matches!(
        ro_adapter
            .put_object("ro.txt", Bytes::from_static(b"x"), None)
            .await,
        Err(AdapterError::ReadOnly)
    ));
    assert!(matches!(
        ro_adapter.delete_object("hello.txt").await,
        Err(AdapterError::ReadOnly)
    ));

    // 9. Wrong password rejection.
    let bad_auth = SftpAdapter::new(SftpMountConfig {
        host: "127.0.0.1".to_owned(),
        port,
        username: TEST_USER.to_owned(),
        auth: SftpAuthConfig::Password {
            password: "wrong-password".to_owned(),
        },
        remote_root: "/data".to_owned(),
        read_only: true,
        host_key_policy: SftpHostKeyPolicy::AcceptAny,
    })
    .expect("create bad_auth adapter");
    assert!(matches!(
        bad_auth.health_check().await,
        Err(AdapterError::AccessDenied(_))
    ));

    // 10. Host key mismatch rejection under Strict policy.
    let bad_fp = SftpAdapter::new(SftpMountConfig {
        host: "127.0.0.1".to_owned(),
        port,
        username: TEST_USER.to_owned(),
        auth: SftpAuthConfig::Password {
            password: TEST_PASS.to_owned(),
        },
        remote_root: "/data".to_owned(),
        read_only: true,
        host_key_policy: SftpHostKeyPolicy::Strict {
            sha256_fingerprint: "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA".to_owned(),
        },
    })
    .expect("create bad_fp adapter");
    assert!(matches!(
        bad_fp.health_check().await,
        Err(AdapterError::Connection(_))
    ));

    server.shutdown();
}

#[tokio::test]
async fn sftp_password_env_auth_succeeds_and_fails_when_unset() {
    let dir = tempdir().expect("create tempdir");
    fs::write(dir.path().join("ping.txt"), b"pong").expect("write seed");

    let server = MockSftpServer::start(MockSftpConfig {
        root: dir.path().to_path_buf(),
        username: TEST_USER.to_owned(),
        password: Some(TEST_PASS.to_owned()),
        authorized_public_keys: Vec::new(),
    })
    .await
    .expect("start mock sftp server");

    let env_name = "SOKO_TEST_SFTP_PASSWORD_ENV";
    let missing_env = "SOKO_TEST_SFTP_PASSWORD_UNSET";

    {
        let _guard = ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        // SAFETY: Serialized by ENV_LOCK with a test-unique variable name.
        unsafe {
            std::env::set_var(env_name, TEST_PASS);
            std::env::remove_var(missing_env);
        }
    }

    let ok_adapter = SftpAdapter::new(SftpMountConfig {
        host: "127.0.0.1".to_owned(),
        port: server.port(),
        username: TEST_USER.to_owned(),
        auth: SftpAuthConfig::PasswordEnv {
            env_var: env_name.to_owned(),
        },
        remote_root: "/".to_owned(),
        read_only: true,
        host_key_policy: SftpHostKeyPolicy::Strict {
            sha256_fingerprint: server.host_key_fingerprint().to_owned(),
        },
    })
    .expect("create password_env adapter");

    let (_, body) = ok_adapter
        .get_object("ping.txt", None)
        .await
        .expect("get via password_env");
    assert_eq!(body.as_ref(), b"pong");

    let missing_adapter = SftpAdapter::new(SftpMountConfig {
        host: "127.0.0.1".to_owned(),
        port: server.port(),
        username: TEST_USER.to_owned(),
        auth: SftpAuthConfig::PasswordEnv {
            env_var: missing_env.to_owned(),
        },
        remote_root: "/".to_owned(),
        read_only: true,
        host_key_policy: SftpHostKeyPolicy::AcceptAny,
    })
    .expect("create missing password_env adapter");

    let err = missing_adapter
        .health_check()
        .await
        .expect_err("unset password env var must fail");
    assert!(
        matches!(err, AdapterError::Connection(ref msg) if msg.contains(missing_env)),
        "expected Connection error mentioning {missing_env}, got {err:?}"
    );

    {
        let _guard = ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        // SAFETY: Serialized by ENV_LOCK with a test-unique variable name.
        unsafe {
            std::env::remove_var(env_name);
        }
    }
}

#[tokio::test]
async fn sftp_private_key_and_private_key_env_auth() {
    let dir = tempdir().expect("create tempdir");
    fs::write(dir.path().join("secret.txt"), b"key-auth-ok").expect("write seed");

    let (_client_key, public_openssh, private_pem) = generate_ephemeral_ed25519();
    let key_file_path = dir.path().join("id_ed25519");
    fs::write(&key_file_path, &private_pem).expect("write private key file");

    let (_other_key, _other_pub, other_pem) = generate_ephemeral_ed25519();
    let other_key_path = dir.path().join("id_ed25519_unauthorized");
    fs::write(&other_key_path, &other_pem).expect("write unauthorized private key file");

    let server = MockSftpServer::start(MockSftpConfig {
        root: dir.path().to_path_buf(),
        username: TEST_USER.to_owned(),
        password: None,
        authorized_public_keys: vec![public_openssh],
    })
    .await
    .expect("start publickey mock sftp server");

    // 1. PrivateKey from file path.
    let file_key_adapter = SftpAdapter::new(SftpMountConfig {
        host: "127.0.0.1".to_owned(),
        port: server.port(),
        username: TEST_USER.to_owned(),
        auth: SftpAuthConfig::PrivateKey {
            private_key_path: key_file_path,
            passphrase_env: None,
            passphrase: None,
        },
        remote_root: "/".to_owned(),
        read_only: true,
        host_key_policy: SftpHostKeyPolicy::Strict {
            sha256_fingerprint: server.host_key_fingerprint().to_owned(),
        },
    })
    .expect("create private_key adapter");

    let (_, body) = file_key_adapter
        .get_object("secret.txt", None)
        .await
        .expect("get via private key file");
    assert_eq!(body.as_ref(), b"key-auth-ok");

    // 2. PrivateKeyEnv from environment variable.
    let key_env = "SOKO_TEST_SFTP_PRIVATE_KEY_PEM";
    let missing_key_env = "SOKO_TEST_SFTP_PRIVATE_KEY_UNSET";
    {
        let _guard = ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        // SAFETY: Serialized by ENV_LOCK with test-unique variable names.
        unsafe {
            std::env::set_var(key_env, &private_pem);
            std::env::remove_var(missing_key_env);
        }
    }

    let env_key_adapter = SftpAdapter::new(SftpMountConfig {
        host: "127.0.0.1".to_owned(),
        port: server.port(),
        username: TEST_USER.to_owned(),
        auth: SftpAuthConfig::PrivateKeyEnv {
            env_var: key_env.to_owned(),
            passphrase_env: None,
        },
        remote_root: "/".to_owned(),
        read_only: true,
        host_key_policy: SftpHostKeyPolicy::Strict {
            sha256_fingerprint: server.host_key_fingerprint().to_owned(),
        },
    })
    .expect("create private_key_env adapter");

    let (_, env_body) = env_key_adapter
        .get_object("secret.txt", None)
        .await
        .expect("get via private key env");
    assert_eq!(env_body.as_ref(), b"key-auth-ok");

    // 3. Unset PrivateKeyEnv returns AdapterError::Connection.
    let unset_key_adapter = SftpAdapter::new(SftpMountConfig {
        host: "127.0.0.1".to_owned(),
        port: server.port(),
        username: TEST_USER.to_owned(),
        auth: SftpAuthConfig::PrivateKeyEnv {
            env_var: missing_key_env.to_owned(),
            passphrase_env: None,
        },
        remote_root: "/".to_owned(),
        read_only: true,
        host_key_policy: SftpHostKeyPolicy::AcceptAny,
    })
    .expect("create unset private_key_env adapter");
    assert!(matches!(
        unset_key_adapter.health_check().await,
        Err(AdapterError::Connection(_))
    ));

    // 4. Unauthorized key is rejected with AccessDenied.
    let unauth_adapter = SftpAdapter::new(SftpMountConfig {
        host: "127.0.0.1".to_owned(),
        port: server.port(),
        username: TEST_USER.to_owned(),
        auth: SftpAuthConfig::PrivateKey {
            private_key_path: other_key_path,
            passphrase_env: None,
            passphrase: None,
        },
        remote_root: "/".to_owned(),
        read_only: true,
        host_key_policy: SftpHostKeyPolicy::AcceptAny,
    })
    .expect("create unauthorized adapter");
    assert!(matches!(
        unauth_adapter.health_check().await,
        Err(AdapterError::AccessDenied(_))
    ));

    {
        let _guard = ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        // SAFETY: Serialized by ENV_LOCK with a test-unique variable name.
        unsafe {
            std::env::remove_var(key_env);
        }
    }
}

#[test]
fn mount_backend_config_redacted_strips_inline_secrets_and_preserves_env_vars() {
    let base_sftp = |auth: SftpAuthConfig| {
        MountBackendConfig::Sftp(SftpMountConfig {
            host: "sftp.example.internal".to_owned(),
            port: 2222,
            username: "deploy".to_owned(),
            auth,
            remote_root: "/srv/data".to_owned(),
            read_only: true,
            host_key_policy: SftpHostKeyPolicy::AcceptAny,
        })
    };

    // 1. Inline password is stripped into PasswordEnv { env_var: "<redacted>" }.
    let inline_pw = base_sftp(SftpAuthConfig::Password {
        password: "super-secret-password".to_owned(),
    });
    let redacted_pw = inline_pw.redacted();
    let pw_json = serde_json::to_string(&redacted_pw).expect("serialize redacted password");
    assert!(!pw_json.contains("super-secret-password"));
    assert_eq!(
        redacted_pw,
        base_sftp(SftpAuthConfig::PasswordEnv {
            env_var: "<redacted>".to_owned(),
        })
    );

    // 2. PasswordEnv is preserved untouched.
    let env_pw = base_sftp(SftpAuthConfig::PasswordEnv {
        env_var: "SOKO_SFTP_PASS".to_owned(),
    });
    assert_eq!(env_pw.redacted(), env_pw);

    // 3. PrivateKey preserves path and passphrase_env while clearing inline passphrase.
    let priv_key = base_sftp(SftpAuthConfig::PrivateKey {
        private_key_path: PathBuf::from("/etc/soko/id_ed25519"),
        passphrase_env: Some("SOKO_KEY_PASSPHRASE".to_owned()),
        passphrase: Some("inline-passphrase-secret".to_owned()),
    });
    let redacted_key = priv_key.redacted();
    let key_json = serde_json::to_string(&redacted_key).expect("serialize redacted key");
    assert!(!key_json.contains("inline-passphrase-secret"));
    assert_eq!(
        redacted_key,
        base_sftp(SftpAuthConfig::PrivateKey {
            private_key_path: PathBuf::from("/etc/soko/id_ed25519"),
            passphrase_env: Some("SOKO_KEY_PASSPHRASE".to_owned()),
            passphrase: None,
        })
    );

    // 4. PrivateKeyEnv is preserved untouched.
    let env_key = base_sftp(SftpAuthConfig::PrivateKeyEnv {
        env_var: "SOKO_SFTP_KEY_PEM".to_owned(),
        passphrase_env: Some("SOKO_KEY_PASSPHRASE".to_owned()),
    });
    assert_eq!(env_key.redacted(), env_key);

    // 5. LocalDir is preserved untouched.
    let local = MountBackendConfig::LocalDir(LocalDirMountConfig {
        root_path: PathBuf::from("/var/data"),
        read_only: false,
    });
    assert_eq!(local.redacted(), local);
}
