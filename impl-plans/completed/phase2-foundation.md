# Phase 2 Foundation: Dependencies, Shared Contracts, and PlatformIo Primitives

**Plan ID**: `phase2-foundation`
**Status**: In Progress
**Design Reference**: `design-docs/specs/architecture.md`, `design-docs/specs/design-storage-engine.md`, `design-docs/specs/design-soko-client.md`, `design-docs/specs/command.md`
**Created**: 2026-12-03
**Last Updated**: 2026-12-03

---

## Intent and Repository Context

Lock all Phase 2 workspace dependencies, freeze shared metadata/config/error data shapes and `PlatformIo` OS primitives, and declare stub module files in `soko-storage` and `soko-server` so all six Wave 2 implementation plans can execute in parallel with zero file overlap and independent compilation/test execution.

### Non-Goals
- Do not add async runtimes, TLS, or caching dependencies to `crates/soko-s3-core/Cargo.toml` (preserve `#![forbid(unsafe_code)]` Sans I/O boundary).
- Do not implement `moka` FD caching, packed append/compaction logic, `sendfile`, TLS server/client, or derivative workers here (stubs only for `packed.rs`, `compaction.rs`, `tls.rs`, `sendfile.rs`, `derivatives_codec.rs`).
- Do not add Phase 3 features (`io_uring`, L1 Parquet footer cache, `F_RDADVISE` tuning, `kTLS`).
- Do not modify `verification/*.lean` or `design-docs/`.

---

## Target Files and Exact Contracts

### 1. Workspace & Crate Manifests
- `Cargo.toml`, `Cargo.lock`:
  - Add `[workspace.dependencies]`: `moka = { version = "0.12", features = ["sync"] }`, `crc32c = "0.6"`, `rustls = { version = "0.23", default-features = false, features = ["ring", "logging", "std", "tls12"] }`, `tokio-rustls = { version = "0.26", default-features = false, features = ["ring", "logging", "tls12"] }`, `rustls-pemfile = "2"`, `rustls-native-certs = "0.8"`, `tower-service = "0.3"` (already locked in `Cargo.lock` as `0.3.3`), `image = { version = "0.25", default-features = false, features = ["jpeg", "png", "webp"] }`, `rcgen = "0.13"`.
  - Enable `http2` feature on `hyper` (`["http1", "http2", "server", "client"]`) and `hyper-util` (`["tokio", "server-auto", "client-legacy", "http1", "http2"]`).
- `crates/soko-storage/Cargo.toml`: add `moka.workspace = true`, `crc32c.workspace = true`.
- `crates/soko-server/Cargo.toml`: add `libc.workspace = true`, `rustls.workspace = true`, `tokio-rustls.workspace = true`, `rustls-pemfile.workspace = true`, `image.workspace = true`, and promote `tempfile.workspace = true` from `[dev-dependencies]` into `[dependencies]` (removing the dev-only duplicate so `src/derivatives_codec.rs` and tests both use it); add `rcgen.workspace = true` to `[dev-dependencies]`.
- `crates/soko-client/Cargo.toml`: add `rustls.workspace = true`, `tokio-rustls.workspace = true`, `rustls-pemfile.workspace = true`, `rustls-native-certs.workspace = true`, `tower-service.workspace = true` (required for `HttpOrHttpsConnector` to implement `tower_service::Service<http::Uri>` for `hyper_util::client::legacy::Client::build`); add `rcgen.workspace = true` to `[dev-dependencies]`.

### 2. Shared Storage Config, Error, and Metadata Contracts
- `crates/soko-storage/src/config.rs` (imitate `StorageConfig` and `StorageError` style):
  - Extend `StorageConfig` (keep `StorageConfig::new` defaults safe for Phase 1 tests):
    - `pub segment_max_bytes: u64` (default `268_435_456`)
    - `pub compact_min_dead_ratio: f64` (default `0.5`)
    - `pub fd_wait_timeout_ms: u64` (default `5_000`)
    - `pub max_write_maintenance_fds: Option<usize>` (default `None`, derived from `fd_reserve`)
    - `pub derivatives_enabled: bool` (default `false`)
  - Extend `StorageError`: `SlowDown`, `RepairRequired(String)`, `InvalidArgument(String)`.
  - Extend `VerifyReport`: add `pub checked_segments: u64`, `pub checked_packed_objects: u64`.
  - Add `CompactOptions { pub min_dead_ratio: f64, pub force: bool, pub seal_active: bool }` (with `Default` `0.5, false, false`) and `CompactReport { pub segments_compacted: u64, pub objects_relocated: u64, pub bytes_reclaimed: u64, pub segments_retired: u64 }`.
- `crates/soko-storage/src/meta.rs` (imitate CBOR serde types in `meta.rs:5-72`):
  - Add:
    ```rust
    #[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
    pub struct DerivedSource {
        pub src_bucket: String,
        pub src_bucket_id: [u8; 16],
        pub src_key: String,
        pub src_generation: u64,
    }
    #[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
    pub enum SegmentState { #[default] Active, Sealed, Retired }
    ```
  - Add `#[serde(default)] pub derived_source: Option<DerivedSource>` to `ObjectMeta`.
  - Add `#[serde(default)] pub bucket_id: [u8; 16]` to `BucketMeta`.
  - Add `#[serde(default)] pub state: SegmentState` to `SegmentMeta`.
  - Add `pub fn new_bucket_id() -> Result<[u8; 16], StorageError>` filling 16 random bytes via `getrandom::fill` and retrying if all-zero so generated IDs are never `[0u8; 16]`.
- Call-site updates for new struct fields (compile compatibility only):
  - `crates/soko-storage/src/engine.rs`: populate `bucket_id: meta::new_bucket_id()?` in `create_bucket`, `derived_source: None` in `publish_blob`.
  - `crates/soko-storage/src/multipart.rs`: populate `derived_source: None` in `complete_multipart_upload`.
  - `crates/soko-storage/tests/maintenance_regressions.rs` and `crates/soko-storage/tests/storage_core.rs`: populate `state: SegmentState::Active` / `derived_source: None` in literal test fixtures.

### 3. `PlatformIo` Phase 2 OS Primitives
- `crates/soko-storage/src/platform.rs` (imitate `NativePlatformIo` in `platform.rs:33-173`):
  - Add methods to `PlatformIo` (with safe defaults on the trait so existing test doubles in `crates/soko-storage/tests/durability.rs` remain source-compatible):
    - `fn preallocate(&self, fd: BorrowedFd<'_>, len: u64) -> io::Result<()>`
    - `fn clone_file_into_tmp(&self, src_dir: BorrowedFd<'_>, src_name: &str, tmp_dir: BorrowedFd<'_>, tmp_name: &str) -> io::Result<bool>`
    - `fn openat_read_nocache(&self, dir: BorrowedFd<'_>, name: &str) -> io::Result<OwnedFd>`
    - `fn openat_segment_rw(&self, dir: BorrowedFd<'_>, name: &str, create: bool, cold_write: bool) -> io::Result<OwnedFd>`
    - `fn pwrite_all(&self, fd: BorrowedFd<'_>, buf: &[u8], offset: u64) -> io::Result<()>`
    - `fn ftruncate_file(&self, fd: BorrowedFd<'_>, len: u64) -> io::Result<()>`
  - Implement natively on `NativePlatformIo`:
    - `preallocate`: skip if `len == 0`; on macOS `fcntl(F_PREALLOCATE, &fstore_t)` trying `F_ALLOCATECONTIG | F_ALLOCATEALL` then `F_ALLOCATEALL` without altering logical EOF; on Linux `fallocate(FALLOC_FL_KEEP_SIZE)`; ignore `ENOTSUP`/`EOPNOTSUPP`/`EINVAL`/`ENOSYS` and return `Ok(())`.
    - `clone_file_into_tmp`: on macOS call `libc::clonefileat(src_dir, src_name_cstr, tmp_dir, tmp_name_cstr, 0)` (returning `Ok(true)` on `0`, `Ok(false)` on `ENOTSUP`/`EXDEV`/`EINVAL`/`ENOSYS`); on Linux create `tmp_name` (`O_WRONLY|O_CREAT|O_EXCL|O_CLOEXEC|O_NOFOLLOW`), try `FICLONE` ioctl then `copy_file_range` loop (unlinking temp and returning `Ok(false)` on unsupported/cross-device errors).
    - `openat_read_nocache`: `openat_read` + `mac_fcntl(F_NOCACHE, 1)` on macOS; `openat_read` on Linux (callers use `post_sync_cold_hint` / `DONTNEED`).
    - `openat_segment_rw`: `OFlags::RDWR | OFlags::CLOEXEC | OFlags::NOFOLLOW` (plus `CREATE | EXCL` if `create`), `Mode::RUSR | Mode::WUSR`, setting `F_NOCACHE` on macOS when `cold_write` is true.
    - `pwrite_all`: loop `rustix::io::pwrite` with checked offset advancement until all bytes are written or `WriteZero`.
    - `ftruncate_file`: `rustix::fs::ftruncate`.

### 4. Module Stubs for Parallel Wave 2 Ownership
- `crates/soko-storage/src/lib.rs`: add `pub mod packed; pub mod compaction;` and re-export `CompactOptions`, `CompactReport`, `DerivedSource`, `SegmentState`.
- Create empty module stubs: `crates/soko-storage/src/packed.rs`, `crates/soko-storage/src/compaction.rs`.
- `crates/soko-server/src/lib.rs`: add `pub mod tls; pub mod sendfile; pub mod derivatives_codec;`.
- Create empty module stubs: `crates/soko-server/src/tls.rs`, `crates/soko-server/src/sendfile.rs`, `crates/soko-server/src/derivatives_codec.rs`.

---

## Key Pitfalls and What NOT to Do
- **CBOR backward compatibility**: Phase 1 `metadata.db` records omit `derived_source`, `bucket_id`, and `state`; every new field MUST carry `#[serde(default)]` and be tested by decoding raw Phase 1 CBOR payloads lacking those keys.
- **macOS `F_PREALLOCATE` logical EOF**: `F_PREALLOCATE` reserves blocks without changing file size; never call `ftruncate` to extend logical EOF during `preallocate`.
- **`clonefileat` destination existence**: macOS `clonefileat` fails with `EEXIST` if `tmp_name` already exists; do NOT pre-create `tmp_name` before calling `clonefileat`. Validate C-string interior NULs before FFI.
- **Do not use `aws-lc-rs`**: configure `rustls` / `tokio-rustls` with `default-features = false, features = ["ring", ...]` so builds stay portable without external CMake/NASM build tools.
- **Do not touch `crates/soko-s3-core/`** or remove `UnsupportedPhase1` yet (Phase 1 tests still run until Wave 3/4).

---

## Tests and Verification
- Add `crates/soko-storage/tests/platform_io_phase2.rs`:
  - Legacy CBOR payloads without `derived_source`/`bucket_id`/`state` decode cleanly to `None`/`[0u8; 16]`/`SegmentState::Active`.
  - `new_bucket_id()` produces non-zero distinct 16-byte IDs.
  - `preallocate(fd, 65536)` succeeds and leaves logical file length `0`.
  - `clone_file_into_tmp` clones a file into `tmp/` with identical bytes and independent mutation (copy-on-write on APFS / `FICLONE` or `copy_file_range` on Linux).
  - `openat_segment_rw` + `pwrite_all` + `ftruncate_file` round-trip bytes and exact lengths.
- Verification commands (using authorized external build/cache locations outside the repo):
  - `CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p2-foundation CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-foundation RUSTC_WRAPPER= cargo check --workspace --all-targets` -> exit 0.
  - `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p2-foundation CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-foundation RUSTC_WRAPPER= cargo nextest run -p soko-storage --test platform_io_phase2` -> all pass.

---

## Amendment 2026-12-03 (blocked-wave-scope-or-contract, round 1)
- **Decision (Blocker: generated build/cache outputs `target/`, `.mise/cache/sccache/`)**: Explicitly authorize external per-plan build and cache locations outside the repository rather than writing into `target/` or `.mise/cache/sccache/`. Run every Cargo command via `mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p2-foundation CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-foundation RUSTC_WRAPPER= cargo ...` (keeping `CARGO_HOME` at `~/.cargo` per `AGENTS.md`, `CARGO_TERM_QUIET=true`, and `artifactRoots: []`). Disabling `RUSTC_WRAPPER` avoids invoking `sccache` against repo-local `.mise/cache/sccache/` and avoids spawning an orphan daemon, leaving `target/` and `.mise/cache/sccache/` completely untouched.

---

## Completion Criteria
- [x] Phase 2 dependencies added and locked in `Cargo.toml` / `Cargo.lock` without modifying `crates/soko-s3-core/Cargo.toml`.
- [x] `StorageConfig`, `StorageError`, `VerifyReport`, `CompactOptions`, `CompactReport`, `DerivedSource`, `SegmentState`, `BucketMeta.bucket_id`, and `ObjectMeta.derived_source` defined with backward-compatible CBOR serde.
- [x] `PlatformIo` Phase 2 methods implemented on `NativePlatformIo` and tested in `platform_io_phase2.rs`.
- [x] Stub modules declared in `soko-storage/src/lib.rs` and `soko-server/src/lib.rs`.
- [x] `cargo check --workspace --all-targets` and `platform_io_phase2` tests pass cleanly.

## Progress Log
### Session: 2026-12-03
- **Status**: Planned (Ready for Wave 1 execution).

### Session: 2026-12-03 (implementation)
- Added the Phase 2 workspace and crate dependencies and resolved the lockfile with ring-backed TLS.
- Foundation storage interfaces and platform primitives are in implementation; verification and formal review remain pending.

### Session: 2026-12-03 (foundation verification)
- Implemented storage contracts, defaulted legacy metadata, native platform I/O primitives, and module stubs.
- Workspace all-target check passed; `platform_io_phase2` passed 2 tests on macOS using the authorized external build directory. Formal review remains downstream.
