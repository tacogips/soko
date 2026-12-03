# Audit Plan 3: `soko-storage` Lock-Free Reads, Bucket-Instance Isolation, PlatformIo & `io_uring` Soundness

**Plan ID**: `audit-plan-3-storage-hardening`
**Wave**: 2 (Depends on `audit-plan-0-deps-foundation`; runs in parallel with `audit-plan-2-s3-core-hardening`)
**Status**: Ready
**Design Reference**: `design-docs/specs/design-storage-engine.md`, `design-docs/specs/architecture.md#metadata-engine-soko-storage`
**Created**: 2026-12-03
**Last Updated**: 2026-12-03

---

## Intent and Repository Context

Fix all audited correctness, concurrency, durability, and unsafe-code soundness defects in `crates/soko-storage/`, including:
1. RAM `buckets` cache, publication-mutex-free steady-state `get_pinned`, `BucketReadSnapshot` (`get_pinned_with_bucket`) for authorize-before-absence bucket-instance isolation (`DESIGN-001`), diff-based `ensure_index_consistent`, and blob-only `LeaseTable::mark_pending`.
2. Unconditional commit-time live source & destination `bucket_id` validation across both packed and blob derivative publication — including vacant destination keys (`DESIGN-001`).
3. `PlatformIo` `EINTR` retry loops, strictly advisory cold/maintenance cache hints, clone `ENOENT -> CorruptedObject`, compaction Linux `DONTNEED` + non-`NotFound` error preservation, and multipart `copy_file_seam` + `expected_len` + bounded `upload_locks` cleanup.
4. `io_uring` soundness (`DESIGN-003`): exclusive process-wide admission state (`PROCESS_IO_URING_STATE: Available | Active | Retired` + RAII `ProcessIoUringLease`), per-batch `<= sq_capacity` admission cap routing oversized batches to `PreadBackend`, unconditional whole-batch retention on unwind/panic or stray-CQE error, and strict park-before-replenish via two-phase `BufferLease::detach_without_replenish` -> park in `RETIRED_URING_SINK` -> `BufferPoolReplenishToken::replenish()` + `FdProvider` replenishment.

### Non-Goals
- Do **not** modify `Cargo.toml`, `Cargo.lock`, or `crates/soko-storage/Cargo.toml` (all manifests are read-only after Plan 0).
- Do **not** touch `crates/soko-s3-core/`, `crates/soko-server/`, `crates/soko-client/`, `verification/*.lean`, or `design-docs/`.
- Do **not** break existing signatures of `put_packed`, `publish_blob_with_derived`, or `FdProvider::open_with_permit` called by existing tests; add new destination-instance-checked methods additively.
- Do **not** grow `crates/soko-storage/tests/packed_and_compaction.rs` (currently 987 lines) or `crates/soko-storage/tests/read_backend.rs` (currently 980 lines): only make the minimal compatibility updates authorized in this plan (including Amendment 2026-12-03 round 1 for `compaction_skips_concurrent_overwrite_and_accounts_dead_copy` in `packed_and_compaction.rs`), keeping both files strictly `< 1000` lines and placing all new regression tests in `audit_storage_regressions.rs` and `audit_read_backend_soundness.rs`.

---

## Ownership & Worker Hygiene

- **Exclusive `writePaths`**:
  - `crates/soko-storage/src/compaction.rs`
  - `crates/soko-storage/src/config.rs`
  - `crates/soko-storage/src/engine.rs`
  - `crates/soko-storage/src/fd.rs`
  - `crates/soko-storage/src/io_ops.rs`
  - `crates/soko-storage/src/lease.rs`
  - `crates/soko-storage/src/lib.rs`
  - `crates/soko-storage/src/multipart.rs`
  - `crates/soko-storage/src/operations.rs`
  - `crates/soko-storage/src/packed.rs`
  - `crates/soko-storage/src/platform.rs`
  - `crates/soko-storage/src/read_backend.rs`
  - `crates/soko-storage/src/read_backend_slot.rs`
  - `crates/soko-storage/src/read_ops.rs`
  - `crates/soko-storage/tests/packed_and_compaction.rs`
  - `crates/soko-storage/tests/read_backend.rs`
  - `crates/soko-storage/tests/audit_storage_regressions.rs`
  - `crates/soko-storage/tests/audit_read_backend_soundness.rs`
  - `impl-plans/active/audit-plan-3-storage-hardening.md`
- **`sharedPaths`**: `[]`
- **`artifactRoots`**: `[]`
- Re-read each owned file before editing; run Cargo with `--locked` and external `CARGO_TARGET_DIR`/`CARGO_BUILD_BUILD_DIR`/`RUSTC_WRAPPER=`; keep every `.rs` file strictly `< 1000` lines; update only this plan's progress log.

---

## Target Files and Exact Contracts

### 1. Config Validation & New Error/Snapshot Types (`config.rs`, `lib.rs`, `engine.rs`)
- `crates/soko-storage/src/config.rs`:
  - Add `#[error("bucket instance changed concurrently")] BucketInstanceChanged` to `StorageError` (mapped to `503 SlowDown` in Plan 4).
  - Validate `buffer_pool_chunks >= 1` and `stream_chunk_size >= 1` during `StorageEngine::open_with_hooks` (failing with `StorageError::InvalidConfig`).
- `crates/soko-storage/src/engine.rs` & `lib.rs`:
  - Export exact snapshot contract consumed by Plan 4 (`soko-server`):
```rust
#[derive(Debug)]
pub enum BucketReadSnapshot {
    MissingBucket,
    Present {
        bucket: BucketMeta,
        object: Option<PinnedObject>,
    },
}

impl StorageEngine {
    pub fn get_pinned_with_bucket(
        &self,
        bucket: &str,
        key: &str,
    ) -> Result<BucketReadSnapshot, StorageError>
}
```
  - Add `buckets: DashMap<String, BucketMeta>` to `StorageEngine`, populated at startup (after legacy zero-ID backfill) and kept consistent under `publication` on `create_bucket`, `delete_bucket`, `ensure_bucket_id`, and `ensure_index_consistent`.
  - Fast-path `ensure_bucket_id`: check RAM `buckets` cache (or read txn) for an already-assigned non-zero `bucket_id` before opening a `redb` write transaction.
  - Lock-free steady-state `get_pinned` (`index_dirty == false`): verify bucket existence in RAM `buckets` cache, look up `(bucket, key)` in `self.index`, and call `self.leases.pin(Arc::clone(guard.value()))` **while holding the `DashMap` shard read guard** — with zero `publication` mutex acquisition and zero `redb` read txn. Fall back to `ensure_index_consistent()` under `publication` only when `index_dirty == true`.
  - `get_pinned_with_bucket(bucket, key)` (lock-free bounded retry loop, e.g. 8 retries):
    1. If `index_dirty == true`, reconcile first under `publication`.
    2. Read `b_before` from RAM `buckets` cache; if absent, return `Ok(BucketReadSnapshot::MissingBucket)` (do **not** return `Err(NoSuchBucket)`). Verify `b_before.bucket_id != [0u8; 16]` (falling back to `ensure_bucket_id` if zero).
    3. Pin `object = self.index.get(&(bucket, key)).map(|g| self.leases.pin(Arc::clone(g.value())))` while holding shard read guard.
    4. Re-read `b_after` from RAM `buckets`: if absent (including during retry!), drop `object` and return `Ok(BucketReadSnapshot::MissingBucket)`.
    5. If `b_after.bucket_id == b_before.bucket_id && b_after.public_read == b_before.public_read`, return `Ok(BucketReadSnapshot::Present { bucket: b_before, object })`.
    6. Otherwise drop `object` and retry; if retry budget exhausts, return `Err(StorageError::BucketInstanceChanged)`.
  - `ensure_index_consistent()` (`engine.rs`): reconcile both `BUCKETS` and `OBJECTS` from authoritative `redb` via diff-based `retain` + `insert` (**never** `self.index.clear()`), comparing **`(generation, location)`** (not `generation` alone) and calling `self.leases.mark_pending` **only** for superseded `ObjectLocation::Blob` entries.

### 2. Commit-Time Derivative Live-Instance Validation & Storage Hygiene (`engine.rs`, `packed.rs`, `operations.rs`, `lease.rs`)
- **Commit-time derivative validation (`DESIGN-001`)**:
  - Update `check_derived_destination` (`engine.rs:598`) to run inside the open `redb` write transaction (`txn: &redb::WriteTransaction`) and validate **unconditionally whenever `source: Some(src)` is present — including when `previous == None` (vacant destination key)**:
    1. Reject `src.src_bucket_id == [0u8; 16]` with `StorageError::PreconditionFailed`.
    2. Open `meta::BUCKETS` in `txn` and require live `BUCKETS[src.src_bucket]` to exist with `live_src.bucket_id == src.src_bucket_id` (else `StorageError::PreconditionFailed`).
    3. When `expected_dst_bucket_id: Option<[u8; 16]>` is `Some(dst_id)`: reject `dst_id == [0u8; 16]` and require live `BUCKETS[dst_bucket]` in `txn` to exist with `live_dst.bucket_id == dst_id` (else `StorageError::PreconditionFailed`).
    4. If `previous == Some(prev)`: preserve existing ordinary-object collision protection (`prev.derived_source` must be `Some` for the same `(src_bucket, src_key)` with in-instance `prev.src_generation <= src.src_generation` or stale `prev.src_bucket_id`).
  - Keep existing `publish_blob_with_derived` and `put_packed` signatures backwards-compatible (passing `expected_dst_bucket_id = None` while still enforcing `src_bucket_id != [0u8; 16]` and live `src_bucket` match on vacant keys too!), and add additive methods consumed by Plan 4 (`derivatives.rs`):
```rust
impl StorageEngine {
    pub fn publish_blob_for_destination_instance<F>(
        &self,
        bucket: &str,
        key: &str,
        staged: StagedBlob,
        content_type: String,
        user_meta: BTreeMap<String, String>,
        derived_source: DerivedSource,
        expected_dst_bucket_id: [u8; 16],
        precondition: F,
    ) -> Result<ObjectMeta, StorageError>
    where F: FnOnce(Option<&ObjectMeta>) -> Result<(), StorageError>

    pub fn put_packed_for_destination_instance<F>(
        &self,
        bucket: &str,
        key: &str,
        payload: &[u8],
        content_type: String,
        user_meta: BTreeMap<String, String>,
        derived_source: DerivedSource,
        expected_dst_bucket_id: [u8; 16],
        precondition: F,
    ) -> Result<ObjectMeta, StorageError>
    where F: FnOnce(Option<&ObjectMeta>) -> Result<(), StorageError>
}
```
  - In `put_packed` / `put_packed_for_destination_instance` (`packed.rs:227`): run the live source/destination instance + collision check **before** appending packed bytes to the active segment file.
  - In `publish_blob` / `publish_blob_with_derived` / `publish_blob_for_destination_instance` / `copy_object`: if any check fails before `redb` commit, immediately unlink the unreferenced staged blob from `objects/<h0>/`.
- **Blob-Only `LeaseTable::mark_pending`**: Audit every `self.leases.mark_pending(...)` call in `engine.rs`, `operations.rs`, `packed.rs`, `multipart.rs` so single-object overwrites/deletes call `mark_pending` ONLY when `matches!(old.location, ObjectLocation::Blob { .. })` (never marking active/sealed `FileKey::Segment` pending on single-object overwrite/delete; segments are marked pending solely when transitioning to `SegmentState::Retired` in `compaction.rs`).
- **`delete_bucket` & `list_objects_v2_filtered` B-Tree Range Scans (`operations.rs:10, :164`)**:
  - `delete_bucket`: check bucket emptiness using `objects.range((bucket, "")..)` stopping on first entry with `entry_bucket == bucket` (no full-table scan).
  - `list_objects_v2_filtered`: replace full-table `table.iter()` (`operations.rs:164`) with `table.range((bucket, opts.prefix.as_str())..)` stopping immediately as soon as `entry_bucket != bucket || !name.starts_with(&opts.prefix)`, preserving pre-grouping cross-bucket derivative visibility filtering, delimiter grouping (`CommonPrefixes`), `start_after`, `continuation_token`, and `max_keys` clamping.

### 3. `PlatformIo`, `compaction.rs`, `multipart.rs`, `read_ops.rs`
- `platform.rs`, `packed.rs`, `engine.rs`, `io_ops.rs`: retry `io::ErrorKind::Interrupted` (`EINTR`) in `pwrite_all`, Linux `copy_file_range`, `copy_file_seam`, `pread_exact`, `read_slice_single_block`, and `read_slice_chunk`.
- Advisory cold hints: in `platform.rs` / `io_ops.rs` / `compaction.rs`, make `post_sync_cold_hint` (`POSIX_FADV_DONTNEED` on Linux) and `F_NOCACHE` on macOS strictly best-effort (log at `trace`, never propagate as fatal errors).
- `operations.rs` (`copy_object_with_permit`): when `clone_file_into_tmp` fails with `io::ErrorKind::NotFound`, return `StorageError::CorruptedObject` (matching streaming path).
- `compaction.rs`:
  - Apply best-effort `post_sync_cold_hint` on Linux after reading source segments and after syncing replacement segments; map ONLY `io::ErrorKind::NotFound` on source segment open to `StorageError::CorruptedObject` (preserve `StorageError::Io` for `EIO`/`EMFILE`).
  - **Omit & Unlink Unused Replacement Segment When `live_bytes == 0` (`compaction.rs:333-340`)**: when every copied candidate was concurrently overwritten or deleted so `live_bytes == 0` at commit time, omit inserting `replacement_id` into `meta::SEGMENTS`, mark only `source_id` as `SegmentState::Retired` (`live_bytes = 0`) and pending in `LeaseTable`, unlink the unused replacement segment file after commit (`unlinkat(segments_dir_fd, ...)`), and report `bytes_reclaimed = source_meta.committed_len`.
- `multipart.rs`:
  - Compute known `total_size` via `checked_add`, pass `expected_len = Some(total_size)` when opening the assembled staging blob (enabling preallocation and `cold_write_threshold`), and concatenate part files via `PlatformIo::copy_file_seam` (avoiding redundant MD5/SHA-256 re-hashing of assembled bytes; preserve part-MD5 multipart ETag).
  - Prune `upload_locks` entries after `Complete`, `Abort`, or `NoSuchUpload` once no other caller holds a strong reference (`Arc::strong_count` check under map lock / `remove_if`) so `upload_locks` stays bounded.

### 4. Two-Phase `BufferLease` Detach & `io_uring` Process Admission + Park-Before-Replenish (`fd.rs`, `read_backend.rs`)
- `crates/soko-storage/src/fd.rs`:
  - Add `pub struct BufferPoolReplenishToken { pool: Arc<PoolState> }` with `pub fn replenish(self)` (allocates fresh `BytesMut::with_capacity(chunk_size)`, pushes into `PoolState.buffers`, calls `changed.notify_one()`).
  - Add `pub fn detach_without_replenish(mut self) -> (bytes::BytesMut, BufferPoolReplenishToken)` on `BufferLease` performing **zero** allocation, **zero** pool mutation, and **zero** `notify_one()`.
  - Keep existing `detach_and_replenish` implemented as `{ let (buf, tok) = self.detach_without_replenish(); tok.replenish(); buf }` for existing unit tests, and **forbid** calling it during ring-retirement ownership transfer.
- `crates/soko-storage/src/read_backend.rs` & `crates/soko-storage/src/read_backend_slot.rs` (declare `mod read_backend_slot;` in `crates/soko-storage/src/lib.rs` to house `ProcessSlot`, `ProcessIoUringLease`, `RETIRED_URING_SINK`, and park-before-replenish retention helpers so `read_backend.rs` stays comfortably `< 1000` lines):
  - **Exclusive Process-Wide Admission Slot & Pinned Constructor Contract (`DESIGN-003`)**:
    - Model `pub struct ProcessSlot` backed by `AtomicU8` (`Available = 0`, `Active = 1`, `Retired = 2`) with a process-global static `PROCESS_IO_URING_STATE: ProcessSlot` (and `ProcessSlot::new()` for isolated test slots).
    - Pin the exact constructor and probe contracts so `ProcessIoUringLease` is ALWAYS acquired via `compare_exchange(Available -> Active)` **before** any `RingDriver` construction or probing on EVERY construction path:
```rust
impl<R: RingDriver> ManagedRingBackend<R> {
    pub fn try_new<F>(
        create_driver: F,
        fallback: Arc<PreadBackend>,
        fd_provider: Arc<FdProvider>,
    ) -> Result<Self, StorageError>
    where
        F: FnOnce() -> io::Result<R>;

    pub fn try_new_with_slot<F>(
        slot: Arc<ProcessSlot>,
        create_driver: F,
        fallback: Arc<PreadBackend>,
        fd_provider: Arc<FdProvider>,
    ) -> Result<Self, StorageError>
    where
        F: FnOnce() -> io::Result<R>;
}
```
      Plus `probe_and_select_backend_with_slot(..., slot: Arc<ProcessSlot>)` for isolated test slots while `probe_and_select_backend(...)` delegates using global `PROCESS_IO_URING_STATE`. If `slot` is `Active` or `Retired`, return unavailable immediately (`Auto -> Pread` with warning; `IoUring -> StorageError::UnsupportedIoEngine`) without invoking `create_driver`.
    - Clean closure (`ProcessIoUringLease::drop` when not retired) transitions `Active -> Available`. Unsettled retirement permanently transitions `Active -> Retired` (disarming `ProcessIoUringLease::drop`).
  - **Minimal Legacy Test Compatibility Updates (`crates/soko-storage/tests/read_backend.rs`, kept strictly `< 1000` lines, at or below current 980 lines)**:
    - (a) `portable_startup_probe_selection_and_retirement` (lines 514–606): drop `selected` before testing retirement and pass fresh per-case `Arc::new(ProcessSlot::new())` instances via `probe_and_select_backend_with_slot` so each sub-case respects the one-time `Active -> Retired` invariant and verifies the updated `RETIRED_URING_SINK` retention count.
    - (b) `managed_ring_premature_eof_drains_peer_and_reuses_healthy_ring` (lines 682–725): use a batch within `sq_capacity` (e.g., 2 slices `&[(0, 4), (4, 4)]` on `sq_capacity = 2` with `FirstCqeResultHoldRest { first_res: 0 }` draining peer slot 1, or `sq_capacity = 3` with partial push/submit) so it verifies premature-EOF peer draining without triggering the `> sq_capacity` `PreadBackend` bypass.
    - (c) Update the 5 `ManagedRingBackend::new` call sites (lines 660, 703, 752, 844, 945) to `ManagedRingBackend::try_new_with_slot(Arc::new(ProcessSlot::new()), || Ok(driver), ...)` (keeping all new soundness tests in `crates/soko-storage/tests/audit_read_backend_soundness.rs`).
  - **Per-Batch SQ-Depth Cap**: In `ManagedRingBackend::read_batch`, check `batch.slices.is_empty() || batch.slices.len() > sq_capacity` **before** exposing any pointer or calling any `RingDriver` method; route oversized batches cleanly through `self.fallback.read_batch(batch)` (`PreadBackend`).
  - **Whole-Batch Unwind Guard & Stray-CQE Attribution**:
    - Wrap `execute_on_ring` in an RAII drop guard owning `(slots, fd, location_pin)` + `&mut RingSlot<R>` + `&ProcessIoUringLease` (disarmed ONLY after proven settlement `sq.len() == 0 && in_flight_count == 0 && cq.is_empty()` with verified attribution).
    - Any unwind while armed is unconditionally `untrustworthy = true`.
    - Any `submit_and_wait` non-`EINTR` error when `queued_fifo.is_empty() && in_flight_count == 0 && !ring.cq_is_empty()` is classified `untrustworthy = true`.
  - **Strict Park-Before-Replenish Sequence**:
    1. Transition `RingSlot` -> `Retired` and permanently transition `ProcessSlot` `Active -> Retired` (disarming `ProcessIoUringLease`).
    2. For every unsettled/admitted `OwnedReadBuf::BufferLease`, call `detach_without_replenish()` (collecting original `BytesMut` for parking and `BufferPoolReplenishToken` for step 4 — zero allocation/notify yet!).
    3. Park ALL original keepalives (`Vec<u8>`, intact `ReservedSlice`, detached original `BytesMut`s, `OwnedReadFd`, `location_pin`, and retired ring handle) directly into static `RETIRED_URING_SINK` (completing sink insertion and releasing sink lock; `RetiredRetention::drop` also migrates to `RETIRED_URING_SINK` if transiently held).
    4. Strictly **after** step 3 completes: execute every collected `BufferPoolReplenishToken::replenish()`, call `fd_provider.invalidate(&file_key)`, and call one-shot `fd_provider.replenish_retired_read_permit()`.

---

## Key Pitfalls & Constraints

- **Never Call `detach_and_replenish` During Retirement Ownership Transfer**: Step 3 (`RETIRED_URING_SINK` insertion) MUST complete before ANY replacement allocation or `notify_one()`.
- **Line-Count Limit**: `engine.rs` is currently `827` lines and `read_backend.rs` is `796` lines; keep every `.rs` file strictly `< 1000` lines (split helper submodules if either approaches `950` lines).
- **Platform Compatibility**: Keep all `io_uring` real-ring code behind `#[cfg(all(target_os = "linux", feature = "io-uring"))]`; macOS builds must compile with zero warnings and zero Linux-only dependencies.

---

## Required Test Cases

### `crates/soko-storage/tests/audit_storage_regressions.rs`
- `get_pinned_with_bucket`: missing bucket -> `Ok(BucketReadSnapshot::MissingBucket)` (not `Err(NoSuchBucket)`); present bucket -> `Present { bucket, object }` with consistent `bucket_id` and `public_read`; concurrent delete+recreate across pin retries and never mixes instance A's `public_read` with instance B's object.
- `publish_blob_for_destination_instance` and `put_packed_for_destination_instance` on a **vacant** destination key: stale `src_bucket_id` (after deleting/recreating source bucket) -> `Err(StorageError::PreconditionFailed)`, destination remains empty, no orphan blob left on disk; stale `expected_dst_bucket_id` (after deleting/recreating destination bucket) -> `Err(StorageError::PreconditionFailed)`, destination remains empty, no orphan blob left on disk; zero `src_bucket_id` or zero `expected_dst_bucket_id` -> `Err(StorageError::PreconditionFailed)`.
- `ensure_index_consistent`: same-generation physical relocation reconciles `DashMap` location without clearing live entries (`retain` + `insert`) and never marks active/sealed `FileKey::Segment` pending in `LeaseTable`.
- `EINTR`-injecting mock `PlatformIo` on `pwrite_all`, `copy_file_seam`, `pread` -> succeeds transparently; failing `post_sync_cold_hint` -> write and compaction still succeed.
- `compaction` non-`NotFound` (`EIO`) source open error -> returns `StorageError::Io` (not `CorruptedObject`); concurrent overwrite/delete of all candidates (`live_bytes == 0` at commit) -> omits `replacement_id` from `SEGMENTS`, marks `source_id` `Retired`, unlinks unused replacement segment file, and reports `bytes_reclaimed == source_meta.committed_len`.
- `list_objects_v2_filtered`: B-tree range scan starting at `(bucket, prefix)` returns exact prefix-matched keys across multi-bucket stores without scanning unrelated buckets/prefixes while preserving pre-grouping derivative visibility filtering, delimiters, `start_after`, `continuation_token`, and `max_keys`.
- `multipart`: completed/aborted uploads prune `upload_locks` entries cleanly; `copy_file_seam` + `expected_len` invoked on assembly.

### `crates/soko-storage/tests/audit_read_backend_soundness.rs`
- **Concurrent construction**: pause creation #1 after acquiring `ProcessIoUringLease` (before probe completes), start creation #2 -> at most one creation reaches driver (`Auto -> Pread`, `IoUring -> UnsupportedIoEngine`); clean closure of #1 returns slot to `Available` and permits creation #3; unsettled retirement permanently sets `Retired` and blocks creation #4 even after #3 is dropped.
- **Park-before-replenishment**: observable hook/waiter proves original `BytesMut`, `Vec`, `ReservedSlice`, `OwnedReadFd`, and `location_pin` are already parked in `RETIRED_URING_SINK` **before** any replacement buffer allocation, `BufferPool` notify, or `FdProvider` permit replenishment runs.
- **Panic-after-pointer-accept before `Queued`**: mock `RingDriver::push_read` panics after recording pointer and before `execute_on_ring` transitions `Pending -> Queued` -> entire admitted batch (including `Pending` slots) is parked in `RETIRED_URING_SINK` with zero early drop, and fallback `PreadBackend` serves subsequent reads.
- **Oversized batch (`slices.len() > sq_capacity`)**: 3-slice batch on a 2-slot mock ring -> zero pointers submitted to driver, completes via `PreadBackend`.
- **Stray-CQE on `submit_and_wait` error** (`queued_fifo.is_empty() && in_flight == 0 && !cq_is_empty()`) -> classified `untrustworthy = true`, whole batch parked.
- **Minimum-budget live fallback** (`fd_cache_size = 0, max_concurrent_reads = 1, buffer_pool_chunks = 1`): waiters wake after park-then-replenish and subsequent uncached reads of different objects succeed via `PreadBackend`.

---

## Verification Commands

```bash
CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-audit-plan-3 CARGO_BUILD_BUILD_DIR=/tmp/soko-audit-plan-3 RUSTC_WRAPPER= NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run --locked -p soko-storage
CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-audit-plan-3 CARGO_BUILD_BUILD_DIR=/tmp/soko-audit-plan-3 RUSTC_WRAPPER= cargo clippy --locked -p soko-storage --all-targets -- -D warnings
CARGO_TERM_QUIET=true mise exec -- rustfmt --edition 2024 --check crates/soko-storage/src/*.rs crates/soko-storage/tests/packed_and_compaction.rs crates/soko-storage/tests/read_backend.rs crates/soko-storage/tests/audit_storage_regressions.rs crates/soko-storage/tests/audit_read_backend_soundness.rs
test "$(wc -l < crates/soko-storage/tests/packed_and_compaction.rs)" -lt 1000
test "$(wc -l < crates/soko-storage/tests/read_backend.rs)" -lt 1000
```
On Linux hosts supporting `io_uring`, additionally run:
```bash
CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-audit-plan-3 CARGO_BUILD_BUILD_DIR=/tmp/soko-audit-plan-3 RUSTC_WRAPPER= NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run --locked -p soko-storage --features io-uring
```

---

## Completion Criteria

- [x] Lock-free `get_pinned`, `BucketReadSnapshot` (`get_pinned_with_bucket`), RAM `buckets` cache, and diff-based `ensure_index_consistent` implemented
- [x] Unconditional commit-time live source & destination `bucket_id` validation implemented on both packed and blob derivative publication paths (including vacant destination keys)
- [x] `PlatformIo` `EINTR`, advisory cold hints, compaction, and multipart fixes implemented
- [x] Exclusive `ProcessIoUringLease` admission, per-batch `<= sq_capacity` cap, whole-batch unwind guard, stray-CQE attribution, and strict park-before-replenish implemented
- [x] All regression tests in `audit_storage_regressions.rs` and `audit_read_backend_soundness.rs` plus existing `soko-storage` tests pass (`0` failed, `0` skipped)
- [x] `cargo clippy --locked -p soko-storage --all-targets -- -D warnings` exits `0`
- [x] Every file under `crates/soko-storage/` is strictly `< 1000` lines and passes `rustfmt --edition 2024 --check`

---

## Amendment 2026-12-03 (blocked-wave-scope-or-contract, round 1)

- **Blocker Resolved**: Existing integration test `compaction_skips_concurrent_overwrite_and_accounts_dead_copy` in `crates/soko-storage/tests/packed_and_compaction.rs:634` asserted that compaction commits a zero-live replacement segment (`(committed_len: 44, live_bytes: 0)`) and requires a second compaction pass to remove it, directly conflicting with this plan's accepted contract (`compaction.rs`: omit inserting `replacement_id` into `meta::SEGMENTS` and unlink the unused replacement segment file immediately when `live_bytes == 0` at commit time). `packed_and_compaction.rs` was outside this plan's original `writePaths`.
- **Decision & Contract**:
  1. Authorize exact extra repository path `crates/soko-storage/tests/packed_and_compaction.rs` (currently 987 lines; owned by no other plan across Waves 2–4) in this plan's `writePaths`.
  2. Scope edits in `crates/soko-storage/tests/packed_and_compaction.rs` strictly to updating `compaction_skips_concurrent_overwrite_and_accounts_dead_copy` (lines 621–651) for the accepted `live_bytes == 0` omission/unlink behavior: assert `report.objects_relocated == 0`, `report.bytes_reclaimed > 0`, `segments.get(2).unwrap().is_none()`, `!dir.path().join("segments/seg-00000002.dat").exists()`, and that reopening the engine still reads the concurrently overwritten `"new"` payload cleanly with no zero-live replacement segment in `meta::SEGMENTS` (removing the obsolete second-pass cleanup assertion). Keep `packed_and_compaction.rs` strictly `< 1000` lines (at or below 987 lines) and keep all new regression tests in `audit_storage_regressions.rs` and `audit_read_backend_soundness.rs`.
  3. On re-dispatch, also finish the remaining items logged from the interrupted attempt before completing: fix the outdated constructor call at `crates/soko-storage/tests/read_backend.rs:838`, resolve the three clippy `-D warnings` diagnostics, format `crates/soko-storage/tests/audit_read_backend_soundness.rs`, add the deterministic park-before-notify and minimum-budget waiter regression tests in `crates/soko-storage/tests/audit_read_backend_soundness.rs`, and pass all verification commands (`nextest`, `clippy -D warnings`, `rustfmt --check`, and `< 1000` line checks for both `packed_and_compaction.rs` and `read_backend.rs`).

## Progress Log

### Session: 2026-12-03
- **Status**: Planned (ready for Wave 2 execution after Plan 0).

### Session: 2026-12-03 (implementation attempt)
- **Status**: In progress; acceptance criteria remain unchecked.
- Implemented partial bucket snapshot, derivative validation, compaction, multipart, platform I/O, and ring admission/retention changes with initial regression coverage. Changes require integration and soundness review.
- Blocked by `crates/soko-storage/tests/packed_and_compaction.rs`, outside this plan's write paths: `compaction_skips_concurrent_overwrite_and_accounts_dead_copy` expects the zero-live replacement segment that this plan requires omitting. Amend ownership and update that test before the full suite can pass.
- Current nextest build fails at `tests/read_backend.rs:838` due to outdated constructor arguments; clippy reports three warnings as errors; rustfmt check fails on the new ring test. Logs are under `tmp/full-spec-impl-lean-audit-20261203-1/audit-plan-3-storage-hardening/`.
- Deterministic park-before-notify and minimum-budget waiter regression coverage remains outstanding. Complete implementation and rerun all plan gates after scope is amended.

### Session: 2026-12-03 (amended scope continuation)
- **Status**: In progress; implementation and regression coverage remain incomplete.
- Updated the authorized zero-live compaction fixture, corrected the ring constructor arguments, fixed lint and formatting, and required an empty submission queue before declaring a ring batch settled.
- The earlier compaction regression fixtures selected no eligible segment; introduced dead records so they exercise the intended paths. The initial rerun failed before those corrections; see `attempt2/nextest-after.log` and `attempt2/clippy-after.log` under this plan's evidence directory.
- Required deterministic park-before-notification and minimum-budget waiter tests, and additional storage edge-case regressions, remain outstanding. Formal review and integration are downstream.
- Final-source macOS verification: storage nextest passed 100/100 with zero skipped, clippy passed, rustfmt passed, and all storage Rust files are under 1000 lines. Evidence is in `attempt2/nextest-final3.log`, `attempt2/clippy-final3.log`, `attempt2/rustfmt-final3.log`, and `attempt2/all-lines.log` under this plan's evidence directory.
- The ring retirement fixture now asserts permanent retention after backend drop. Remaining coverage includes strict sink-before-notification ordering, minimum-budget waiter ordering, same-generation index relocation, injected EINTR, filtered-list pagination/grouping, and upload-lock pruning; do not mark the plan complete until these are verified.

### Session: 2026-12-03 (regression continuation)
- Added same-generation redb relocation and upload-lock pruning unit tests in `src/multipart.rs`, plus injected EINTR and filtered-list pagination/grouping tests in `tests/audit_storage_regressions.rs`.
- Added a minimum-budget retirement test in `tests/audit_read_backend_soundness.rs`: both FD and pool waiters observe the parked sink, retained FD, location pin, and reservation; fallback reads a different object.
- The waiter assertions do not independently observe the original `Vec` or prove allocation itself happened after parking, so the full strict park-before-allocation requirement still needs direct deterministic instrumentation. Completion remains in progress.
- The integrated run passed 105 tests and clippy; final-source gates and logs are recorded under this plan's `attempt3` evidence directory.

### Session: 2026-12-03 (retirement ordering completion)
- Added test-only sink inspection at the buffer allocation, buffer notification, and FD permit replenishment boundaries. The regression checks the identities of the original Vec, detached BytesMut, ReservedSlice, cached FD, and location pin in the parked retention at every boundary.
- Final macOS storage verification passed: 106 tests, zero skipped; clippy, rustfmt, and line-count checks passed. Complete logs are under `tmp/full-spec-impl-lean-audit-20261203-1/audit-plan-3-storage-hardening/attempt4/`.
- Implementation-phase criteria are complete. Formal review, integration and workflow finalization remain downstream; this plan remains active.

### Session: 2026-12-03 (test-integrity revisions)
- FINDING-TEST-001: the snapshot reader runs until the panic-safe writer completion signal; channel acknowledgements guarantee positive observations of both public and private live objects while preserving the bucket/object consistency assertion.
- FINDING-TEST-002: added synchronized startup probe selection coverage for active contention, clean release, and permanent retirement, with explicit engine, error, and driver-invocation assertions.
- Final-source macOS storage nextest passed 107 tests with zero skipped; clippy, rustfmt, and required file-length checks passed. Complete logs are in the plan evidence `attempt5/` directory. Independent test-integrity and adversarial rereview remain downstream.
