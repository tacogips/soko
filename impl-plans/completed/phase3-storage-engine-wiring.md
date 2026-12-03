# Phase 3: StorageEngine Wiring (L1 Tail Cache, Read Hints, ReadBackend & Batched Streaming)

**Plan ID**: `phase3-storage-engine-wiring`
**Status**: Completed
**Design Reference**: `design-docs/specs/design-storage-engine.md#phase-3-extreme-nvme-read-scaling`
**Created**: 2026-12-03
**Last Updated**: 2026-12-03
**Depends On**: `phase3-storage-tail-cache`, `phase3-storage-read-backend`

---

## Intent and Repository Context

Wire `TailSliceCache`, `ReadBackend` (built via `build_read_backend` with the Linux positioned-`READ` startup probe), `ReadHintPolicy` (`advise_read` + `openat_read_with_noatime`), and deadlock-free batched `BufferPool` streaming into `StorageEngine` while keeping `crates/soko-storage/src/engine.rs` strictly under 1000 lines by placing all new Phase 3 `StorageEngine` read methods in a dedicated module `crates/soko-storage/src/read_ops.rs`.

### Non-Goals
- Do not modify `tail_cache.rs`, `read_backend.rs`, `platform.rs`, `fd.rs`, or any `soko-server`/`soko-client` file.
- Do not break any existing Phase 1/2 `StorageEngine` public method signatures or tests.
- Do not allow `engine.rs` to exceed 900 lines (currently 805 lines).

---

## Target Files and Exact Contracts

### 1. `crates/soko-storage/src/engine.rs` (minimal wiring only, ~35 lines)
- Add two fields to `StorageEngine`:
  - `pub(crate) tail_cache: crate::tail_cache::TailSliceCache`
  - `pub(crate) read_backend: Arc<dyn crate::read_backend::ReadBackend>`
- In `StorageEngine::open_with_hooks`:
  - Validate `config.tail_cache_max_slice == 0 || config.tail_cache_max_slice > u64::from(u32::MAX)` -> `Err(StorageError::InvalidArgument(...))`.
  - Initialize `tail_cache = TailSliceCache::new(config.tail_cache_bytes, config.tail_cache_max_slice, config.inline_read_threshold)`.
  - Initialize `read_backend = build_read_backend(config.io_engine, Arc::clone(&io), &dirs, fd_provider.clone())?` (runs Linux startup positioned-`READ` probe before returning, returning `StorageError::UnsupportedIoEngine` if explicit `IoUring` is unavailable).
- In `StorageEngine::open_meta_with_permit`:
  - Pass `use_noatime = self.config.read_hint != ReadHintPolicy::Off` to `self.fd_provider.open_with_permit_noatime(...)`.

### 2. `crates/soko-storage/src/read_ops.rs` (NEW — `impl StorageEngine`)
- Imitate `crates/soko-storage/src/operations.rs` module pattern.
- Public Phase 3 `StorageEngine` methods:
```rust
impl StorageEngine {
    #[must_use]
    pub fn active_io_engine(&self) -> ActiveReadBackend;

    #[must_use]
    pub fn tail_cache_stats(&self) -> TailCacheStats;

    pub fn sync_tail_cache(&self);

    #[must_use]
    pub fn tail_cache_enabled(&self) -> bool;

    /// Compute immutable `(FileKey, physical_offset, len)` for a pinned object slice.
    pub fn tail_cache_key(
        pinned: &PinnedObject,
        logical_offset: u64,
        len: u64,
    ) -> Result<TailCacheKey, StorageError>;

    /// Check whether `(logical_offset, len)` on `pinned` passes the tail eligibility & per-fill guard.
    #[must_use]
    pub fn is_tail_cache_eligible(
        &self,
        pinned: &PinnedObject,
        logical_offset: u64,
        len: u64,
    ) -> bool;

    /// Zero-syscall L1 lookup on an already-authorized `PinnedObject`.
    pub fn try_get_tail_cached(
        &self,
        pinned: &PinnedObject,
        logical_offset: u64,
        len: u64,
    ) -> Option<bytes::Bytes>;

    /// Apply advisory OS read hints (with `CachedFd` mode deduplication).
    pub fn advise_read(
        &self,
        reader: &OpenedReader,
        is_packed: bool,
        is_partial_range: bool,
        physical_offset: u64,
        slice_len: u64,
    );

    /// Attempt admitted L1 tail-cache miss fill (`Ok(Some(bytes))` when admitted & cached,
    /// `Ok(None)` when ineligible or byte-budget admission declined -> caller MUST bypass to
    /// normal streaming or `sendfile`). Acquires `FdPermit` off the blocking pool via `open_reader_async`.
    pub async fn try_read_and_cache_tail_async(
        self: &Arc<Self>,
        pinned: &Arc<PinnedObject>,
        logical_offset: u64,
        len: u64,
        is_partial_range: bool,
    ) -> Result<Option<bytes::Bytes>, StorageError>;

    /// Read a single inline slice through `ReadBackend` using owned `Vec<u8>` + `Arc<PinnedObject>`.
    pub fn read_slice_owned_with_reader(
        &self,
        pinned: &Arc<PinnedObject>,
        reader: &OpenedReader,
        logical_offset: u64,
        len: u64,
        is_partial_range: bool,
    ) -> Result<bytes::Bytes, StorageError>;

    /// Deadlock-free batched chunk read through `ReadBackend::read_batch` (1 blocking `BufferPool::acquire`
    /// + up to 3 non-blocking `BufferPool::try_acquire` leases, capped at `min(4, remaining_chunks)`).
    pub fn read_streaming_batch(
        &self,
        pinned: &Arc<PinnedObject>,
        reader: &OpenedReader,
        physical_start: u64,
        physical_end: u64,
    ) -> Result<Vec<bytes::Bytes>, StorageError>;
}
```
- **Critical Details in `try_read_and_cache_tail_async`**:
  1. Check `is_tail_cache_eligible(pinned, logical_offset, len)` and `Self::tail_cache_key(pinned, logical_offset, len)?`.
  2. Call `self.tail_cache.try_reserve_fill(len)` **BEFORE** opening FD or spawning blocking I/O -> if `None`, return `Ok(None)` immediately (bypass!).
  3. Acquire reader via off-pool `self.open_reader_async(pinned).await?` (if `open_reader_async` fails, `ReservedSlice` drops on return, crediting `accounted_bytes`!).
  4. On `spawn_blocking`, move `ReservedSlice` (intact!), `Arc::clone(pinned)`, `reader`, and `key`: apply `advise_read`, execute `self.read_backend.read_batch(OwnedReadBatch { fd: Cached { file_key, fd }, location_pin: Some(pinned), slices: vec![OwnedReadSlice { offset: physical_offset, buf: OwnedReadBuf::ReservedSlice(reserved) }] })`, commit `self.tail_cache.insert(key, filled_reserved_slice)`, and return `Ok(Some(bytes))`!
  5. Note: if the async caller is cancelled after `spawn_blocking` starts, the blocking task keeps owning `ReservedSlice` until `read_batch` finishes and drops/commits it, honoring `PH3-DESIGN-001`!
- **Critical Details in `read_streaming_batch`**:
  - First chunk acquires `self.buffer_pool.acquire()?`; chunks `2..=4` acquire ONLY via `self.buffer_pool.try_acquire()?` (stopping on `None`), resizing each lease to its exact chunk byte length (`<= stream_chunk_size`).
  - Submits all acquired chunks as ONE single-descriptor `OwnedReadBatch` (`OwnedReadBuf::BufferLease`) to `self.read_backend.read_batch`, converting returned `BufferLease`s into `Bytes::from_owner(lease)` in exact order.

### 3. `crates/soko-storage/src/lib.rs`
- Add `mod read_ops;` and re-export `TailCacheKey`, `TailSliceCache`, `ReservedSlice`, `ReadBackend`, `PreadBackend`, `OwnedReadBatch`, `OwnedReadBuf`, `OwnedReadFd`, `OwnedReadSlice` as needed by `soko-server` and integration tests.

---

## Key Pitfalls and What NOT to Do
- **Off-pool FD permit admission**: `try_read_and_cache_tail_async` MUST call `open_reader_async` BEFORE `spawn_blocking` (never block on `FdPermit` inside the disk pool!).
- **`advise_read` deduplication**: Pass `apply_fd_mode = reader.cached_fd.try_update_hint_mode(mode_u8)` (`1` for Sequential, `2` for Random) so repeated cached-FD hits skip redundant `F_RDAHEAD`/`SEQUENTIAL`/`RANDOM` syscalls while still issuing per-range `F_RDADVISE`/`WILLNEED`.
- **Keep `engine.rs` < 900 lines**: All new read/cache/hint/batch methods go into `read_ops.rs`.

---

## Tests and Verification
- Add `crates/soko-storage/tests/phase3_engine_reads.rs`:
  - Counting `PlatformIo` test double (`open_count`, `pread_count`, `advise_calls`, `noatime_flags`):
    - With `tail_cache_bytes = 0` (default): repeated tail reads always invoke `pread`; `tail_cache_stats().hits == 0`.
    - With `tail_cache_bytes = 65_536`: first tail read populates cache (`pread_count` increments); second tail read via `try_get_tail_cached` returns exact bytes with **zero** additional `openat` or `pread` calls (`hits == 1`).
    - Overwrite immutability: overwrite same `(bucket, key)` with new payload -> `try_get_tail_cached` on new `PinnedObject` misses (`None`), new fill returns new bytes (never stale bytes from old `FileKey`).
    - Packed object tail read: tail read on `ObjectLocation::Packed` object caches under `(FileKey::Segment(seg_id), phys_offset, len)` and hits with zero syscalls; compaction to a new segment resolves to new `FileKey::Segment(new_id)` cleanly.
    - Read-hint policy wiring: `ReadHintPolicy::Off` records `use_noatime == false` and zero `advise_read` calls; `Auto`/`Sequential`/`Random` record `use_noatime == true` and expected `EffectiveReadHint` variants with `apply_fd_mode` deduplicated on repeat cached-FD reads!
    - Batched streaming (`read_streaming_batch`) on `buffer_pool_chunks = 1` AND `buffer_pool_chunks = 8`: reads full multi-chunk object in exact byte order without deadlocking on the 1-chunk pool.
    - `StorageEngine::open` with `IoEngineMode::IoUring` on macOS returns `Err(StorageError::UnsupportedIoEngine(_))`; `Auto` selects `ActiveReadBackend::Pread`.
- Verification commands:
  - `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p3-storage-wiring CARGO_BUILD_BUILD_DIR=/tmp/soko-p3-storage-wiring RUSTC_WRAPPER= cargo nextest run -p soko-storage` -> all existing + new `soko-storage` tests pass.
  - `CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p3-storage-wiring CARGO_BUILD_BUILD_DIR=/tmp/soko-p3-storage-wiring RUSTC_WRAPPER= cargo clippy -p soko-storage --all-targets -- -D warnings` -> exit 0.
  - `wc -l crates/soko-storage/src/*.rs` -> every file `< 1000` lines.

---

## Completion Criteria
- [x] `crates/soko-storage/src/read_ops.rs` and minimal `engine.rs`/`lib.rs` wiring implemented; all files `< 1000` lines.
- [x] All `soko-storage` tests (Phase 1, Phase 2, and Phase 3) and clippy `-D warnings` pass cleanly.
- [x] Progress log updated.

## Progress Log
### Session: 2026-12-03
- **Status**: Planned (Ready for Wave 3 execution after `phase3-storage-tail-cache` and `phase3-storage-read-backend`).
- **Completed**: Wired `TailSliceCache`, `ReadBackend`, `ReadHintPolicy` (`open_with_permit_noatime` + `advise_read` mode deduplication), and deadlock-free batched `BufferPool` streaming (`read_streaming_batch`) into `StorageEngine` via `crates/soko-storage/src/engine.rs`, `crates/soko-storage/src/read_ops.rs`, and `crates/soko-storage/src/lib.rs`. Added integration tests in `crates/soko-storage/tests/phase3_engine_reads.rs`. Verified `cargo fmt --all`, `cargo clippy -p soko-storage --all-targets -- -D warnings`, and `cargo nextest run -p soko-storage` (88/88 passed). All source files remain strictly under 1000 lines (`engine.rs`: 827 lines, `read_ops.rs`: 293 lines, `lib.rs`: 39 lines, `phase3_engine_reads.rs`: 605 lines).
