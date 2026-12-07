//! SQLite-backed [`AuthStore`] with in-memory S3 access key hot-path cache.

use std::{
    collections::HashMap,
    path::Path,
    str::FromStr,
    sync::{Mutex, RwLock},
};

use argon2::{Argon2, PasswordHash, PasswordHasher, PasswordVerifier};
use rusqlite::{Connection, ErrorCode, OptionalExtension, params};
use sha2::{Digest, Sha256};
use soko_s3_core::types::{BucketName, BucketScope, Capabilities, KeyEntry};
use subtle::ConstantTimeEq;

use crate::{
    AccessKeySummary, AuthError, CreatedAccessKey, MountRecord, SessionRecord, UserRecord,
    UserRole, capabilities_from_mask, capabilities_to_mask,
};

const SCHEMA_SQL: &str = r#"
CREATE TABLE IF NOT EXISTS users (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    username TEXT NOT NULL UNIQUE,
    password_hash TEXT NOT NULL,
    role TEXT NOT NULL CHECK (role IN ('admin', 'user')),
    enabled INTEGER NOT NULL DEFAULT 1,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS sessions (
    token_hash TEXT PRIMARY KEY,
    user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    expires_at INTEGER NOT NULL,
    created_at INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_sessions_expires_at ON sessions(expires_at);

CREATE TABLE IF NOT EXISTS access_keys (
    access_key_id TEXT PRIMARY KEY,
    secret_access_key TEXT NOT NULL,
    caps INTEGER NOT NULL,
    buckets_json TEXT NOT NULL,
    user_id INTEGER REFERENCES users(id) ON DELETE SET NULL,
    description TEXT NOT NULL DEFAULT '',
    enabled INTEGER NOT NULL DEFAULT 1,
    created_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS mounts (
    bucket TEXT PRIMARY KEY,
    adapter_kind TEXT NOT NULL CHECK (adapter_kind IN ('local_dir', 'sftp')),
    config_json TEXT NOT NULL,
    public_read INTEGER NOT NULL DEFAULT 0,
    enabled INTEGER NOT NULL DEFAULT 1,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);
"#;

const ACCESS_KEY_ALPHABET: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
const SECRET_KEY_ALPHABET: &[u8] =
    b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

/// SQLite-persisted authentication, session, S3 access key, and mount store.
pub struct AuthStore {
    conn: Mutex<Connection>,
    key_cache: RwLock<HashMap<String, KeyEntry>>,
}

impl AuthStore {
    /// Opens (or creates) the SQLite database at `path`, applies schema & pragmas,
    /// sets restrictive `0600` permissions on Unix, and preloads enabled S3 keys into memory.
    pub fn open(path: &Path) -> Result<Self, AuthError> {
        if let Some(parent) = path.parent()
            && !parent.as_os_str().is_empty()
        {
            std::fs::create_dir_all(parent)?;
        }

        let conn = Connection::open(path)?;

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))?;
        }

        conn.execute_batch(
            "PRAGMA journal_mode = WAL;\n\
             PRAGMA foreign_keys = ON;\n\
             PRAGMA busy_timeout = 5000;",
        )?;
        conn.execute_batch(SCHEMA_SQL)?;
        conn.execute_batch(crate::object_meta::OBJECT_META_SCHEMA_SQL)?;

        let cached_keys = load_enabled_keys(&conn)?;

        Ok(Self {
            conn: Mutex::new(conn),
            key_cache: RwLock::new(cached_keys),
        })
    }

    // -------------------------------------------------------------------------
    // Users
    // -------------------------------------------------------------------------

    /// Returns `true` if at least one user account exists in the store.
    pub fn has_any_users(&self) -> Result<bool, AuthError> {
        let conn = self.lock_conn()?;
        let exists: i64 =
            conn.query_row("SELECT EXISTS(SELECT 1 FROM users LIMIT 1)", [], |row| {
                row.get(0)
            })?;
        Ok(exists != 0)
    }

    /// Creates a new GUI user with an Argon2id password hash.
    pub fn create_user(
        &self,
        username: &str,
        password: &str,
        role: UserRole,
    ) -> Result<UserRecord, AuthError> {
        let username = validate_username(username)?;
        validate_password(password)?;
        let password_hash = hash_password(password)?;
        let now = now_unix_secs();

        let conn = self.lock_conn()?;
        insert_user_row(&conn, username, &password_hash, role, now)
    }

    /// Atomically creates an initial admin user only when the `users` table is empty.
    /// Returns `Ok(Some(user))` if created, or `Ok(None)` if any user already exists.
    pub fn bootstrap_admin_if_empty(
        &self,
        username: &str,
        password: &str,
    ) -> Result<Option<UserRecord>, AuthError> {
        let username = validate_username(username)?;
        validate_password(password)?;
        let password_hash = hash_password(password)?;
        let now = now_unix_secs();

        let mut conn = self.lock_conn()?;
        let tx = conn.transaction()?;
        let count: i64 = tx.query_row("SELECT COUNT(*) FROM users", [], |row| row.get(0))?;
        if count > 0 {
            return Ok(None);
        }
        let user = insert_user_row(&tx, username, &password_hash, UserRole::Admin, now)?;
        tx.commit()?;
        Ok(Some(user))
    }

    /// Verifies `username` and `password` against Argon2id and checks `enabled == 1`.
    pub fn verify_user(
        &self,
        username: &str,
        password: &str,
    ) -> Result<Option<UserRecord>, AuthError> {
        let conn = self.lock_conn()?;
        let row = conn
            .query_row(
                "SELECT id, username, password_hash, role, enabled, created_at, updated_at
                 FROM users WHERE username = ?1",
                params![username],
                |row| {
                    Ok((
                        row.get::<_, i64>(0)?,
                        row.get::<_, String>(1)?,
                        row.get::<_, String>(2)?,
                        row.get::<_, String>(3)?,
                        row.get::<_, i64>(4)?,
                        row.get::<_, i64>(5)?,
                        row.get::<_, i64>(6)?,
                    ))
                },
            )
            .optional()?;
        drop(conn);

        let Some((id, uname, stored_hash, role_str, enabled_int, created_at, updated_at)) = row
        else {
            return Ok(None);
        };

        if enabled_int == 0 {
            return Ok(None);
        }

        if !verify_password(password, &stored_hash)? {
            return Ok(None);
        }

        Ok(Some(UserRecord {
            id,
            username: uname,
            role: UserRole::from_str(&role_str)?,
            enabled: true,
            created_at,
            updated_at,
        }))
    }

    /// Lists all GUI users ordered by `id`.
    pub fn list_users(&self) -> Result<Vec<UserRecord>, AuthError> {
        let conn = self.lock_conn()?;
        let mut stmt = conn.prepare(
            "SELECT id, username, role, enabled, created_at, updated_at
             FROM users ORDER BY id ASC",
        )?;
        let rows = stmt.query_map([], |row| {
            Ok((
                row.get::<_, i64>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, i64>(3)?,
                row.get::<_, i64>(4)?,
                row.get::<_, i64>(5)?,
            ))
        })?;

        let mut users = Vec::new();
        for row in rows {
            let (id, username, role_str, enabled_int, created_at, updated_at) = row?;
            users.push(UserRecord {
                id,
                username,
                role: UserRole::from_str(&role_str)?,
                enabled: enabled_int != 0,
                created_at,
                updated_at,
            });
        }
        Ok(users)
    }

    /// Updates a user's password with a fresh Argon2id hash.
    pub fn update_password(&self, username: &str, new_password: &str) -> Result<(), AuthError> {
        validate_password(new_password)?;
        let password_hash = hash_password(new_password)?;
        let now = now_unix_secs();

        let conn = self.lock_conn()?;
        let updated = conn.execute(
            "UPDATE users SET password_hash = ?1, updated_at = ?2 WHERE username = ?3",
            params![password_hash, now, username],
        )?;
        if updated == 0 {
            return Err(AuthError::NotFound(format!("user '{username}' not found")));
        }
        Ok(())
    }

    /// Enables or disables a user account.
    pub fn set_user_enabled(&self, username: &str, enabled: bool) -> Result<(), AuthError> {
        let now = now_unix_secs();
        let conn = self.lock_conn()?;
        let updated = conn.execute(
            "UPDATE users SET enabled = ?1, updated_at = ?2 WHERE username = ?3",
            params![i64::from(enabled), now, username],
        )?;
        if updated == 0 {
            return Err(AuthError::NotFound(format!("user '{username}' not found")));
        }
        Ok(())
    }

    /// Deletes a user by username. Returns `true` if a row was deleted.
    pub fn delete_user(&self, username: &str) -> Result<bool, AuthError> {
        let conn = self.lock_conn()?;
        let deleted = conn.execute("DELETE FROM users WHERE username = ?1", params![username])?;
        Ok(deleted > 0)
    }

    // -------------------------------------------------------------------------
    // Sessions
    // -------------------------------------------------------------------------

    /// Creates a new session for `user_id` valid for `ttl_secs` seconds.
    /// Returns `(raw_token, SessionRecord)` where `raw_token` is 64 hex chars (32 random bytes)
    /// and SQLite stores only its SHA-256 hex digest.
    pub fn create_session(
        &self,
        user_id: i64,
        ttl_secs: i64,
    ) -> Result<(String, SessionRecord), AuthError> {
        if ttl_secs <= 0 {
            return Err(AuthError::InvalidInput(
                "session ttl_secs must be positive".into(),
            ));
        }

        let mut raw_bytes = [0u8; 32];
        getrandom::fill(&mut raw_bytes).map_err(|err| AuthError::Random(err.to_string()))?;
        let raw_token = hex::encode(raw_bytes);
        let token_hash = sha256_hex(raw_token.as_bytes());

        let now = now_unix_secs();
        let expires_at = now.saturating_add(ttl_secs);

        let conn = self.lock_conn()?;
        conn.execute(
            "INSERT INTO sessions (token_hash, user_id, expires_at, created_at)
             VALUES (?1, ?2, ?3, ?4)",
            params![token_hash, user_id, expires_at, now],
        )
        .map_err(map_sqlite_err)?;

        let record = SessionRecord {
            token_hash,
            user_id,
            expires_at,
            created_at: now,
        };
        Ok((raw_token, record))
    }

    /// Verifies `raw_token`, ensuring the session exists, is not expired, and belongs to an enabled user.
    pub fn verify_session(
        &self,
        raw_token: &str,
    ) -> Result<Option<(SessionRecord, UserRecord)>, AuthError> {
        if raw_token.is_empty() {
            return Ok(None);
        }
        let token_hash = sha256_hex(raw_token.as_bytes());
        let now = now_unix_secs();

        let conn = self.lock_conn()?;
        let row = conn
            .query_row(
                "SELECT s.token_hash, s.user_id, s.expires_at, s.created_at,
                        u.id, u.username, u.role, u.enabled, u.created_at, u.updated_at
                 FROM sessions s
                 INNER JOIN users u ON u.id = s.user_id
                 WHERE s.token_hash = ?1",
                params![token_hash],
                |row| {
                    Ok((
                        row.get::<_, String>(0)?,
                        row.get::<_, i64>(1)?,
                        row.get::<_, i64>(2)?,
                        row.get::<_, i64>(3)?,
                        row.get::<_, i64>(4)?,
                        row.get::<_, String>(5)?,
                        row.get::<_, String>(6)?,
                        row.get::<_, i64>(7)?,
                        row.get::<_, i64>(8)?,
                        row.get::<_, i64>(9)?,
                    ))
                },
            )
            .optional()?;

        let Some((
            stored_hash,
            session_user_id,
            expires_at,
            session_created_at,
            user_id,
            username,
            role_str,
            enabled_int,
            user_created_at,
            user_updated_at,
        )) = row
        else {
            return Ok(None);
        };

        if !bool::from(stored_hash.as_bytes().ct_eq(token_hash.as_bytes())) {
            return Ok(None);
        }
        if expires_at <= now || enabled_int == 0 {
            return Ok(None);
        }

        let session = SessionRecord {
            token_hash: stored_hash,
            user_id: session_user_id,
            expires_at,
            created_at: session_created_at,
        };
        let user = UserRecord {
            id: user_id,
            username,
            role: UserRole::from_str(&role_str)?,
            enabled: true,
            created_at: user_created_at,
            updated_at: user_updated_at,
        };
        Ok(Some((session, user)))
    }

    /// Deletes a session by its raw token. Returns `true` if a session was removed.
    pub fn delete_session(&self, raw_token: &str) -> Result<bool, AuthError> {
        let token_hash = sha256_hex(raw_token.as_bytes());
        let conn = self.lock_conn()?;
        let deleted = conn.execute(
            "DELETE FROM sessions WHERE token_hash = ?1",
            params![token_hash],
        )?;
        Ok(deleted > 0)
    }

    /// Deletes all expired sessions and returns the number of rows removed.
    pub fn prune_expired_sessions(&self) -> Result<usize, AuthError> {
        let now = now_unix_secs();
        let conn = self.lock_conn()?;
        let deleted = conn.execute("DELETE FROM sessions WHERE expires_at <= ?1", params![now])?;
        Ok(deleted)
    }

    // -------------------------------------------------------------------------
    // S3 Access Keys
    // -------------------------------------------------------------------------

    /// Creates a new S3 access key, persists it to SQLite, and inserts it into the in-memory hot-path cache.
    pub fn create_access_key(
        &self,
        caps: Capabilities,
        buckets: BucketScope,
        user_id: Option<i64>,
        description: &str,
    ) -> Result<CreatedAccessKey, AuthError> {
        let buckets_json = encode_bucket_scope(&buckets)?;
        let caps_mask = capabilities_to_mask(caps);
        let access_key_id = generate_access_key_id()?;
        let secret_access_key = generate_secret_access_key()?;
        let now = now_unix_secs();

        let conn = self.lock_conn()?;
        conn.execute(
            "INSERT INTO access_keys
                (access_key_id, secret_access_key, caps, buckets_json, user_id, description, enabled, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, 1, ?7)",
            params![
                access_key_id,
                secret_access_key,
                caps_mask,
                buckets_json,
                user_id,
                description,
                now
            ],
        )
        .map_err(map_sqlite_err)?;

        let entry = KeyEntry {
            access_key_id: access_key_id.clone(),
            secret_access_key: secret_access_key.clone(),
            caps,
            scope: buckets.clone(),
        };
        self.write_key_cache()?.insert(access_key_id.clone(), entry);

        Ok(CreatedAccessKey {
            access_key_id,
            secret_access_key,
            caps,
            scope: buckets,
            user_id,
            description: description.to_owned(),
            enabled: true,
            created_at: now,
        })
    }

    /// Lists all persisted S3 access keys without exposing `secret_access_key`.
    pub fn list_access_keys(&self) -> Result<Vec<AccessKeySummary>, AuthError> {
        let conn = self.lock_conn()?;
        let mut stmt = conn.prepare(
            "SELECT access_key_id, caps, buckets_json, user_id, description, enabled, created_at
             FROM access_keys ORDER BY created_at ASC, access_key_id ASC",
        )?;
        let rows = stmt.query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, i64>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, Option<i64>>(3)?,
                row.get::<_, String>(4)?,
                row.get::<_, i64>(5)?,
                row.get::<_, i64>(6)?,
            ))
        })?;

        let mut out = Vec::new();
        for row in rows {
            let (
                access_key_id,
                caps_mask,
                buckets_json,
                user_id,
                description,
                enabled_int,
                created_at,
            ) = row?;
            out.push(AccessKeySummary {
                access_key_id,
                caps: capabilities_from_mask(caps_mask),
                scope: decode_bucket_scope(&buckets_json)?,
                user_id,
                description,
                enabled: enabled_int != 0,
                created_at,
            });
        }
        Ok(out)
    }

    /// Enables or disables an S3 access key and synchronizes the in-memory hot-path cache.
    pub fn set_access_key_enabled(
        &self,
        access_key_id: &str,
        enabled: bool,
    ) -> Result<(), AuthError> {
        let conn = self.lock_conn()?;
        let updated = conn.execute(
            "UPDATE access_keys SET enabled = ?1 WHERE access_key_id = ?2",
            params![i64::from(enabled), access_key_id],
        )?;
        if updated == 0 {
            return Err(AuthError::NotFound(format!(
                "access key '{access_key_id}' not found"
            )));
        }

        if enabled {
            let entry = conn
                .query_row(
                    "SELECT access_key_id, secret_access_key, caps, buckets_json
                     FROM access_keys WHERE access_key_id = ?1",
                    params![access_key_id],
                    |row| {
                        Ok((
                            row.get::<_, String>(0)?,
                            row.get::<_, String>(1)?,
                            row.get::<_, i64>(2)?,
                            row.get::<_, String>(3)?,
                        ))
                    },
                )
                .optional()?;
            if let Some((id, secret, caps_mask, buckets_json)) = entry {
                let key_entry = KeyEntry {
                    access_key_id: id.clone(),
                    secret_access_key: secret,
                    caps: capabilities_from_mask(caps_mask),
                    scope: decode_bucket_scope(&buckets_json)?,
                };
                self.write_key_cache()?.insert(id, key_entry);
            }
        } else {
            self.write_key_cache()?.remove(access_key_id);
        }

        Ok(())
    }

    /// Deletes an S3 access key from SQLite and removes it from the in-memory hot-path cache.
    pub fn delete_access_key(&self, access_key_id: &str) -> Result<bool, AuthError> {
        let conn = self.lock_conn()?;
        let deleted = conn.execute(
            "DELETE FROM access_keys WHERE access_key_id = ?1",
            params![access_key_id],
        )?;
        self.write_key_cache()?.remove(access_key_id);
        Ok(deleted > 0)
    }

    /// O(1) in-memory lookup of an enabled S3 access key without hitting SQLite.
    #[must_use]
    pub fn lookup_s3_key(&self, access_key_id: &str) -> Option<KeyEntry> {
        let guard = match self.key_cache.read() {
            Ok(guard) => guard,
            Err(poisoned) => poisoned.into_inner(),
        };
        guard.get(access_key_id).cloned()
    }

    /// Runs `f` with a shared read-locked view of the in-memory enabled S3 key map.
    pub fn with_key_cache<R>(&self, f: impl FnOnce(&HashMap<String, KeyEntry>) -> R) -> R {
        let guard = match self.key_cache.read() {
            Ok(guard) => guard,
            Err(poisoned) => poisoned.into_inner(),
        };
        f(&guard)
    }

    // -------------------------------------------------------------------------
    // Mounts
    // -------------------------------------------------------------------------

    /// Inserts or updates a storage adapter mount record.
    pub fn upsert_mount(&self, record: &MountRecord) -> Result<MountRecord, AuthError> {
        BucketName::new(record.bucket.clone())
            .map_err(|err| AuthError::InvalidInput(err.to_string()))?;
        if !matches!(record.adapter_kind.as_str(), "local_dir" | "sftp") {
            return Err(AuthError::InvalidInput(format!(
                "invalid adapter_kind: {}",
                record.adapter_kind
            )));
        }
        let _: serde_json::Value = serde_json::from_str(&record.config_json)?;

        let now = now_unix_secs();
        let created_at = if record.created_at > 0 {
            record.created_at
        } else {
            now
        };
        let updated_at = now;

        let conn = self.lock_conn()?;
        conn.execute(
            "INSERT INTO mounts (bucket, adapter_kind, config_json, public_read, enabled, created_at, updated_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
             ON CONFLICT(bucket) DO UPDATE SET
                adapter_kind = excluded.adapter_kind,
                config_json = excluded.config_json,
                public_read = excluded.public_read,
                enabled = excluded.enabled,
                updated_at = excluded.updated_at",
            params![
                record.bucket,
                record.adapter_kind,
                record.config_json,
                i64::from(record.public_read),
                i64::from(record.enabled),
                created_at,
                updated_at,
            ],
        )?;

        let persisted = conn.query_row(
            "SELECT bucket, adapter_kind, config_json, public_read, enabled, created_at, updated_at
             FROM mounts WHERE bucket = ?1",
            params![record.bucket],
            row_to_mount_record,
        )?;
        Ok(persisted)
    }

    /// Lists all persisted storage adapter mounts ordered by bucket name.
    pub fn list_mounts(&self) -> Result<Vec<MountRecord>, AuthError> {
        let conn = self.lock_conn()?;
        let mut stmt = conn.prepare(
            "SELECT bucket, adapter_kind, config_json, public_read, enabled, created_at, updated_at
             FROM mounts ORDER BY bucket ASC",
        )?;
        let rows = stmt.query_map([], row_to_mount_record)?;
        let mut mounts = Vec::new();
        for row in rows {
            mounts.push(row?);
        }
        Ok(mounts)
    }

    /// Retrieves a single storage adapter mount by bucket name.
    pub fn get_mount(&self, bucket: &str) -> Result<Option<MountRecord>, AuthError> {
        let conn = self.lock_conn()?;
        let mount = conn
            .query_row(
                "SELECT bucket, adapter_kind, config_json, public_read, enabled, created_at, updated_at
                 FROM mounts WHERE bucket = ?1",
                params![bucket],
                row_to_mount_record,
            )
            .optional()?;
        Ok(mount)
    }

    /// Deletes a storage adapter mount by bucket name. Returns `true` if a row was deleted.
    pub fn delete_mount(&self, bucket: &str) -> Result<bool, AuthError> {
        let conn = self.lock_conn()?;
        let deleted = conn.execute("DELETE FROM mounts WHERE bucket = ?1", params![bucket])?;
        Ok(deleted > 0)
    }

    // -------------------------------------------------------------------------
    // Internal lock helpers
    // -------------------------------------------------------------------------

    pub(crate) fn lock_conn(&self) -> Result<std::sync::MutexGuard<'_, Connection>, AuthError> {
        self.conn
            .lock()
            .map_err(|_| AuthError::Internal("sqlite connection mutex poisoned".into()))
    }

    fn write_key_cache(
        &self,
    ) -> Result<std::sync::RwLockWriteGuard<'_, HashMap<String, KeyEntry>>, AuthError> {
        self.key_cache
            .write()
            .map_err(|_| AuthError::Internal("access key cache lock poisoned".into()))
    }
}

fn insert_user_row(
    conn: &Connection,
    username: &str,
    password_hash: &str,
    role: UserRole,
    now: i64,
) -> Result<UserRecord, AuthError> {
    conn.execute(
        "INSERT INTO users (username, password_hash, role, enabled, created_at, updated_at)
         VALUES (?1, ?2, ?3, 1, ?4, ?5)",
        params![username, password_hash, role.as_str(), now, now],
    )
    .map_err(map_sqlite_err)?;

    let id = conn.last_insert_rowid();
    Ok(UserRecord {
        id,
        username: username.to_owned(),
        role,
        enabled: true,
        created_at: now,
        updated_at: now,
    })
}

fn load_enabled_keys(conn: &Connection) -> Result<HashMap<String, KeyEntry>, AuthError> {
    let mut stmt = conn.prepare(
        "SELECT access_key_id, secret_access_key, caps, buckets_json
         FROM access_keys WHERE enabled = 1",
    )?;
    let rows = stmt.query_map([], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, i64>(2)?,
            row.get::<_, String>(3)?,
        ))
    })?;

    let mut map = HashMap::new();
    for row in rows {
        let (access_key_id, secret_access_key, caps_mask, buckets_json) = row?;
        let scope = decode_bucket_scope(&buckets_json)?;
        map.insert(
            access_key_id.clone(),
            KeyEntry {
                access_key_id,
                secret_access_key,
                caps: capabilities_from_mask(caps_mask),
                scope,
            },
        );
    }
    Ok(map)
}

fn row_to_mount_record(row: &rusqlite::Row<'_>) -> rusqlite::Result<MountRecord> {
    Ok(MountRecord {
        bucket: row.get(0)?,
        adapter_kind: row.get(1)?,
        config_json: row.get(2)?,
        public_read: row.get::<_, i64>(3)? != 0,
        enabled: row.get::<_, i64>(4)? != 0,
        created_at: row.get(5)?,
        updated_at: row.get(6)?,
    })
}

fn validate_username(username: &str) -> Result<&str, AuthError> {
    let trimmed = username.trim();
    if trimmed.is_empty()
        || trimmed != username
        || trimmed.len() > 128
        || trimmed.chars().any(char::is_control)
    {
        return Err(AuthError::InvalidInput("invalid username".into()));
    }
    Ok(trimmed)
}

fn validate_password(password: &str) -> Result<(), AuthError> {
    if password.is_empty() {
        return Err(AuthError::InvalidInput("password must not be empty".into()));
    }
    Ok(())
}

fn hash_password(password: &str) -> Result<String, AuthError> {
    Argon2::default()
        .hash_password(password.as_bytes())
        .map(|hash| hash.to_string())
        .map_err(|err| AuthError::PasswordHash(err.to_string()))
}

fn verify_password(password: &str, stored_hash: &str) -> Result<bool, AuthError> {
    let parsed =
        PasswordHash::new(stored_hash).map_err(|err| AuthError::PasswordHash(err.to_string()))?;
    Ok(Argon2::default()
        .verify_password(password.as_bytes(), &parsed)
        .is_ok())
}

fn sha256_hex(input: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(input);
    hex::encode(hasher.finalize())
}

fn generate_access_key_id() -> Result<String, AuthError> {
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes).map_err(|err| AuthError::Random(err.to_string()))?;
    let mut key = String::with_capacity(20);
    key.push_str("SOKO");
    for b in bytes {
        let idx = usize::from(b) % ACCESS_KEY_ALPHABET.len();
        key.push(char::from(ACCESS_KEY_ALPHABET[idx]));
    }
    Ok(key)
}

fn generate_secret_access_key() -> Result<String, AuthError> {
    let mut bytes = [0u8; 40];
    getrandom::fill(&mut bytes).map_err(|err| AuthError::Random(err.to_string()))?;
    let mut secret = String::with_capacity(40);
    for b in bytes {
        let idx = usize::from(b) % SECRET_KEY_ALPHABET.len();
        secret.push(char::from(SECRET_KEY_ALPHABET[idx]));
    }
    Ok(secret)
}

fn encode_bucket_scope(scope: &BucketScope) -> Result<String, AuthError> {
    match scope {
        BucketScope::All => Ok("*".to_owned()),
        BucketScope::AllowList(buckets) => {
            for bucket in buckets {
                BucketName::new(bucket.clone())
                    .map_err(|err| AuthError::InvalidInput(err.to_string()))?;
            }
            Ok(serde_json::to_string(buckets)?)
        }
    }
}

fn decode_bucket_scope(raw: &str) -> Result<BucketScope, AuthError> {
    if raw == "*" || raw == "\"*\"" {
        return Ok(BucketScope::All);
    }
    let buckets: Vec<String> = serde_json::from_str(raw)?;
    Ok(BucketScope::AllowList(buckets))
}

pub(crate) fn now_unix_secs() -> i64 {
    time::OffsetDateTime::now_utc().unix_timestamp()
}

fn map_sqlite_err(err: rusqlite::Error) -> AuthError {
    if let rusqlite::Error::SqliteFailure(sqlite_err, _) = &err
        && sqlite_err.code == ErrorCode::ConstraintViolation
    {
        return AuthError::Conflict(err.to_string());
    }
    AuthError::Database(err)
}
