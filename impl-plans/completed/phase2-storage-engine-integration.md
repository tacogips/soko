# Phase 2: soko-storage Engine Integration (Packed Storage, Compaction, Recovery, Verify, Fast Copy, Filtered List)

**Plan ID**: `phase2-storage-engine-integration`
**Status**: In Progress
**Design Reference**: `design-docs/specs/design-storage-engine.md` (includes Step 3 findings `P2-FD-POOL-PROGRESS`, `P2-PACKED-RECOVERY-REFERENCES`, `P2-DERIVATIVE-LIST-VISIBILITY`)
**Created**: 2026-12-03
**Last Updated**: 2026-12-03
**Depends On**: `phase2-storage-fd-cache`, `phase2-storage-packed-core`

---

## Intent and Repository Context

Wire `moka` FD caching + off-pool `FdPermit` / `WriteMaintenancePool` admission, Packed Object Storage writes/reads/deletes, committed-reference-first startup recovery, online/offline compaction, non-mutating `verify_offline` (`redb::ReadOnlyDatabase`), fast same-FS `CopyObject` cloning, one-time legacy `bucket_id` backfill, atomic derivative destination precondition publication, and filtered `list_objects_v2` into `StorageEngine`.

### Non-Goals
- Do not modify `crates/soko-server/`, `crates/soko-client/`, or `crates/soko-s3-core/`.
- Keep every modified Rust file strictly under 1000 lines (keep packed/compaction heavy lifting in `packed.rs` and `compaction.rs`).
- Do not mutate `metadata.db` or any segment/blob file during `verify_offline`.

---

## Target Files and Exact Contracts

### 1. `crates/soko-storage/src/lease.rs`
- Add `pub fn clear_reclaimed(&self, key: FileKey)`: removes entry when `pending && readers == 0` so unlinked retired segment IDs and blobs do not leak memory in `LeaseTable`.

### 2. `crates/soko-storage/src/io_ops.rs`
- Remove temporary Phase 1 `Legacy(File, File)` compatibility shim from `StagedBlobWriter` so every writer exclusively shares `Arc<PinnedDirs>` (exact 1-FD footprint) and holds its `WriteMaintenancePermit` dropped strictly after `file`.

### 3. `crates/soko-storage/src/lib.rs`
- Re-export `CachedFd`, `FdPermit`, `WriteMaintenancePool`, `WriteMaintenancePermit`, `FileKey`, `OpenedReader`, `DerivedPublishPolicy`.

### 4. `crates/soko-storage/src/engine.rs` (imitate `StorageEngine` in `engine.rs:34-477`)
- State upgrades on `StorageEngine`:
  - Wrap `dirs: Arc<PinnedDirs>`.
  - Store `budget: FdBudget`, `fd_provider: FdProvider::with_cache(budget.fd_cache_size, budget.max_concurrent_reads)`, `write_maint_pool: WriteMaintenancePool::new(budget.max_write_maintenance_fds)`, `active_segment: Mutex<ActiveSegmentState>`.
  - Expose `pub fn max_connections(&self) -> usize`, `pub fn write_maintenance_pool(&self) -> &WriteMaintenancePool`, `pub fn fd_provider(&self) -> &FdProvider`, `pub fn fd_wait_timeout(&self) -> Duration`, `pub fn packed_threshold_bytes(&self) -> u64`.
- Startup (`StorageEngine::open_with_hooks`):
  - Remove `if config.packed_threshold_bytes > 0 { return Err(UnsupportedPhase1) }`.
  - Validate `config.segment_max_bytes > 0` and `config.compact_min_dead_ratio` in `(0.0, 1.0]` (`InvalidArgument`).
  - Calculate `FdBudget::calculate_phase2(limit, config.fd_cache_size, config.max_concurrent_reads, config.fd_reserve, config.max_write_maintenance_fds, config.derivatives_enabled)?`.
  - **Committed-Reference-First Packed Segment Recovery (`P2-PACKED-RECOVERY-REFERENCES`, strictly BEFORE `engine.run_gc()?`)**:
    - **Critical Ordering Fix**: Move `recover_segments` strictly **BEFORE** `engine.run_gc()?` inside `StorageEngine::open_with_hooks` (unlike Phase 1 `crates/soko-storage/src/engine.rs:132,145` which called `engine.run_gc()?` ahead of `recover_segments`). Running `run_gc()` first would unlink a `Retired` segment before preflight detects dangling/retired committed references!
    1. Run read-only preflight over ALL committed `OBJECTS` entries and `SEGMENTS` rows BEFORE any truncation or unlink: verify every `ObjectLocation::Packed { segment_id, offset, length }` references an existing non-`Retired` `SEGMENTS` row with `offset >= 40`, `length == meta.size`, and `offset.checked_add(length) <= Some(seg.committed_len)`; verify every non-retired `SEGMENTS` row has an existing `seg-<id:08>.dat` with `actual_len >= seg.committed_len`. On ANY mismatch, return `Err(StorageError::CorruptedObject)` leaving ALL segment files and `SEGMENTS` rows untouched!
    2. Only after preflight passes: truncate non-retired segments with `actual_len > committed_len` + `sync_file`; unlink `Retired` segments and unreferenced orphan `seg-*.dat` files via `unlinkat(segments_dir_fd, ...)` and remove `Retired` `SEGMENTS` rows; then invoke `engine.run_gc()?`.
  - **One-Time Legacy `bucket_id` Backfill**: in a single write transaction, assign `meta::new_bucket_id()?` to any `BUCKETS` row with `bucket_id == [0u8; 16]`, preserving `created_at`, `public_read`, and existing non-zero IDs. Also expose `pub fn ensure_bucket_id(&self, bucket: &str) -> Result<BucketMeta, StorageError>` (serialized under `publication` lock).
- Unified reader opening (`OpenedReader { pub cached_fd: Arc<CachedFd>, pub base_offset: u64, pub length: u64 }`) & off-pool admission (`P2-FD-POOL-PROGRESS`):
  - `pub fn try_open_reader_cached(&self, pinned: &PinnedObject) -> Option<OpenedReader>`: zero-wait cache hit via `fd_provider.get_cached(&FileKey::from(&pinned.meta.location))`.
  - `pub fn open_reader_with_permit(&self, pinned: &PinnedObject, permit: FdPermit) -> Result<OpenedReader, StorageError>`: handles BOTH `Blob` (`base_offset = 0`, `length = meta.size`) and `Packed { segment_id, offset, length }` (`base_offset = offset`, `length`, checking `length == meta.size`), mapping `NotFound` -> `CorruptedObject`.
  - `pub async fn open_reader_async(self: &Arc<Self>, pinned: &PinnedObject) -> Result<OpenedReader, StorageError>`: checks `try_open_reader_cached` first; on miss acquires `FdPermit` off-pool via `fd_provider.acquire_permit_async(self.fd_wait_timeout()).await?`, then clones `Arc<Self>` + `pinned.meta.location`/`size` and executes `open_reader_with_permit` on `tokio::task::spawn_blocking` (so `openat` never blocks HTTP async workers and `FdPermit` waits never block disk workers).
  - Preserve the exact 3-argument `pub fn read_slice_single_block(&self, pinned: &PinnedObject, offset: u64, len: u64) -> Result<Bytes, StorageError>` signature for existing sync tests (using non-blocking `try_open_reader_cached` / `try_acquire_permit` -> `SlowDown` if exhausted, never blocking a disk worker, translating logical `offset` via `base_offset.checked_add(offset)` bounded by `length`), AND add `pub fn read_slice_single_block_with_reader(&self, reader: &OpenedReader, offset: u64, len: u64) -> Result<Bytes, StorageError>` for async server callers that already opened an `OpenedReader` via `open_reader_async`.
- Staging & packed writes + unified transactional dereference:
  - Explicitly declare `pub fn begin_blob_write_with_permit(&self, expected_len: Option<u64>, permit: Option<WriteMaintenancePermit>) -> Result<StagedBlobWriter, StorageError>` (using `StagedBlobWriter::new_with_pinned_dirs` with `Arc::clone(&self.dirs)` and `expected_len` preallocation); keep `pub fn begin_blob_write(&self, expected_len: Option<u64>) -> Result<StagedBlobWriter, StorageError>` delegating with `None`.
  - Helper `pub(crate) fn dereference_location_in_txn(txn: &redb::WriteTransaction, loc: &ObjectLocation) -> Result<(), StorageError>`: for `Blob`, calls `queue_location`; for `Packed { segment_id, length, .. }`, decrements `SEGMENTS[segment_id].live_bytes` by checked `40 + length` without queueing to `gc_queue`!
  - `pub fn put_packed<F>(&self, bucket, key, payload: &[u8], content_type, user_meta, derived_source: Option<DerivedSource>, precondition: F) -> Result<ObjectMeta, StorageError>` (delegating heavy write/rotation/fencing logic to `packed.rs`):
    - Enforces serialized publication lock, `ensure_index_consistent()`, bucket existence, `precondition`, segment rotation (`segment_max_bytes`), `segments_dir_fd` sync on new segment creation, 40-byte `SKP1` header + payload `pwrite_all` + `sync_file` BEFORE `redb` commit, pre-commit `ftruncate` + sync rollback (or fencing on failure), and uncertain-commit fencing + authoritative `redb` reconciliation (never truncating speculatively!).
  - `pub fn publish_blob_with_derived<F>(...)` (wrapper around `publish_blob` supporting `derived_source: Option<DerivedSource>` and atomic derivative destination precondition: allow only if destination absent OR existing `derived_source == Some(prev)` for same `(src_bucket, src_key)` where `(prev.src_bucket_id == job.src_bucket_id && prev.src_generation <= job.src_generation)` OR `prev.src_bucket_id` does not match any live `src_bucket` instance; reject ordinary `derived_source == None` objects with `PreconditionFailed`).
  - Update `ensure_index_consistent()` to compare `(object.generation, &object.location)` (not `generation` alone!) so same-generation compaction relocations mark retired `FileKey`s pending in `LeaseTable` and update `DashMap`.

### 5. `crates/soko-storage/src/operations.rs`
- `delete_object`: replace `queue_location` with `dereference_location_in_txn` so deleting a `Packed` object decrements `SEGMENTS[id].live_bytes` by `40 + length`.
- `copy_object`:
  - Check whole-file fast clone eligibility: `src.meta.location == Blob { blob_id }`, `!use_packed_storage(packed_threshold, src.meta.size)`, and `!src.meta.etag.contains('-')` (single-part 32-hex MD5 ETag).
  - If eligible: invoke `io.clone_file_into_tmp(shard_dir, &hex(blob_id), tmp_dir, &tmp_name)` -> if `Ok(true)`, sync cloned file, `renameat_into_shard`, `sync_dir(shard)`, publish preserving `src.meta.etag` and `derived_source: None`!
  - Otherwise (or if `clone_file_into_tmp` returns `Ok(false)`): fallback to streaming copy. Open the source file **ONCE** directly via `io.openat_read` (using `dirs.shards[blob_id[0]]` + base offset `0` for `Blob`, or `dirs.segments` + `segment_file_name(segment_id)` + base offset `entry.offset` bounded by `entry.length` for `Packed`, covered by the caller's 2-FD `WriteMaintenancePermit` batch instead of calling `read_slice_single_block` / `FdProvider` per 64 KiB chunk inside `spawn_blocking`), stream via `io.pread` into either a `Vec<u8>` (routing to `put_packed` when `use_packed_storage(packed_threshold, src.meta.size)`) or `StagedBlobWriter`, and drop/close the source FD before publishing/returning (always persisting `derived_source: None`).
- `list_objects_v2` & `list_objects_v2_filtered`:
  - Add `pub fn list_objects_v2_filtered<F>(&self, bucket: &str, opts: &ListObjectsOptions, mut is_visible: F) -> Result<ListObjectsPage, StorageError> where F: FnMut(&ObjectMeta, &dyn Fn(&str) -> Result<Option<BucketMeta>, StorageError>) -> Result<bool, StorageError>`:
    - Opens `OBJECTS` and `BUCKETS` inside the **same `redb::ReadTransaction`** (snapshot consistency!).
    - For each object matching `bucket` and `opts.prefix`, calls `is_visible(&meta, &bucket_lookup)?` **BEFORE** delimiter grouping (`CommonPrefixes`), `start_after`/`continuation_token` filtering, `max_keys` counting, and `next_continuation_token` generation (`P2-DERIVATIVE-LIST-VISIBILITY`).
  - Keep `list_objects_v2` delegating to `list_objects_v2_filtered` with `|_, _| Ok(true)`.

### 6. `crates/soko-storage/src/multipart.rs`
- Replace `queue_location` for superseded `old.location` in `complete_multipart_upload` with `dereference_location_in_txn`.
- Use `begin_blob_write_with_permit` (shared `Arc<PinnedDirs>`) and always persist `derived_source: None`.

### 7. `crates/soko-storage/src/maintenance.rs` & `packed.rs` / `compaction.rs`
- `run_gc`:
  - Collect BOTH `live: HashSet<[u8; 16]>` (for `Blob`) AND `live_segments: HashSet<u32>` (for `Packed`) from committed `OBJECTS`.
  - Invalidate `self.fd_provider.invalidate(&FileKey::Blob(blob_id))` before/on unlinking each blob and call `self.leases.clear_reclaimed(key)`.
  - Reclaim `Retired` segments in `SEGMENTS` ONLY when `segment_id` is NOT in `live_segments` AND NOT in `active_segment.in_flight_compaction_segments` AND `leases.can_reclaim(FileKey::Segment(id))` is true: call `fd_provider.invalidate(&FileKey::Segment(id))`, `unlinkat(segments_dir_fd, &segment_file_name(id))`, remove `SEGMENTS` row, and `leases.clear_reclaimed(...)`.
- `pub fn run_compaction(&self, opts: &CompactOptions, maint_permit: Option<WriteMaintenancePermit>) -> Result<CompactReport, StorageError>`:
  - Validates `opts`, selects eligible segments (sealing `Active` if `opts.seal_active || opts.force` when dead bytes > 0), streams live entries via `openat_read_nocache` into a cold replacement segment (`openat_segment_rw(..., create=true, cold_write=true)`), registers replacement ID in `in_flight_compaction_segments` during build, syncs replacement segment + `segments_dir_fd` BEFORE locking `publication`.
  - Under `publication` lock: in a single `redb` write txn, compares live `(generation, location)` for each copied candidate, relocates exact matches preserving `generation`/`etag`/`last_modified`/`size`/`content_type`/`user_meta`/`derived_source`, sets replacement `committed_len` = total written bytes and `live_bytes` = sum of `40 + length` of **actually relocated** entries, updates `DashMap`, marks source segment(s) `Retired`, marks `FileKey::Segment(old_id)` pending in `LeaseTable`, and immediately reclaims any retired segment with `readers == 0` (invalidating `FdProvider` cache).
- `pub fn verify_offline(data_dir: &Path) -> Result<VerifyReport, StorageError>` (non-mutating `soko verify`):
  - Opens `data_dir.join("metadata.db")` with `redb::ReadOnlyDatabase::open` (NO exclusive lock, NO recovery, NO truncation, NO `bucket_id` backfill!).
  - Maps `DatabaseAlreadyOpen` -> `StorageError::DatabaseLocked`; maps `RepairAborted` -> `StorageError::RepairRequired(...)`.
  - Validates every non-retired `SEGMENTS` row (missing -> `CorruptedObject`, `actual < committed_len` -> `CorruptedObject`, `actual > committed_len` -> `StorageError::RepairRequired(String)` reporting the segment name, `actual_len`, and `committed_len` while leaving the file untouched!).
  - Validates every `OBJECTS` entry: `Blob` exists with `len == meta.size`; `Packed` references existing non-`Retired` segment and passes `verify_packed_record` (bounds, header, CRC32C, generation, key_hash).
  - Also update `verify_integrity(&self)` to validate both `Blob` and `Packed` entries cleanly (removing `UnsupportedPhase1`).

---

## Key Pitfalls and What NOT to Do
- **P2-PACKED-RECOVERY-REFERENCES (`engine.rs:132` vs `145`)**: In Phase 1, `open_with_hooks` calls `engine.run_gc()?` (line 132) before `recover_segments` (line 145). In Phase 2, you MUST move committed-reference-first `recover_segments` strictly BEFORE `engine.run_gc()?` AND collect `live_segments` in `run_gc()` so no segment referenced by committed `OBJECTS` is ever unlinked or truncated before preflight checks run!
- **Preserve 3-arg `read_slice_single_block`**: Four unowned `soko-storage` test files (`durability.rs`, `multipart_and_recovery.rs`, `startup_recovery.rs`, `maintenance_regressions.rs`) call `read_slice_single_block(&pinned, offset, len)`. Do NOT alter its arity; add `read_slice_single_block_with_reader` for pre-opened `OpenedReader` calls.
- **Same-generation relocation**: `DashMap` update during compaction MUST NOT reject `new_meta.generation == existing.generation` when invoked from exact compare-and-relocate, AND `ensure_index_consistent()` MUST compare `(generation, location)`.
- **Compaction concurrency**: Never hold `publication` lock while streaming bytes between source and replacement segments; hold `publication` ONLY for the atomic compare-and-relocate metadata commit!
- **Update Phase 1 deferral test**: Update `crates/soko-storage/tests/engine_core.rs` lines 28-31 which asserted `UnsupportedPhase1` for `packed_threshold_bytes = 1`.

---

## Tests and Verification
- Add `crates/soko-storage/tests/packed_and_compaction.rs`:
  - Packed write/read/range/overwrite/delete (including 0-byte objects and `packed_threshold = 0` restart readability).
  - Live pre-commit failure truncates uncommitted tail cleanly; uncertain commit fences and reconciles against authoritative `redb` without truncating committed bytes.
  - **`P2-PACKED-RECOVERY-REFERENCES` startup preflight tests**:
    - Committed `OBJECTS` row pointing to missing `SEGMENTS` row with file on disk -> `StorageEngine::open` fails with `CorruptedObject` AND preserves segment file untouched.
    - Committed `OBJECTS` row pointing to `Retired` `SEGMENTS` row -> `StorageEngine::open` fails with `CorruptedObject` AND preserves segment file untouched.
    - Committed `OBJECTS` row with extent outside `committed_len` -> `StorageEngine::open` fails with `CorruptedObject` AND preserves segment file untouched.
    - Valid trailing uncommitted tail (`actual > committed_len`) -> `StorageEngine::open` truncates to `committed_len` and opens cleanly.
    - True unreferenced orphan `seg-*.dat` and `Retired` segment -> reclaimed cleanly on startup.
  - Compaction under concurrent overwrites/deletes + active `PinnedObject` lease: old segment stays readable until lease drops, then is unlinked and evicted from `moka` FD cache; skipped overwritten entry accounted accurately as dead bytes in replacement segment.
  - Non-mutating `verify_offline`: passes on clean blob+packed store; fails with `CorruptedObject` on corrupted payload/header byte; fails on trailing tail `actual > committed_len` with `StorageError::RepairRequired(msg)` where `msg` includes both `actual_len` and `committed_len`, WITHOUT truncating the file; fails with `DatabaseLocked` while `StorageEngine` is open.
  - Fast `CopyObject` clone (same-FS single-part Blob) + streaming fallback (multipart ETag, packed source, packed destination).
  - `list_objects_v2_filtered`: hidden cross-bucket derivatives omitted BEFORE delimiter `CommonPrefixes` and `next_continuation_token` pagination.
- Update `crates/soko-storage/tests/engine_core.rs` and `crates/soko-storage/tests/list_copy_verify.rs` where needed for Phase 2 behavior.
- Verification commands (using authorized external build/cache locations outside the repo):
  - `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p2-storage-engine-integration CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-storage-engine-integration RUSTC_WRAPPER= cargo nextest run -p soko-storage` -> all tests pass.
  - `CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p2-storage-engine-integration CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-storage-engine-integration RUSTC_WRAPPER= cargo clippy -p soko-storage --all-targets -- -D warnings` -> exit 0.

---

## Amendment 2026-12-03 (blocked-wave-scope-or-contract, round 1)
- **Decision (External build/cache contract)**: Run every Cargo command with `CARGO_TARGET_DIR=/tmp/soko-p2-storage-engine-integration CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-storage-engine-integration RUSTC_WRAPPER=` after `mise exec -- env` (keeping `CARGO_HOME` at `~/.cargo`, `CARGO_TERM_QUIET=true`, and `artifactRoots: []`) so zero build/cache artifacts are written to `target/` or `.mise/cache/sccache/`.

## Amendment 2026-12-03 (blocked-wave-scope-or-contract, round 2)
- **Decision (Offline oversized-tail diagnostic via existing `StorageError::RepairRequired(String)`)**: Do **not** edit `crates/soko-storage/src/config.rs` and keep `StorageError::CorruptedObject` as a unit variant (preserving full compatibility with unowned `soko-server` and `soko-storage` callers). In `crates/soko-storage/src/maintenance.rs` (`verify_snapshot` / `verify_offline`), when a non-retired segment has `actual_len > segment.committed_len`, return the existing `StorageError::RepairRequired(String)` variant whose message explicitly reports the segment filename, `actual_len`, and `committed_len` (e.g., `segment seg-00000001.dat has uncommitted tail: actual_len=51 committed_len=50`) while leaving the on-disk file completely untouched (matching `design-docs/specs/design-storage-engine.md:214` and `impl-plans/active/phase2-server-wiring.md:89`). Continue returning `StorageError::CorruptedObject` for missing segments, `actual_len < segment.committed_len`, missing/mismatched blobs, and corrupted packed record headers/payloads.
- **Required regression update**: In `crates/soko-storage/tests/packed_and_compaction.rs`, update the oversized-tail `verify_offline` check to assert `Err(StorageError::RepairRequired(msg))`, verify `msg` contains both the actual and committed lengths, and verify the segment file bytes on disk remain unchanged.

---

## Completion Criteria
- [x] Packed writes, reads, deletes, multipart dereferencing, fast `CopyObject`, and `list_objects_v2_filtered` work end-to-end in `soko-storage`.
- [x] Committed-reference-first startup recovery, online/offline compaction with lease draining, and non-mutating `verify_offline` pass all fault/recovery tests.
- [x] Every file in `crates/soko-storage/src/` is under 1000 lines.
- [x] `cargo nextest run -p soko-storage` and `cargo clippy -p soko-storage --all-targets -- -D warnings` pass cleanly.

## Progress Log
### Session: 2026-12-03
- **Status**: Planned (Ready for Wave 3 execution).

### Session: 2026-12-03 (integration)
- Implemented packed publication and recovery, FD admission, filtered listing, copy, compaction, and offline verification with focused regression tests.
- Final-source storage nextest passed 55 tests and clippy passed; complete logs are recorded in the plan-local evidence directory.
- Offline verification still returns a generic `CorruptedObject` for an oversized segment tail. The required actual and committed length diagnostic needs an error-type change in `crates/soko-storage/src/config.rs`, outside this plan's write paths. Completion remains pending resolution and final review.

### Session: 2026-12-03 (diagnostic amendment)
- Superseded the preceding ownership blocker using the existing `RepairRequired` variant; oversized-tail diagnostics now include the segment name and both lengths without modifying the file. Short segments remain corruption errors.
- Storage nextest passed 55/55 and clippy passed; see `tmp/phase2-read-acceleration-20261203-1/phase2-storage-engine-integration/nextest-amendment-2.log` and `clippy-amendment-2.log`. Scoped rustfmt and source-size checks passed. Formal review and subsequent workflow steps remain pending.

### Session: 2026-12-03 (adversarial revisions)
- P2-SEI-001: retire empty candidate segments directly, respecting reader leases; regressions check files and segment rows.
- P2-SEI-002: seal fenced and duplicate active segments and reconcile uncertain commit outcomes from redb; fault tests cover rollback, committed data, and failed truncation.
- P2-SEI-003: enforce source identity and monotonic generation before stale-instance refresh; packed and blob publication regressions cover bucket recreation.
- Final storage nextest passed 59/59 and clippy passed; logs: `tmp/phase2-read-acceleration-20261203-1/phase2-storage-engine-integration/nextest-final-author-3.log` and `clippy-final-author-3.log`. Scoped formatting and file-size checks passed. Independent review remains pending.
