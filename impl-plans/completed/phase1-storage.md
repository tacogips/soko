# Phase 1 `soko-storage` Engine Implementation Plan

**Plan ID**: `phase1-storage`
**Status**: Completed
**Design Reference**: `design-docs/specs/design-storage-engine.md`, `verification/StorageEngine.lean`
**Created**: 2026-12-02
**Last Updated**: 2026-12-02

---

## Design Document Reference

**Sources**: `design-docs/specs/design-storage-engine.md`, `design-docs/specs/architecture.md`, `verification/StorageEngine.lean`

### Intent & Context
Implement the single-node, read-optimized storage engine `soko-storage` targeting both **macOS (Darwin/APFS)** and **Linux (ext4/XFS/btrfs/NVMe)** with zero compile-time dependency on `soko-s3-core` so Wave 2 runs concurrently with `phase1-s3-core`. Pin the public `StorageEngine` API so Wave 3 `phase1-server` can wire all S3 endpoints directly.

### Scope
**Included**:
- Immutable blob storage under `<data-dir>/objects/<h0>/<32-hex>` with 258 permanently pinned DirFDs (`256` shard dirs + `tmp/` + `segments/`), durable fresh-directory initialization (`DESIGN-002`), and `*at` syscalls via `rustix`.
- `redb` ACID metadata store (`buckets`, `objects`, `segments`, `multipart`, `gc_queue`) + startup-loaded `DashMap` index + serialized `redb` -> `DashMap` publication lock.
- Reader pin-at-lookup (`LocationLease`, `PinnedObject`) preventing GC unlink while readers are active (`StorageEngine.lean`).
- `FdBudget` enforcement against soft `RLIMIT_NOFILE`, `FdPermit` semaphore admission control, `FdProvider` seam, bounded `BufferPool`, and single-block vs streamed read dispatch (`choose_read_dispatch`).
- `PlatformIo` trait with macOS (`F_FULLFSYNC`/`F_BARRIERFSYNC`/`F_NOCACHE`) and Linux (`fdatasync`/`fsync`/`DONTNEED`) implementations, plus injectable mock/fault wrapper for durability tests (`DESIGN-002`, `DESIGN-006`).
- Durable multipart state machine (`Active -> Completing -> Completed | Active | Aborted`) with `DESIGN-001` startup recovery, `DESIGN-002` `UploadPart` file + `tmp_dir_fd` durability, and `DESIGN-006` live pre-commit rollback, uncertain-commit `redb` reconciliation, and failed-rollback retry/abort reconciliation.
- `ListObjectsV2` B-tree scan, `CopyObject` blob staging, `gc`, and `verify`.

**Excluded (Non-Goals)**:
- Packed Object Storage writes & compaction (`packed_threshold_bytes` MUST be `0` in Phase 1; reject `> 0` with explicit config error while preserving `ObjectLocation::Packed` enum variant).
- `moka` FD LRU cache (Phase 2 behind `FdProvider`), `sendfile` zero-copy (Phase 2), `io_uring` (Phase 3), derivative worker.

---

## Modules & Pinned Contracts

Keep every `.rs` file under 1000 lines; follow `.claude/skills/rust-coding-standards/SKILL.md` (no `.unwrap()`/`.expect()` in production).

### 1. `crates/soko-storage/src/config.rs`
```rust
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SyncMode { Strict, Barrier, Relaxed }

#[derive(Debug, Clone)]
pub struct StorageConfig {
    pub data_dir: PathBuf,
    pub sync_mode: SyncMode,
    pub inline_read_threshold: u64,   // default 262_144 (256 KiB)
    pub cold_write_threshold: u64,    // default 0 (off)
    pub packed_threshold_bytes: u64,  // Phase 1 MUST be 0
    pub fd_cache_size: usize,         // budgeted & clamped against RLIMIT_NOFILE
    pub max_concurrent_reads: usize,  // default 256
    pub fd_reserve: usize,            // default 128
    pub buffer_pool_chunks: usize,    // bounded buffer pool capacity
    pub stream_chunk_size: usize,     // default 65_536 (64 KiB)
}
```
- Define `StorageError` (`thiserror::Error`: `BucketAlreadyExists`, `BucketNotEmpty`, `NoSuchBucket`, `NoSuchKey`, `NoSuchUpload`, `InvalidPart`, `InvalidPartOrder`, `EntityTooSmall`, `PreconditionFailed`, `DatabaseLocked`, `UnsupportedPhase1(&'static str)`, `CorruptedObject`, `InsufficientFdLimit`, `Io`), `ListObjectsOptions`, `ListObjectsPage`, `MultipartPartInput`, `VerifyReport`, `GcReport`.

### 2. `crates/soko-storage/src/meta.rs`
```rust
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub enum ObjectLocation {
    Blob { blob_id: [u8; 16] },
    Packed { segment_id: u32, offset: u64, length: u64 },
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct ObjectMeta {
    pub generation: u64,
    pub location: ObjectLocation,
    pub size: u64,
    pub etag: String,
    pub last_modified: i64,
    pub content_type: String,
    pub user_meta: BTreeMap<String, String>,
}
```
- Define `BucketMeta { created_at: i64, public_read: bool }`, `SegmentMeta`, `MultipartState { Active, Completing, Completed { etag: String }, Aborted }`, `PartMeta { part_number: u16, etag: String, size: u64, tmp_name: String, raw_md5: [u8; 16] }`, `MultipartMeta`, `GarbageEntry`, CBOR encode/decode helpers via `ciborium`, `blob_id_hex([u8; 16]) -> String` (32 lowercase hex chars), and `redb::TableDefinition` constants (`buckets`, `objects`, `segments`, `multipart`, `gc_queue`, `meta_seq`).

### 3. `crates/soko-storage/src/platform.rs`
```rust
pub trait PlatformIo: Send + Sync {
    fn sync_file(&self, fd: BorrowedFd<'_>, mode: SyncMode) -> io::Result<()>;
    fn sync_dir(&self, dir_fd: BorrowedFd<'_>, mode: SyncMode) -> io::Result<()>;
    fn pread(&self, fd: BorrowedFd<'_>, buf: &mut [u8], offset: u64) -> io::Result<usize>;
    fn openat_read(&self, dir_fd: BorrowedFd<'_>, name: &str) -> io::Result<OwnedFd>;
    fn openat_create_tmp(&self, tmp_dir_fd: BorrowedFd<'_>, name: &str, cold_write: bool) -> io::Result<OwnedFd>;
    fn renameat_into_shard(&self, tmp_dir_fd: BorrowedFd<'_>, tmp_name: &str, shard_dir_fd: BorrowedFd<'_>, blob_name: &str) -> io::Result<()>;
    fn unlinkat_file(&self, dir_fd: BorrowedFd<'_>, name: &str) -> io::Result<()>;
    fn post_sync_cold_hint(&self, fd: BorrowedFd<'_>) -> io::Result<()>;
    fn copy_file_seam(&self, src: BorrowedFd<'_>, dst: BorrowedFd<'_>, len: u64) -> io::Result<u64>;
}
```
- Implement `NativePlatformIo`:
  - macOS (`#[cfg(target_os = "macos")]`): `F_FULLFSYNC` (`Strict`), `F_BARRIERFSYNC` (`Barrier`), no-op (`Relaxed`) on both `sync_file` and `sync_dir`; `F_NOCACHE` set **before** writing when `cold_write == true`.
  - Linux (`#[cfg(target_os = "linux")]`): `fdatasync` (`sync_file`), `fsync` (`sync_dir`) for `Strict`/`Barrier`, no-op (`Relaxed`); `POSIX_FADV_DONTNEED` in `post_sync_cold_hint` **after** `fdatasync`.
  - `copy_file_seam`: portable Phase 1 streaming loop (clean seam for Phase 2 `clonefile`/`copy_file_range`).

### 4. `crates/soko-storage/src/fd.rs`
- `PinnedDirs`: pre-creates `<data-dir>/`, `tmp/`, `objects/`, `objects/00..ff/`, `segments/`, **durably syncs every newly created directory and its parent directory via `PlatformIo::sync_dir` (`DESIGN-002`)**, and pins all 258 `OwnedFd`s.
- `FdBudget`: queries soft `RLIMIT_NOFILE` via `rustix::process::getrlimit(Resource::Nofile)`, enforces `258 + clamped_fd_cache + max_concurrent_reads + reserve <= rlimit_nofile` (matches `StorageEngine.lean::fdBudget_within_rlimit`), clamps `fd_cache_size` with warning or returns `StorageError::InsufficientFdLimit`.
- `FdProvider` + `FdPermit`: semaphore-bounded admission control holding `OwnedSemaphorePermit` until FD drop; Phase 1 opens blobs on demand via `openat_read(shard_dir_fd, name)`.
- `BufferPool`: bounded pool of reusable `BytesMut` buffers tied to semaphore permits.

### 5. `crates/soko-storage/src/lease.rs`
- `FileKey { Blob([u8; 16]), Segment(u32) }`.
- `LeaseTable`: atomic reader refcount per `FileKey` + pending-reclaim marker so `release()` can signal safe unlink when refcount hits `0` and entry is unreferenced.
- `PinnedObject { pub meta: Arc<ObjectMeta>, lease: LocationLease }` (RAII drop releases lease).

### 6. `crates/soko-storage/src/io_ops.rs`
- `ReadDispatch { Empty, SingleBlock(u64), Streamed(u64) }` + `choose_read_dispatch(inline_threshold: u64, slice_len: u64) -> ReadDispatch` (matches `StorageEngine.lean::chooseReadDispatch`).
- `read_slice_single_block(&self, pinned: &PinnedObject, offset: u64, len: u64) -> Result<Bytes, StorageError>`: `pread_exact` loop failing on premature EOF (`CorruptedObject`).
- `read_slice_chunk(&self, fd: BorrowedFd<'_>, offset: u64, len: usize) -> Result<Bytes, StorageError>`: bounded chunk reader for streaming responses.
- `StagedBlobWriter`: writes to `tmp/<id>.part`, streams MD5 + optional SHA-256 + byte count, syncs file (`sync_file`), applies `post_sync_cold_hint` if cold, `renameat_into_shard`, syncs `shard_dir_fd` (`sync_dir`), returning `StagedBlob { blob_id, size, etag, raw_md5, sha256_hex }` ready for serialized publication.

### 7. `crates/soko-storage/src/multipart.rs` (`DESIGN-001`, `DESIGN-002`, `DESIGN-006`)
- Per-upload async/blocking mutex map serializing `UploadPart`, `CompleteMultipartUpload`, and `AbortMultipartUpload` per `upload_id`.
- **Ownership binding invariant**: `upload_part`, `upload_part_reader`, `complete_multipart_upload`, and `abort_multipart_upload` ALL take `(bucket: &str, key: &str, upload_id: &str, ...)`. Under the per-upload lock immediately after loading `MultipartMeta` from `redb`, verify `meta.bucket == bucket && meta.key == key`; on any mismatch, return `StorageError::NoSuchUpload` without mutating state or queueing GC.
- `create_multipart_upload(bucket, key, content_type, user_meta) -> Result<String, StorageError>` (`Active` in `redb`).
- `upload_part(bucket, key, upload_id, part_number: u16, data: &[u8])` / `upload_part_reader(bucket, key, upload_id, part_number: u16, reader)` -> `Result<PartMeta, StorageError>`:
  - Rejects if `(bucket, key)` ownership mismatches (`NoSuchUpload`), state != `Active`, or `part_number` not in `1..=10_000`.
  - **DESIGN-002**: writes `tmp/mp-<upload_id>-<part_num>-<id>.part`, runs `PlatformIo::sync_file` THEN `PlatformIo::sync_dir(tmp_dir_fd)` BEFORE updating `redb`. On sync error: unlinks failed tmp file (best effort), does NOT touch `redb`, preserves any previously committed part for `part_number`.
  - Commits part in `redb` (queueing superseded part file for GC) and returns `PartMeta`.
- `complete_multipart_upload(bucket, key, upload_id, parts: &[MultipartPartInput]) -> Result<ObjectMeta, StorageError>`:
  - Under per-upload lock: verify `(bucket, key)` ownership (`NoSuchUpload` on mismatch); if `Completed { etag }`, return committed metadata idempotently; if `Completing` (stranded by prior failed live rollback — `DESIGN-006`), reconcile `Completing -> Active` first; if `Aborted` or missing, return `NoSuchUpload`.
  - Validates strictly ascending `1..=10_000`, matching ETags, all non-final parts `>= 5_242_880` bytes (`EntityTooSmall`).
  - Persists `Completing`, streams parts into staging blob in `tmp/`, syncs file, `renameat` into shard, syncs `shard_dir_fd`, invokes `multipart_hook.before_final_commit(upload_id)`, and under serialized publication lock atomically commits `ObjectMeta` (multipart ETag `"<md5-of-raw-part-md5s>-<part-count>"`) + `Completed` + old part files in `gc_queue` in ONE `redb` transaction (invoking `multipart_hook.after_final_commit_uncertain(upload_id)` immediately after `redb.commit()`), then updates `DashMap`.
  - **DESIGN-006**:
    - Known pre-commit failure -> under per-upload lock, unlink ONLY this attempt's unreferenced assembled file/blob, preserve prior object & recorded parts, call `multipart_hook.on_rollback_write(upload_id)` then transition `Completing -> Active` in `redb`, return error.
    - Uncertain commit outcome -> call `multipart_hook.on_reconcile_read(upload_id)` then read `redb` under per-upload lock before cleanup: if `Completed`, preserve committed blob and publish to `DashMap`; if `Completing`, roll back to `Active` and unlink unreferenced assembled output; if `redb` cannot be read, skip rollback & blob unlink and return error.
- `abort_multipart_upload(bucket, key, upload_id) -> Result<(), StorageError>`:
  - Under per-upload lock: verify `(bucket, key)` ownership (`NoSuchUpload` on mismatch); if `Active` OR unheld stranded `Completing` (`DESIGN-006`), verify in `redb` not `Completed`, transition to `Aborted`, queue all recorded part files for GC.

### 8. `crates/soko-storage/src/engine.rs` & `crates/soko-storage/src/lib.rs`
```rust
/// Default-no-op fault-injection seam for real `redb` multipart commit/rollback testing (`DESIGN-006`).
pub trait MultipartCommitHook: Send + Sync {
    fn before_final_commit(&self, _upload_id: &str) -> Result<(), StorageError> { Ok(()) }
    fn after_final_commit_uncertain(&self, _upload_id: &str) -> Result<(), StorageError> { Ok(()) }
    fn on_rollback_write(&self, _upload_id: &str) -> Result<(), StorageError> { Ok(()) }
    fn on_reconcile_read(&self, _upload_id: &str) -> Result<(), StorageError> { Ok(()) }
}
pub struct NoopMultipartCommitHook;

pub struct StorageEngine { /* db, dashmap index, pub_lock, pinned_dirs, platform_io, multipart_hook, fd_provider, leases, buffer_pool, multipart_locks, config */ }
impl StorageEngine {
    pub fn open(config: StorageConfig) -> Result<Self, StorageError>; // uses NativePlatformIo + NoopMultipartCommitHook
    pub fn open_with_platform(config: StorageConfig, platform: Arc<dyn PlatformIo>) -> Result<Self, StorageError>;
    pub fn open_with_hooks(config: StorageConfig, platform: Arc<dyn PlatformIo>, multipart_hook: Arc<dyn MultipartCommitHook>) -> Result<Self, StorageError>;
    pub fn create_bucket(&self, bucket: &str, public_read: bool) -> Result<(), StorageError>;
    pub fn delete_bucket(&self, bucket: &str) -> Result<(), StorageError>;
    pub fn head_bucket(&self, bucket: &str) -> Result<BucketMeta, StorageError>;
    pub fn list_buckets(&self) -> Result<Vec<(String, BucketMeta)>, StorageError>;
    pub fn get_pinned(&self, bucket: &str, key: &str) -> Result<Option<PinnedObject>, StorageError>;
    pub fn read_slice_single_block(&self, pinned: &PinnedObject, offset: u64, len: u64) -> Result<Bytes, StorageError>;
    pub fn open_blob_reader(&self, pinned: &PinnedObject) -> Result<PinnedBlobFd, StorageError>;
    pub fn begin_blob_write(&self, expected_len: Option<u64>) -> Result<StagedBlobWriter, StorageError>;
    pub fn publish_blob<F>(&self, bucket: &str, key: &str, staged: StagedBlob, content_type: String, user_meta: BTreeMap<String, String>, precondition: F) -> Result<ObjectMeta, StorageError> where F: FnOnce(Option<&ObjectMeta>) -> Result<(), StorageError>;
    pub fn delete_object<F>(&self, bucket: &str, key: &str, precondition: F) -> Result<bool, StorageError> where F: FnOnce(Option<&ObjectMeta>) -> Result<(), StorageError>;
    pub fn copy_object<F>(&self, src: &PinnedObject, dst_bucket: &str, dst_key: &str, content_type: String, user_meta: BTreeMap<String, String>, precondition: F) -> Result<ObjectMeta, StorageError> where F: FnOnce(Option<&ObjectMeta>) -> Result<(), StorageError>;
    pub fn list_objects_v2(&self, bucket: &str, opts: &ListObjectsOptions) -> Result<ListObjectsPage, StorageError>;
    pub fn create_multipart_upload(&self, bucket: &str, key: &str, content_type: String, user_meta: BTreeMap<String, String>) -> Result<String, StorageError>;
    pub fn upload_part(&self, bucket: &str, key: &str, upload_id: &str, part_number: u16, data: &[u8]) -> Result<PartMeta, StorageError>;
    pub fn upload_part_reader<R: std::io::Read>(&self, bucket: &str, key: &str, upload_id: &str, part_number: u16, reader: &mut R) -> Result<PartMeta, StorageError>;
    pub fn complete_multipart_upload(&self, bucket: &str, key: &str, upload_id: &str, parts: &[MultipartPartInput]) -> Result<ObjectMeta, StorageError>;
    pub fn abort_multipart_upload(&self, bucket: &str, key: &str, upload_id: &str) -> Result<(), StorageError>;
    pub fn run_gc(&self) -> Result<GcReport, StorageError>;
    pub fn verify_integrity(&self) -> Result<VerifyReport, StorageError>;
}
```
- Startup recovery order in `open_with_hooks` (**DESIGN-001**):
  1. Reject `config.packed_threshold_bytes > 0` (`UnsupportedPhase1`).
  2. Open `redb` (map lock conflict to `StorageError::DatabaseLocked`).
  3. **Resolve interrupted `Completing` -> `Active`** in `redb` BEFORE any `tmp/` sweep or serving.
  4. Sweep `tmp/` files not referenced by any `Active` multipart upload.
  5. Drain `gc_queue` for locations unreferenced by live `objects`.
  6. Load `objects` into `DashMap` and check `segments` lengths (truncate trailing bytes; fail fast if `actual < committed_len`).

---

## Pitfalls & What Not To Do

- Do NOT allow `upload_part`, `complete_multipart_upload`, or `abort_multipart_upload` without verifying `MultipartMeta.(bucket, key)` ownership under the per-upload lock (must return `StorageError::NoSuchUpload` on mismatch without mutating state).
- Do NOT unlink a superseded blob while its `LocationLease` count > 0 (`StorageEngine.lean::reclaimLocation_preserves_safe`).
- Do NOT sweep `tmp/` before resolving `Completing -> Active` at startup (`DESIGN-001`).
- Do NOT acknowledge `UploadPart` in `strict`/`barrier` mode before BOTH `sync_file` AND `sync_dir(tmp_dir_fd)` succeed (`DESIGN-002`).
- Do NOT unlink the assembled blob on an uncertain commit failure before confirming `redb` does not record `Completed` (`DESIGN-006`).
- Do NOT bypass real `redb` transactions in production; `StorageEngine::open` must use `NoopMultipartCommitHook`.
- Do NOT return `404 NoSuchKey` when a committed `ObjectMeta` points to a missing blob file; return `StorageError::CorruptedObject` (mapped to `500` by server).
- Do NOT touch `Cargo.toml`, `Cargo.lock`, or any file outside `crates/soko-storage/`.

---

## Test Cases & Verification

### Required Tests
- `crates/soko-storage/tests/storage_core.rs`:
  - Bucket CRUD (`409` duplicate, `409` non-empty with objects or active multipart, `404` missing).
  - Immutable overwrite while reader holds `PinnedObject`: old reader still reads exact original bytes; new reader sees new generation; superseded blob reclaimed only after old `PinnedObject` drops.
  - `FdBudget` validation/clamping against `RLIMIT_NOFILE`; `choose_read_dispatch` boundary cases (`0`, `inline_threshold`, `inline_threshold + 1`); `packed_threshold_bytes > 0` rejected in Phase 1.
  - `ListObjectsV2` prefix, `/` delimiter (`CommonPrefixes`), `start_after`, `continuation_token`, `max_keys`.
  - `CopyObject`, `run_gc` orphan blob sweep, `verify_integrity` detecting a manually deleted committed blob -> `CorruptedObject`.
- `crates/soko-storage/tests/multipart_and_recovery.rs` (using `StorageEngine::open_with_hooks` with `FaultInjectingPlatformIo` and a test `MultipartCommitHook`):
  - **Ownership binding**: calling `upload_part`, `complete_multipart_upload`, and `abort_multipart_upload` with a wrong bucket or wrong key returns `StorageError::NoSuchUpload` and leaves the upload and its recorded parts untouched.
  - `DESIGN-001`: Simulate restart after persisting `Completing` (before rename and after rename) -> upload reverts to `Active` with parts intact, retry succeeds AND abort works in separate case; simulate restart after atomic `ObjectMeta` + `Completed` commit -> retry returns committed `ETag` and bytes are readable.
  - `DESIGN-002`: Assert call-order trace `[sync_file, sync_dir(tmp_dir_fd)]` precedes `redb` commit on `UploadPart`; inject `sync_dir` failure on initial and replacement part -> `UploadPart` fails and prior committed part remains intact; assert fresh data-dir creation calls `sync_dir` on created dirs + parents.
  - `DESIGN-006` (driving live `complete_multipart_upload` and `abort_multipart_upload` without restart via `FaultInjectingPlatformIo` + `MultipartCommitHook`):
    - Pre-commit failure (assembly/sync `ENOSPC` or `before_final_commit` error) -> prior object & recorded parts intact, unreferenced output removed, upload returns to `Active`, both retry and abort succeed after fault clears.
    - Failed rollback write (`on_rollback_write` error after pre-commit failure) -> recorded parts remain intact; after fault clears, subsequent `complete_multipart_upload` reconciles stranded `Completing` and completes, and in a separate case `abort_multipart_upload` reconciles `Completing -> Aborted` and queues parts for GC.
    - Uncertain commit (`after_final_commit_uncertain` returning error AFTER real `redb.commit()` committed `Completed`) -> reconciliation observes `Completed`, preserves committed blob (never unlinks it), publishes `ObjectMeta` to `DashMap`, and `get_pinned` + read returns exact assembled bytes.
    - Unreadable `redb` during uncertain-commit reconciliation (`on_reconcile_read` error) -> skips rollback and blob unlink so subsequent retry/abort after recovery resolves authoritative `redb` state.

### Verification Commands
All Cargo/`mise` commands for this plan MUST set:
`CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-storage" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-storage/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-storage"`

1. `CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-storage" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-storage/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-storage" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p soko-storage` -> exits `0`, all storage & fault-injection tests pass.
2. `CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-storage" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-storage/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-storage" mise exec -- cargo clippy -p soko-storage --all-targets -- -D warnings` -> exits `0` with zero warnings.
3. `CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-storage" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-storage/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-storage" mise exec -- cargo fmt -p soko-storage -- --check` -> exits `0`.

## Amendment 2026-12-02 (blocked-wave-scope-or-contract, round 1)

- **Blocker addressed**: Authorized isolated generated build and sccache output locations for Wave 2 parallel execution without clashing with sibling `phase1-s3-core` or `target/riela-runs`.
- **Decision**: Authorized per-plan `artifactRoots` (and matching `writePaths`) at `target/plans/phase1-storage` and `.mise/cache/sccache-plans/phase1-storage`, and pinned `CARGO_TARGET_DIR`, `CARGO_BUILD_BUILD_DIR`, and `SCCACHE_DIR` on all verification commands.

---

## Module Status

| Module | File Path | Status | Tests |
|--------|-----------|--------|-------|
| Config & errors | `crates/soko-storage/src/config.rs` | IMPLEMENTED | `storage_core.rs` |
| Metadata & redb schema | `crates/soko-storage/src/meta.rs` | IMPLEMENTED | `storage_core.rs` |
| PlatformIo | `crates/soko-storage/src/platform.rs` | IMPLEMENTED | `multipart_and_recovery.rs` |
| Pinned DirFDs & FdProvider | `crates/soko-storage/src/fd.rs` | IMPLEMENTED | `storage_core.rs` |
| Reader leases | `crates/soko-storage/src/lease.rs` | IMPLEMENTED | `storage_core.rs` |
| Read/write blob ops | `crates/soko-storage/src/io_ops.rs` | IMPLEMENTED | `storage_core.rs` |
| Multipart state machine | `crates/soko-storage/src/multipart.rs` | IMPLEMENTED | `multipart_and_recovery.rs` |
| Engine, recovery, GC, verify | `crates/soko-storage/src/engine.rs`, `crates/soko-storage/src/lib.rs` | IMPLEMENTED | `storage_core.rs`, `multipart_and_recovery.rs` |

---

## Completion Criteria
- [x] All modules implemented under 1000 lines each.
- [x] `DESIGN-001`, `DESIGN-002`, `DESIGN-006`, and `StorageEngine.lean` boundary invariants verified by automated tests.
- [x] `packed_threshold_bytes > 0` rejected cleanly while `ObjectLocation::Packed`, `FdProvider`, and `PlatformIo::copy_file_seam` seams remain intact.
- [x] `cargo nextest run -p soko-storage` and `cargo clippy -p soko-storage --all-targets -- -D warnings` pass.
- [x] Progress log updated.

---

## Progress Log

### Session: 2026-12-02
**Tasks Completed**: Plan created
**Tasks In Progress**: None
**Blockers**: None
**Notes**: Ready for Wave 2 parallel execution alongside `phase1-s3-core`.

### Session: 2026-12-02 (implementation)
**Tasks Completed**: Storage engine, multipart recovery and durability, reader leases, platform I/O, GC, and regression tests.
**Verification**: Package nextest passed 24 tests; package Clippy and formatting checks passed. Logs: `tmp/phase1-core-read-optimized-mvp-20261202-1/phase1-storage/checker-v3-{nextest,clippy,fmt}.log`.
**Tasks In Progress**: Formal integrity and adversarial review remain pending.
**Blockers**: None identified.

### Session: 2026-12-02 (test-integrity revisions)
**Tasks Completed**: Strengthened lease reclamation, multipart rollback and reconciliation, restart abort, and bucket deletion assertions (STORAGE-TI-001 through STORAGE-TI-005).
**Verification**: Package nextest passed 24 tests (one reported leaky); Clippy and formatting checks passed. Logs: `tmp/phase1-core-read-optimized-mvp-20261202-1/phase1-storage/revision-ti-{nextest,clippy,fmt}.log`.
**Tasks In Progress**: Independent review of revisions.

### Session: 2026-12-02 (adversarial revisions)
**Tasks Completed**: Fixed uncertain multipart commit index reconciliation and pre-commit transaction rollback (STORAGE-ADV-001 and STORAGE-ADV-002), with real-redb fault regression tests.
**Verification**: Package nextest passed 27 tests; package Clippy and formatting checks passed. Logs: `tmp/phase1-core-read-optimized-mvp-20261202-1/phase1-storage/adv-v2-{nextest,clippy,fmt}.log`.
**Tasks In Progress**: Independent review of revisions.

## Related Plans
- **Depends On**: `impl-plans/completed/phase1-workspace-foundation.md`
- **Next**: `impl-plans/completed/phase1-server.md`
