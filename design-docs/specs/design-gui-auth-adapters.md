# Web GUI, SQLite Authentication, and Storage Adapters (LocalDir & SFTP) Design

This document specifies the built-in Web GUI (`/_soko/`), SQLite-backed authentication and credential/mount store (`soko-auth`), and pluggable storage adapters (`soko-adapters`: `LocalDir` and `SFTP`) exposed over `soko`'s S3-compatible protocol, incorporating backend contract and POSIX path-safety patterns from `tacogips/s3-gateway`.

---

## 1. Goals and Architecture

- **Zero-collision Web GUI on the same port**: Serve an embedded single-page Web GUI at `/_soko/` and its JSON management API at `/_soko/api/*`. Because valid S3 `BucketName` values cannot begin with `_`, `/_soko` never collides with any S3 bucket or object path. Browser `GET /` requests sending `Accept: text/html` without an `Authorization` header redirect (`302`) to `/_soko/`, while S3 clients calling `GET /` continue receiving `ListBuckets` XML.
- **SQLite-persisted authentication & configuration (`soko-auth`)**: Persist GUI user accounts (Argon2id password hashes), HTTP session tokens (SHA-256 hashed), dynamic S3 access keys (SigV4 credentials + capability bitmasks + bucket allowlists), and dynamic storage adapter mounts in a local SQLite database (`<data-dir>/auth.db` by default, configurable via `--auth-db`).
- **S3-accessible Storage Adapters (`soko-adapters`)**: Expose local directories (`LocalDirAdapter`) and remote SFTP servers (`SftpAdapter`) as named S3 buckets through `soko`'s standard S3 protocol (`ListBuckets`, `HeadBucket`, `ListObjectsV2`, `HeadObject`, `GetObject` with RFC 9110 `Range` + conditionals, `PutObject`, `DeleteObject`, `DeleteObjects`, and `CopyObject`), reusing `soko-s3-core`'s SigV4 verification, capability checks, `Range` resolution, and conditional evaluation.
- **Zero regression on native read-optimized path**: Native `soko-storage` buckets continue using the Phase 1-3 fast paths (`DashMap`, `moka` FD cache, packed segments, `sendfile`, L1 tail cache) untouched. `fast_read.rs` hands off `/_soko*` routes and mounted adapter buckets cleanly to Hyper (`PrefixedIo`) before emitting any raw bytes.

---

## 2. Crate Layout

```text
crates/
├── soko-s3-core/      # Unchanged Sans I/O protocol core (zero async/SQLite/SSH deps)
├── soko-storage/      # Unchanged native storage engine
├── soko-auth/         # NEW: SQLite auth, users, sessions, S3 access keys, adapter mounts
├── soko-adapters/     # NEW: BucketAdapter trait, MountRegistry, LocalDirAdapter, SftpAdapter
├── soko-server/       # Wired with AuthStore, MountRegistry, GraphQL endpoint, and `soko-server user` CLI (bin: soko-server)
└── soko-client/       # Async SDK + split CLIs `soko` (R/W) and `soko-reader` (RO) (works against native & adapter buckets)
```

---

## 3. SQLite Auth & Metadata Store (`soko-auth`)

Opened with `rusqlite` (`bundled`), `PRAGMA journal_mode = WAL`, `PRAGMA foreign_keys = ON`, `PRAGMA busy_timeout = 5000`, and Unix file mode `0600`.

### Schema
1. **`users`**:
   - `id INTEGER PRIMARY KEY AUTOINCREMENT`
   - `username TEXT NOT NULL UNIQUE`
   - `password_hash TEXT NOT NULL` (Argon2id PHC string)
   - `role TEXT NOT NULL CHECK (role IN ('admin', 'user'))`
   - `enabled INTEGER NOT NULL DEFAULT 1`
   - `created_at INTEGER NOT NULL`, `updated_at INTEGER NOT NULL`
2. **`sessions`**:
   - `token_hash TEXT PRIMARY KEY` (hex SHA-256 of 32 random bytes)
   - `user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE`
   - `expires_at INTEGER NOT NULL`, `created_at INTEGER NOT NULL`
3. **`access_keys`**:
   - `access_key_id TEXT PRIMARY KEY`
   - `secret_access_key TEXT NOT NULL`
   - `caps INTEGER NOT NULL` (`Capabilities` bitmask)
   - `buckets_json TEXT NOT NULL` (`"*"` or JSON string array of bucket names)
   - `user_id INTEGER REFERENCES users(id) ON DELETE SET NULL`
   - `description TEXT NOT NULL DEFAULT ''`
   - `enabled INTEGER NOT NULL DEFAULT 1`
   - `created_at INTEGER NOT NULL`
4. **`mounts`**:
   - `bucket TEXT PRIMARY KEY` (validated S3 `BucketName`)
   - `adapter_kind TEXT NOT NULL CHECK (adapter_kind IN ('local_dir', 'sftp'))`
   - `config_json TEXT NOT NULL` (serialized `MountBackendConfig`)
   - `public_read INTEGER NOT NULL DEFAULT 0`
   - `enabled INTEGER NOT NULL DEFAULT 1`
   - `created_at INTEGER NOT NULL`, `updated_at INTEGER NOT NULL`

### Hot-Path Key Lookup
- `AuthStore` maintains an in-memory `RwLock<HashMap<String, KeyEntry>>` snapshot synchronized on startup and on every key create/update/toggle/delete so S3 SigV4 verification executes in O(1) RAM without hitting SQLite per request.
- Static keys from TOML/env and dynamic keys from SQLite are merged at lookup time (SQLite keys cannot shadow static config keys of the same `access_key_id`).

---

## 4. Storage Adapters (`soko-adapters`)

Inspired by `tacogips/s3-gateway`'s `ObjectStoreBackend` contract and `POSIXPathMapper` path-safety model.

### `BucketAdapter` Trait
```rust
#[async_trait]
pub trait BucketAdapter: Send + Sync {
    fn kind(&self) -> AdapterKind;
    fn is_read_only(&self) -> bool;
    async fn head_object(&self, key: &str) -> Result<AdapterObjectMeta, AdapterError>;
    async fn get_object(
        &self,
        key: &str,
        range: Option<(u64, u64)>, // inclusive (start, end)
    ) -> Result<(AdapterObjectMeta, Bytes), AdapterError>;
    async fn put_object(
        &self,
        key: &str,
        body: Bytes,
        content_type: Option<&str>,
    ) -> Result<AdapterObjectMeta, AdapterError>;
    async fn delete_object(&self, key: &str) -> Result<(), AdapterError>;
    async fn list_objects_v2(
        &self,
        req: &AdapterListRequest,
    ) -> Result<AdapterListResult, AdapterError>;
    async fn health_check(&self) -> Result<(), AdapterError>;
}
```

### `LocalDirAdapter` Security & Semantics
- **Path containment (from `s3-gateway` `POSIXPathMapper`)**:
  - Rejects empty keys, leading/trailing `/`, `.` or `..` segments, NUL bytes, and backslashes (`\`).
  - Rejects symlinks at every path component (`symlink_metadata` check + `O_NOFOLLOW` on Unix) so symlinks inside a shared directory can never escape `root_path`.
  - Rejects non-regular files (FIFOs, sockets, device nodes).
- **ETag & Content-Type**:
  - Computes consistent strong `ETag` (`"<md5>"` for files <= 4 MiB; deterministic `sha256(ino:size:mtime_ns)` hex truncated to 32 chars for larger files) and infers `Content-Type` from file extension.
- **Atomic writes**:
  - `put_object` (when `read_only == false`) creates parent directories safely (verifying no symlink components), writes a sibling `.soko-tmp-<rand>` file, syncs, and atomically renames into place.
- **Listing**:
  - Walks `root_path` skipping symlinks and hidden `.soko-tmp-*` staging files, emitting sorted keys with `prefix`, `delimiter` (`CommonPrefixes`), `start_after`, `continuation_token`, and `max_keys` (capped at 1000).

### `SftpAdapter` Security & Semantics
- Implemented in pure Rust using `russh` + `russh-sftp` (Tokio async).
- Supports **password** authentication and **SSH private key** authentication (with optional passphrase).
- Supports configurable host-key verification: `Strict { sha256_fingerprint }` (recommended for production) or explicit `AcceptAny` (for local/dev testing).
- Strict remote path normalization under `remote_root` (rejects `..`, `.`, NUL, backslashes).
- Supports `head_object`, `get_object` (full and single-range `seek` + bounded read), `put_object` (auto-creates parent dirs when `!read_only`), `delete_object` (when `!read_only`), recursive `list_objects_v2` (with `prefix`, `delimiter`, `CommonPrefixes`, `start_after`, `continuation_token`, `max_keys`), and `health_check`.

---

## 5. Embedded Web GUI (`/_soko/`) & API (`/_soko/api/*`)

- **Static SPA**: Embedded via `include_str!` from `crates/soko-server/assets/gui/` (`index.html`, `style.css`, `app.js`). Zero external CDN dependencies.
- **Session Auth**:
  - `GET /_soko/api/auth/status`: `{ initialized: bool, authenticated: bool, user: Option<UserSummary> }`
  - `POST /_soko/api/auth/setup`: creates initial admin user (only permitted when `users` table is empty) and sets session cookie.
  - `POST /_soko/api/auth/login`: verifies username + Argon2id password, creates SQLite session row, sets `Set-Cookie: soko_session=<token>; HttpOnly; SameSite=Lax; Path=/_soko; Max-Age=86400` (+ `; Secure` when `is_tls`).
  - `POST /_soko/api/auth/logout`: deletes SQLite session row and clears cookie.
- **Authenticated Endpoints** (all require valid SQLite session cookie):
  - `GET /_soko/api/buckets`, `POST /_soko/api/buckets`, `DELETE /_soko/api/buckets/{bucket}`
  - `GET /_soko/api/buckets/{bucket}/objects?prefix=...&delimiter=/&continuation_token=...`
  - `GET /_soko/api/buckets/{bucket}/object?key=...` (downloads/previews object bytes with `Content-Type` and `ETag`)
  - `PUT /_soko/api/buckets/{bucket}/object?key=...` (uploads object)
  - `DELETE /_soko/api/buckets/{bucket}/object?key=...` (deletes object)
  - **Admin-only**:
    - `GET /_soko/api/keys`, `POST /_soko/api/keys`, `PATCH /_soko/api/keys/{id}`, `DELETE /_soko/api/keys/{id}`
    - `GET /_soko/api/mounts`, `POST /_soko/api/mounts`, `DELETE /_soko/api/mounts/{bucket}`, `POST /_soko/api/mounts/{bucket}/test`
    - `GET /_soko/api/users`, `POST /_soko/api/users`, `DELETE /_soko/api/users/{username}`

---

## 6. CLI & Configuration Additions

- `soko-server serve` flags:
  - `--auth-db <path>` (default `<data-dir>/auth.db`)
  - `--gui <bool>` / `--no-gui` (default `true`)
  - `--admin-user <username>` (`SOKO_ADMIN_USER`) + `--admin-password <password>` (`SOKO_ADMIN_PASSWORD`) for optional idempotent first-run admin bootstrap
  - `--mount-local <bucket=path[:ro]>` (repeatable)
- `soko.toml` additions:
  - `auth_db`, `gui_enabled`
  - `[[mounts]]` entries (`bucket`, `kind = "local_dir" | "sftp"`, `public_read`, `read_only`, `root_path` or SFTP connection fields)
- `soko-server user` CLI subcommands:
  - `soko-server user create <username> --password <pw> [--role admin|user] [--auth-db <path>]`
  - `soko-server user list [--auth-db <path>]`
  - `soko-server user passwd <username> --password <pw> [--auth-db <path>]`
  - `soko-server user delete <username> [--auth-db <path>]`
