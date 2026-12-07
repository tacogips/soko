# Plan 3: Server Integration for SQLite Auth, MountRegistry & `soko user` CLI (`soko-server`)

**Plan ID**: `gui-auth-adapters-plan-3-server-adapters-auth`
**Status**: Completed
**Parallelizable**: No (depends on Plan 1 and Plan 2)
**Design Reference**: `design-docs/specs/design-gui-auth-adapters.md#3-sqlite-auth--metadata-store-soko-auth`, `#4-storage-adapters-soko-adapters`, `#6-cli--configuration-additions`
**Created**: 2026-12-07

## Deliverables
- `crates/soko-server/Cargo.toml` (add `soko-auth` and `soko-adapters` dependencies)
- `crates/soko-server/src/config.rs` (add `auth_db`, `gui_enabled`, `admin_bootstrap`, `mounts` TOML/struct fields)
- `crates/soko-server/src/cli.rs` (add `--auth-db`, `--no-gui`, `--admin-user`, `--admin-password`, `--mount-local` to `soko serve`; add `soko user create|list|passwd|delete` subcommands)
- `crates/soko-server/src/ops_adapter.rs` (NEW: S3 protocol handlers for mounted `BucketAdapter` buckets — `head_object`, `get_object` with RFC 9110 `Range` + conditionals, `put_object`, `delete_object`, `delete_objects`, `list_objects_v2`, `copy_object` including cross-adapter/native copy)
- `crates/soko-server/src/server.rs`, `fast_read.rs`, `ops_bucket.rs`, `ops_object_read.rs`, `ops_object_write.rs` (wire `AuthStore` merged key lookup into SigV4, wire `MountRegistry` into `ListBuckets`/`HeadBucket`/object operations, hand off `/_soko*` and mounted buckets from `fast_read.rs` to Hyper before raw writes)
- `crates/soko-server/tests/e2e_adapters_and_auth.rs` (E2E tests using `soko-client` SDK & CLI against live `soko serve` with SQLite-issued S3 keys, LocalDir mount, and in-process SFTP mount over S3 protocol: `ListBuckets`, `ListObjectsV2`, `HeadObject`, `GetObject`, `Range GET 206`, `PutObject`, `DeleteObject`, `CopyObject`, and read-only enforcement)

## Completion Criteria
- [x] All existing Phase 1-3 + audit tests continue to pass with zero regressions.
- [x] New `e2e_adapters_and_auth` tests pass for SQLite S3 credentials, `LocalDirAdapter`, and `SftpAdapter` over S3 protocol.
- [x] Every Rust file under `crates/soko-server/` is strictly under 1000 lines.

## Progress Log
### Session: 2026-12-07
- **Status**: Completed.
- **Notes**: Added `object_meta` SQLite persistence in `soko-auth`, wired `AuthStore` and `MountRegistry` into `soko-server` S3 routing, fast-path handoff, `soko serve` flags, and `soko user` CLI subcommands, and verified all 350 workspace tests pass (`cargo fmt`, `cargo clippy --workspace --all-targets -- -D warnings`, `cargo nextest run --workspace`).
