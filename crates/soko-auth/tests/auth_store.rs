use rusqlite::Connection;
use soko_auth::{
    AuthError, AuthStore, MountRecord, UserRole, capabilities_from_mask, capabilities_to_mask,
};
use soko_s3_core::types::{BucketScope, Capabilities};
use tempfile::TempDir;

fn open_temp_store() -> (TempDir, std::path::PathBuf, AuthStore) {
    let dir = TempDir::new().expect("tempdir");
    let db_path = dir.path().join("nested").join("auth.db");
    let store = AuthStore::open(&db_path).expect("open auth store");
    (dir, db_path, store)
}

#[test]
fn open_creates_parent_dirs_and_sets_restrictive_permissions() {
    let (_dir, db_path, store) = open_temp_store();
    assert!(db_path.exists());
    assert!(!store.has_any_users().expect("has_any_users"));

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&db_path)
            .expect("metadata")
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(mode, 0o600);
    }
}

#[test]
fn user_bootstrap_crud_argon2_and_disabled_rejection() {
    let (_dir, db_path, store) = open_temp_store();
    assert!(!store.has_any_users().expect("empty"));

    let admin = store
        .bootstrap_admin_if_empty("admin", "correct-horse-battery")
        .expect("bootstrap")
        .expect("should create admin");
    assert_eq!(admin.username, "admin");
    assert_eq!(admin.role, UserRole::Admin);
    assert!(admin.enabled);
    assert!(store.has_any_users().expect("has users"));

    // Second bootstrap is a no-op
    let second = store
        .bootstrap_admin_if_empty("admin2", "another-pass")
        .expect("second bootstrap");
    assert!(second.is_none());

    // Duplicate username fails with Conflict
    let dup = store.create_user("admin", "pw", UserRole::User);
    assert!(matches!(dup, Err(AuthError::Conflict(_))));

    // Create regular user
    let alice = store
        .create_user("alice", "alice-secret-123", UserRole::User)
        .expect("create alice");
    assert_eq!(alice.role, UserRole::User);

    // Verify password success and failure
    let verified = store
        .verify_user("alice", "alice-secret-123")
        .expect("verify")
        .expect("alice should verify");
    assert_eq!(verified.id, alice.id);
    assert!(
        store
            .verify_user("alice", "wrong-password")
            .expect("verify wrong")
            .is_none()
    );
    assert!(
        store
            .verify_user("nonexistent", "pw")
            .expect("verify nonexistent")
            .is_none()
    );

    // Update password
    store
        .update_password("alice", "new-secret-456")
        .expect("update password");
    assert!(
        store
            .verify_user("alice", "alice-secret-123")
            .expect("old pw")
            .is_none()
    );
    assert!(
        store
            .verify_user("alice", "new-secret-456")
            .expect("new pw")
            .is_some()
    );

    // Disabled user is rejected
    store
        .set_user_enabled("alice", false)
        .expect("disable alice");
    assert!(
        store
            .verify_user("alice", "new-secret-456")
            .expect("verify disabled")
            .is_none()
    );

    // List users
    let users = store.list_users().expect("list users");
    assert_eq!(users.len(), 2);
    assert_eq!(users[0].username, "admin");
    assert_eq!(users[1].username, "alice");
    assert!(!users[1].enabled);

    // Reopen and verify persistence
    drop(store);
    let reopened = AuthStore::open(&db_path).expect("reopen");
    assert!(
        reopened
            .verify_user("admin", "correct-horse-battery")
            .expect("verify admin after reopen")
            .is_some()
    );
    assert!(reopened.delete_user("alice").expect("delete alice"));
    assert!(!reopened.delete_user("alice").expect("delete alice again"));
    assert_eq!(reopened.list_users().expect("list").len(), 1);
}

#[test]
fn sessions_store_sha256_hash_and_enforce_expiry_revocation_and_user_enabled() {
    let (_dir, db_path, store) = open_temp_store();
    let user = store
        .create_user("bob", "bob-pass", UserRole::User)
        .expect("create bob");

    let (raw_token, session) = store.create_session(user.id, 3600).expect("create session");
    assert_eq!(raw_token.len(), 64);
    assert_ne!(raw_token, session.token_hash);
    assert_eq!(session.token_hash.len(), 64);

    // Verify raw token is NOT stored in SQLite
    {
        let raw_conn = Connection::open(&db_path).expect("raw sqlite");
        let stored_hash: String = raw_conn
            .query_row(
                "SELECT token_hash FROM sessions WHERE user_id = ?1",
                [user.id],
                |row| row.get(0),
            )
            .expect("query session");
        assert_eq!(stored_hash, session.token_hash);
        assert_ne!(stored_hash, raw_token);
    }

    // Valid session verifies
    let (verified_sess, verified_user) = store
        .verify_session(&raw_token)
        .expect("verify")
        .expect("session should be valid");
    assert_eq!(verified_sess.token_hash, session.token_hash);
    assert_eq!(verified_user.username, "bob");

    // Wrong token fails
    assert!(
        store
            .verify_session("0000000000000000000000000000000000000000000000000000000000000000")
            .expect("verify wrong")
            .is_none()
    );

    // Disabling user invalidates session verification
    store.set_user_enabled("bob", false).expect("disable bob");
    assert!(
        store
            .verify_session(&raw_token)
            .expect("verify disabled user session")
            .is_none()
    );
    store.set_user_enabled("bob", true).expect("enable bob");
    assert!(
        store
            .verify_session(&raw_token)
            .expect("verify re-enabled user session")
            .is_some()
    );

    // Create a second session and backdate its expiry to test expiration & pruning
    let (expired_token, expired_sess) = store
        .create_session(user.id, 60)
        .expect("create second session");
    {
        let raw_conn = Connection::open(&db_path).expect("raw sqlite");
        raw_conn
            .execute(
                "UPDATE sessions SET expires_at = 1 WHERE token_hash = ?1",
                [&expired_sess.token_hash],
            )
            .expect("backdate expiry");
    }
    assert!(
        store
            .verify_session(&expired_token)
            .expect("verify expired")
            .is_none()
    );

    let pruned = store.prune_expired_sessions().expect("prune");
    assert_eq!(pruned, 1);
    // Active session still works
    assert!(
        store
            .verify_session(&raw_token)
            .expect("active session after prune")
            .is_some()
    );

    // Revoke active session
    assert!(store.delete_session(&raw_token).expect("delete session"));
    assert!(
        store
            .verify_session(&raw_token)
            .expect("verify revoked")
            .is_none()
    );
}

#[test]
fn access_keys_crud_cache_sync_and_reopen_persistence() {
    let (_dir, db_path, store) = open_temp_store();
    let admin = store
        .create_user("admin", "admin-pass", UserRole::Admin)
        .expect("create admin");

    let rw_caps = Capabilities {
        can_read: true,
        can_write: true,
        can_delete: false,
        can_list: true,
        can_admin: false,
    };
    assert_eq!(
        capabilities_from_mask(capabilities_to_mask(rw_caps)),
        rw_caps
    );

    let k1 = store
        .create_access_key(
            rw_caps,
            BucketScope::AllowList(vec!["photos".into(), "docs-2026".into()]),
            Some(admin.id),
            "ci reader/writer",
        )
        .expect("create k1");
    assert!(k1.access_key_id.starts_with("SOKO"));
    assert_eq!(k1.access_key_id.len(), 20);
    assert_eq!(k1.secret_access_key.len(), 40);
    assert!(format!("{k1:?}").contains("[REDACTED]"));
    assert!(!format!("{k1:?}").contains(&k1.secret_access_key));

    let full_caps = Capabilities {
        can_read: true,
        can_write: true,
        can_delete: true,
        can_list: true,
        can_admin: true,
    };
    let k2 = store
        .create_access_key(full_caps, BucketScope::All, None, "root key")
        .expect("create k2");

    // Hot-path in-memory lookup immediately finds both keys
    let cached1 = store.lookup_s3_key(&k1.access_key_id).expect("lookup k1");
    assert_eq!(cached1.secret_access_key, k1.secret_access_key);
    assert_eq!(cached1.caps, rw_caps);
    assert_eq!(
        cached1.scope,
        BucketScope::AllowList(vec!["photos".into(), "docs-2026".into()])
    );

    let cached2 = store.lookup_s3_key(&k2.access_key_id).expect("lookup k2");
    assert_eq!(cached2.scope, BucketScope::All);
    assert_eq!(cached2.caps, full_caps);

    // List summaries
    let summaries = store.list_access_keys().expect("list keys");
    assert_eq!(summaries.len(), 2);
    let summary1 = summaries
        .iter()
        .find(|s| s.access_key_id == k1.access_key_id)
        .expect("k1 in summaries");
    assert_eq!(summary1.description, "ci reader/writer");
    assert_eq!(summary1.user_id, Some(admin.id));

    // Toggle disabled removes from in-memory cache
    store
        .set_access_key_enabled(&k1.access_key_id, false)
        .expect("disable k1");
    assert!(store.lookup_s3_key(&k1.access_key_id).is_none());

    // Reopen: disabled k1 stays out of cache, enabled k2 is loaded into cache
    drop(store);
    let reopened = AuthStore::open(&db_path).expect("reopen");
    assert!(reopened.lookup_s3_key(&k1.access_key_id).is_none());
    let reopened_k2 = reopened
        .lookup_s3_key(&k2.access_key_id)
        .expect("k2 loaded on reopen");
    assert_eq!(reopened_k2.secret_access_key, k2.secret_access_key);

    // Re-enabling k1 restores it in the cache
    reopened
        .set_access_key_enabled(&k1.access_key_id, true)
        .expect("re-enable k1");
    assert!(reopened.lookup_s3_key(&k1.access_key_id).is_some());

    // Deleting k2 removes from SQLite and cache
    assert!(
        reopened
            .delete_access_key(&k2.access_key_id)
            .expect("delete k2")
    );
    assert!(reopened.lookup_s3_key(&k2.access_key_id).is_none());
    assert_eq!(reopened.list_access_keys().expect("list").len(), 1);
}

#[test]
fn mounts_crud_validation_and_persistence() {
    let (_dir, db_path, store) = open_temp_store();

    // Invalid bucket name rejected
    let bad_bucket = MountRecord {
        bucket: "_soko".into(),
        adapter_kind: "local_dir".into(),
        config_json: r#"{"root_path":"/tmp"}"#.into(),
        public_read: false,
        enabled: true,
        created_at: 0,
        updated_at: 0,
    };
    assert!(matches!(
        store.upsert_mount(&bad_bucket),
        Err(AuthError::InvalidInput(_))
    ));

    // Invalid adapter kind rejected
    let bad_kind = MountRecord {
        bucket: "media-files".into(),
        adapter_kind: "gcs".into(),
        config_json: r#"{}"#.into(),
        public_read: false,
        enabled: true,
        created_at: 0,
        updated_at: 0,
    };
    assert!(matches!(
        store.upsert_mount(&bad_kind),
        Err(AuthError::InvalidInput(_))
    ));

    // Insert local_dir mount
    let inserted = store
        .upsert_mount(&MountRecord {
            bucket: "media-files".into(),
            adapter_kind: "local_dir".into(),
            config_json: r#"{"root_path":"/srv/media","read_only":true}"#.into(),
            public_read: true,
            enabled: true,
            created_at: 0,
            updated_at: 0,
        })
        .expect("insert mount");
    assert_eq!(inserted.bucket, "media-files");
    assert!(inserted.public_read);
    assert!(inserted.created_at > 0);

    // Upsert updates fields while preserving created_at
    let updated = store
        .upsert_mount(&MountRecord {
            bucket: "media-files".into(),
            adapter_kind: "local_dir".into(),
            config_json: r#"{"root_path":"/srv/media2","read_only":false}"#.into(),
            public_read: false,
            enabled: true,
            created_at: 0,
            updated_at: 0,
        })
        .expect("update mount");
    assert_eq!(updated.created_at, inserted.created_at);
    assert!(!updated.public_read);
    assert!(updated.config_json.contains("/srv/media2"));

    // Insert sftp mount
    store
        .upsert_mount(&MountRecord {
            bucket: "remote-sftp".into(),
            adapter_kind: "sftp".into(),
            config_json: r#"{"host":"example.com","port":22}"#.into(),
            public_read: false,
            enabled: true,
            created_at: 0,
            updated_at: 0,
        })
        .expect("insert sftp mount");

    // Reopen and verify persistence
    drop(store);
    let reopened = AuthStore::open(&db_path).expect("reopen");
    let mounts = reopened.list_mounts().expect("list mounts");
    assert_eq!(mounts.len(), 2);
    assert_eq!(mounts[0].bucket, "media-files");
    assert_eq!(mounts[1].bucket, "remote-sftp");

    let fetched = reopened
        .get_mount("remote-sftp")
        .expect("get mount")
        .expect("mount exists");
    assert_eq!(fetched.adapter_kind, "sftp");

    assert!(reopened.delete_mount("remote-sftp").expect("delete mount"));
    assert!(
        reopened
            .get_mount("remote-sftp")
            .expect("get after delete")
            .is_none()
    );
}
