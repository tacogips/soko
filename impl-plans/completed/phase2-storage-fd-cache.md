# Phase 2: soko-storage Moka FD LRU Cache, Off-Pool Admission, and Reserve Budgeting

**Plan ID**: `phase2-storage-fd-cache`
**Status**: In Progress
**Design Reference**: `design-docs/specs/design-storage-engine.md#reader-pinning--reclamation-safety` (includes Step 3 finding `P2-FD-POOL-PROGRESS`)
**Created**: 2026-12-03
**Last Updated**: 2026-12-03
**Depends On**: `phase2-foundation`

---

## Intent and Repository Context

Upgrade `soko-storage`'s `FdBudget`, `FdProvider`, and `StagedBlobWriter` to deliver: (1) strict `RLIMIT_NOFILE` partitioning with `fixed_reserve`, `max_write_maintenance_fds` (deadlock-free all-or-nothing batch semaphore), and `max_connections`; (2) `moka::sync::Cache<FileKey, Arc<CachedFd>>` immutable-keyed FD LRU cache with `fd_cache_size == 0` direct-open bypass and unlink invalidation; (3) **off-disk-pool read `FdPermit` admission** so read permit waits never block a bounded disk worker thread or hold `publication`; and (4) `StagedBlobWriter` sharing `Arc<PinnedDirs>` (1-FD staging footprint) + best-effort `PlatformIo::preallocate`.

### Non-Goals
- Do not modify `engine.rs`, `operations.rs`, `multipart.rs`, or `maintenance.rs` here (wired in Wave 3 `phase2-storage-engine-integration`); keep existing Phase 1 `FdBudget::calculate`, `FdProvider::new`/`open`, and `StagedBlobWriter::new` signatures intact during Wave 2 so `engine.rs` continues compiling cleanly.
- Do not add packed segment or compaction logic here.

---

## Target Files and Exact Contracts

### 1. `crates/soko-storage/src/fd.rs`
- Imitate existing `FdBudget`, `FdProvider`, `PinnedDirs`, and `BufferPool` in `fd.rs:13-226`.
- Extend `FdBudget`:
  - Keep existing fields `fd_cache_size: usize`, `max_concurrent_reads: usize` and add `pub fixed_reserve: usize`, `pub max_write_maintenance_fds: usize`, `pub max_connections: usize`.
  - Keep `FdBudget::calculate(limit, requested_cache, reads, reserve)` (delegating with `derivatives_enabled = false`, `custom_write_maintenance = None`) AND add:
    `pub fn calculate_phase2(limit: u64, requested_cache: usize, reads: usize, reserve: usize, custom_write_maintenance: Option<usize>, derivatives_enabled: bool) -> Result<Self, StorageError>`
  - Partitioning rules:
    - Require `258 + reads + reserve <= limit` and `reads > 0` else `InsufficientFdLimit`.
    - `fixed_reserve = 16` (or `min(16, reserve)` only if custom reserve is small? No: require `reserve >= fixed_reserve + min_write_maint + 1` where `fixed_reserve = 16`, `min_write_maint = if derivatives_enabled { 4 } else { 2 }`, else `InsufficientFdLimit`).
    - Default `max_write_maintenance_fds = custom_write_maintenance.unwrap_or_else(|| 32.min(reserve.saturating_sub(fixed_reserve).saturating_sub(1)).max(min_write_maint))`; validate `>= min_write_maint` and `fixed_reserve + max_write_maintenance_fds < reserve`.
    - `max_connections = reserve - fixed_reserve - max_write_maintenance_fds` (equals `80` when `reserve = 128`, `fixed_reserve = 16`, `max_write_maintenance_fds = 32`).
    - `fd_cache_size = requested_cache.min(limit - (258 + reads + reserve))` (log a `tracing::warn!` if clamped).
- Implement `WriteMaintenancePool` & `WriteMaintenancePermit`:
  - Backed by `Arc<tokio::sync::Semaphore>` (fair FIFO batch `acquire_many_owned(n)`).
  - `pub async fn acquire_batch(&self, count: u32, timeout: Duration) -> Result<WriteMaintenancePermit, StorageError>` -> returns `StorageError::SlowDown` on timeout; returns `StorageError::InvalidArgument` if `count == 0` or `count > capacity`.
  - `pub fn try_acquire_batch(&self, count: u32) -> Result<Option<WriteMaintenancePermit>, StorageError>` for non-blocking sync paths.
- Upgrade `FdProvider` & `CachedFd`:
  - `pub struct CachedFd { pub fd: OwnedFd, _permit: FdPermit }` — **CRITICAL**: `fd` MUST be declared before `_permit` so Rust drop order closes the OS descriptor BEFORE returning the permit.
  - Back `FdPermit` by `Arc<tokio::sync::Semaphore>` (capacity `effective_fd_cache_size + max_concurrent_reads`) so BOTH async off-pool waits (`acquire_permit_async(timeout)`) and non-blocking checks (`try_acquire_permit()`) work with zero blocking inside disk worker threads!
  - Store `cache: Option<moka::sync::Cache<FileKey, Arc<CachedFd>>>` (present iff `effective_fd_cache_size > 0`, configured with `max_capacity(effective_fd_cache_size as u64)`).
  - Methods:
    - `pub fn with_cache(fd_cache_size: usize, max_concurrent_reads: usize) -> Self` (and keep `pub fn new(capacity: usize) -> Self` calling `with_cache(0, capacity)`).
    - `pub fn get_cached(&self, key: &FileKey) -> Option<Arc<CachedFd>>` (zero syscall, zero permit wait).
    - `pub fn try_acquire_permit(&self) -> Option<FdPermit>`: try `semaphore.try_acquire_owned()`; if none available and cache is enabled, call `cache.run_pending_tasks()` and retry `try_acquire_owned()` once.
    - `pub async fn acquire_permit_async(&self, timeout: Duration) -> Result<FdPermit, StorageError>`: run `try_acquire_permit()` first (flushing pending `moka` eviction); otherwise `tokio::time::timeout(timeout, semaphore.acquire_owned())` off the blocking disk pool -> `StorageError::SlowDown` on timeout.
    - `pub fn open_with_permit(&self, key: FileKey, permit: FdPermit, io: &dyn PlatformIo, dir: BorrowedFd<'_>, name: &str) -> Result<Arc<CachedFd>, StorageError>`: opens via `io.openat_read(dir, name)` (dropping `permit` automatically on error), wraps in `Arc<CachedFd>`, inserts into `moka` when cache enabled, and returns `Arc<CachedFd>`.
    - `pub fn invalidate(&self, key: &FileKey)`: calls `cache.invalidate(key)` and `cache.run_pending_tasks()` so unlinked blobs/segments are evicted promptly.
    - `pub fn run_pending_tasks(&self)` and `pub fn available_permits(&self) -> usize` (for diagnostics/tests).
    - Keep `pub fn open(&self, io, dir, name) -> Result<PinnedBlobFd, StorageError>` temporarily for Wave 2 `engine.rs` compilation.

### 2. `crates/soko-storage/src/io_ops.rs`
- Imitate `StagedBlobWriter` in `io_ops.rs:52-152`.
- Refactor internal directory storage to hold `dirs: Arc<PinnedDirs>` (avoiding per-writer `try_clone_to_owned()` directory FD duplication!) plus `shard_index: usize` and `_maint_permit: Option<WriteMaintenancePermit>` declared **after** `file: File` (so `file` closes BEFORE `_maint_permit` is released!).
- Add `pub(crate) fn new_with_pinned_dirs(file: File, dirs: Arc<PinnedDirs>, tmp_name: String, blob_id: [u8; 16], expected_len: Option<u64>, policy: (SyncMode, bool), context: StagingContext, permit: Option<WriteMaintenancePermit>) -> Result<Self, StorageError>` which calls best-effort `io.preallocate(file.as_fd(), len)` when `expected_len.is_some_and(|n| n > 0)` (ignoring errors).
- Keep a thin deprecated compatibility shim `StagedBlobWriter::new(...)` only if needed for Wave 2 compilation (removed in Wave 3 `phase2-storage-engine-integration`), or store an internal enum `WriterDirs::Pinned(Arc<PinnedDirs>) | Legacy(File, File)` removed in Wave 3.

---

## Key Pitfalls and What NOT to Do
- **P2-FD-POOL-PROGRESS (Critical)**: Never call blocking `Condvar::wait` or `blocking_acquire` inside `FdProvider` on a disk worker thread! If 1 disk worker runs `open_reader` while holding the sole disk worker and waiting for an `FdPermit` held by an active stream whose next chunk read is queued on that same disk worker, the server deadlocks. All waiting MUST happen asynchronously outside the blocking pool via `acquire_permit_async` (or return `None` from `try_acquire_permit` so the async caller waits off-pool).
- **Drop ordering**: In `CachedFd` and `StagedBlobWriter`, `OwnedFd`/`File` fields MUST appear before `_permit`/`_maint_permit` fields so `close(fd)` runs before semaphore release.
- **`moka` deferred eviction**: `moka::sync::Cache` evicts lazily unless `run_pending_tasks()` is called. Always call `cache.run_pending_tasks()` both on `invalidate()` and before waiting when `try_acquire_owned()` returns empty.
- **Zero-cache mode (`fd_cache_size == 0`)**: Must bypass `moka` completely and still enforce `max_concurrent_reads` permits cleanly.

---

## Tests and Verification
- Add `crates/soko-storage/tests/fd_cache_and_budget.rs`:
  - `FdBudget::calculate_phase2`: exact `reserve = 128` -> `fixed_reserve = 16, max_write_maintenance_fds = 32, max_connections = 80`; clamping `fd_cache_size` when `RLIMIT_NOFILE` is tight; `InsufficientFdLimit` when `limit < 258 + reads + reserve` or `max_write_maintenance_fds < 4` with `derivatives_enabled = true`.
  - `WriteMaintenancePool`: batch `acquire_batch(2)` is atomic (no deadlock under concurrent 2-permit requests when capacity = 2); timeout under exhaustion returns `StorageError::SlowDown`.
  - `FdProvider` with `moka` cache enabled: second open of same `FileKey` is a zero-syscall cache hit (counted via mock `PlatformIo`); opening more keys than `fd_cache_size` evicts LRU entries and returns permits; `invalidate(&key)` drops cached FD promptly.
  - `FdProvider` with `fd_cache_size == 0`: direct-open works and caps live FDs at `max_concurrent_reads`.
  - **Deterministic 1-disk-worker FD saturation regression (`P2-FD-POOL-PROGRESS`)**: build a single-thread Tokio blocking pool (`max_blocking_threads(1)`), `max_concurrent_reads = 1`, test BOTH `fd_cache_size = 0` and `fd_cache_size = 1`: schedule 2 concurrent large chunked reads where reader 2 attempts open while reader 1 holds the sole permit and queues chunk reads on the 1-thread blocking pool -> assert reader 1 completes, reader 2 makes bounded progress (completes after release or gets `SlowDown` on tight timeout), and live open FDs never exceed the budget ceiling.
  - `StagedBlobWriter::new_with_pinned_dirs`: holds `Arc<PinnedDirs>` without duplicating directory FDs and invokes `preallocate` on mock `PlatformIo` when `expected_len > 0`.
- Verification commands (using authorized external build/cache locations outside the repo):
  - `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p2-storage-fd-cache CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-storage-fd-cache RUSTC_WRAPPER= cargo nextest run -p soko-storage --test fd_cache_and_budget` -> all pass.
  - `CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p2-storage-fd-cache CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-storage-fd-cache RUSTC_WRAPPER= cargo clippy -p soko-storage --test fd_cache_and_budget --lib -- -D warnings` -> exit 0.

---

## Amendment 2026-12-03 (blocked-wave-scope-or-contract, round 1)
- **Decision (External build/cache contract)**: Run every Cargo command with `CARGO_TARGET_DIR=/tmp/soko-p2-storage-fd-cache CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-storage-fd-cache RUSTC_WRAPPER=` after `mise exec -- env` (keeping `CARGO_HOME` at `~/.cargo`, `CARGO_TERM_QUIET=true`, and `artifactRoots: []`) so zero build/cache artifacts are written to `target/` or `.mise/cache/sccache/` and parallel Wave 2 workers never contend on build locks.

---

## Completion Criteria
- [x] `FdBudget::calculate_phase2` partitions `reserve` and enforces `RLIMIT_NOFILE` ceiling.
- [x] `WriteMaintenancePool` implements FIFO all-or-nothing batch acquisition with `SlowDown` timeout.
- [x] `FdProvider` implements `moka` LRU caching, `fd_cache_size == 0` bypass, `invalidate`, and deadlock-free off-disk-pool permit admission.
- [x] `StagedBlobWriter::new_with_pinned_dirs` uses `Arc<PinnedDirs>` (1-FD footprint) + best-effort `preallocate`.
- [x] All `fd_cache_and_budget` tests (including 1-disk-worker saturation regression) and clippy pass cleanly.

## Progress Log
### Session: 2026-12-03
- **Status**: Planned (Ready for Wave 2 execution).

### Session: 2026-12-03 — implementation
- Implemented FD budgeting, FIFO maintenance permits, off-pool read admission, LRU caching and pinned staging with best-effort preallocation.
- Scoped nextest passed 5/5, staging unit test passed 1/1, and scoped clippy passed; logs are under `tmp/phase2-read-acceleration-20261203-1/phase2-storage-fd-cache/`.
- Independent review and downstream engine integration remain pending.

### Session: 2026-12-03 — FD-CACHE-001 review repair
- Flush cache eviction after insertion and release evicted descriptors outside the slot mutex. The single-worker regression now uses a real cached descriptor and requires waiter progress without read-completion invalidation.
- Final scoped nextest passed 6/6: `tmp/phase2-read-acceleration-20261203-1/phase2-storage-fd-cache/nextest-review-fix-2.log`. Scoped clippy passed: `tmp/phase2-read-acceleration-20261203-1/phase2-storage-fd-cache/clippy-review-fix-1.log`.
- Independent re-review remains pending.
