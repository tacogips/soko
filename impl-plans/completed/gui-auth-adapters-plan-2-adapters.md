# Plan 2: Storage Adapters — LocalDir & SFTP (`soko-adapters`)

**Plan ID**: `gui-auth-adapters-plan-2-adapters`
**Status**: Completed
**Parallelizable**: Yes (once workspace dependencies are added)
**Design Reference**: `design-docs/specs/design-gui-auth-adapters.md#4-storage-adapters-soko-adapters`
**Created**: 2026-12-07

## Deliverables
- `crates/soko-adapters/Cargo.toml`
- `crates/soko-adapters/src/lib.rs` (`AdapterKind`, `AdapterError`, `AdapterObjectMeta`, `AdapterListRequest`, `AdapterListResult`, `MountBackendConfig`, `LocalDirMountConfig`, `SftpMountConfig`, `SftpAuthConfig`, `SftpHostKeyPolicy`, `BucketAdapter` trait, `MountedBucket`, `MountRegistry`, `build_adapter`, `guess_content_type`)
- `crates/soko-adapters/src/local_dir.rs` (`LocalDirAdapter` with `s3-gateway`-inspired path validation, symlink rejection via `symlink_metadata`/`O_NOFOLLOW`, non-regular file rejection, deterministic ETag, single-range reads, atomic temp+rename writes honoring `read_only`, recursive `list_objects_v2` with prefix/delimiter/CommonPrefixes/pagination)
- `crates/soko-adapters/src/sftp.rs` (`SftpAdapter` using `russh` + `russh-sftp` with password & private-key auth, strict SHA-256 fingerprint or explicit `AcceptAny` host-key policy, remote path containment under `remote_root`, `head_object`, full & ranged `get_object`, `put_object`, `delete_object`, recursive `list_objects_v2`, `health_check`)
- `crates/soko-adapters/tests/local_dir_adapter.rs` (tests for path traversal rejection, symlink escape rejection, CRUD, Range reads, read-only enforcement, prefix/delimiter/pagination listing)
- `crates/soko-adapters/tests/sftp_adapter.rs` (in-process pure-Rust `russh` + `russh-sftp` server E2E test covering password auth, `list_objects_v2`, `head_object`, full & ranged `get_object`, `put_object`, `delete_object`, read-only enforcement, path traversal rejection, and `health_check`)

## Completion Criteria
- [x] `crates/soko-adapters` compiles cleanly with `cargo clippy -p soko-adapters --all-targets -- -D warnings`.
- [x] All tests in `soko-adapters` (both `LocalDirAdapter` and in-process `SftpAdapter`) pass with `cargo nextest run -p soko-adapters`.
- [x] Every Rust file under `crates/soko-adapters/` is strictly under 1000 lines.

## Progress Log
### Session: 2026-12-07
- **Status**: Completed.
- **Notes**: Implemented `crates/soko-adapters` (`BucketAdapter`, `MountRegistry`, `LocalDirAdapter`, `SftpAdapter`, shared pagination and MIME detection) plus `local_dir_adapter` and in-process `russh`/`russh-sftp` `sftp_adapter` E2E test suites. `cargo fmt --all`, `cargo clippy -p soko-adapters --all-targets -- -D warnings`, and `cargo nextest run -p soko-adapters` (8/8 passed) all succeeded.
