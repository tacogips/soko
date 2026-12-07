# Plan 1: SQLite Authentication, Access Keys & Mount Persistence (`soko-auth`)

**Plan ID**: `gui-auth-adapters-plan-1-auth-sqlite`
**Status**: Completed
**Parallelizable**: Yes (disjoint from Plan 2 except root `Cargo.toml` workspace dependencies — add workspace deps once before parallelizing or run sequentially if touching `Cargo.toml`)
**Design Reference**: `design-docs/specs/design-gui-auth-adapters.md#3-sqlite-auth--metadata-store-soko-auth`
**Created**: 2026-12-07

## Deliverables
- `crates/soko-auth/Cargo.toml`
- `crates/soko-auth/src/lib.rs` (exports, error type `AuthError`, models: `UserRole`, `UserRecord`, `SessionRecord`, `AccessKeySummary`, `CreatedAccessKey`, `MountRecord`)
- `crates/soko-auth/src/store.rs` (`AuthStore::open`, WAL + foreign keys + `0600` perms, schema migrations, users CRUD + Argon2id hashing/verification, sessions create/verify/delete/prune, access_keys CRUD + in-memory `RwLock<HashMap<String, KeyEntry>>` hot-path cache, mounts CRUD)
- `crates/soko-auth/tests/auth_store.rs` (unit/integration tests covering schema creation, initial user bootstrap, Argon2id login success/failure, disabled user rejection, session expiry/revocation, S3 access key generation/lookup/toggle/delete + in-memory cache sync, mounts CRUD + persistence across reopen)

## Completion Criteria
- [x] `crates/soko-auth` compiles cleanly with `cargo clippy -p soko-auth --all-targets -- -D warnings`.
- [x] All tests in `soko-auth` pass with `cargo nextest run -p soko-auth`.
- [x] Every Rust file under `crates/soko-auth/` is strictly under 1000 lines.

## Progress Log
### Session: 2026-12-07
- **Status**: Completed. Implemented `crates/soko-auth` (`Cargo.toml`, `src/lib.rs`, `src/store.rs`, `tests/auth_store.rs`). All 5 integration tests pass and clippy (`-D warnings`) is clean.
