# Phase 3: Opt-In Hard-Byte-Bounded L1 Tail/Footer Slice Cache

**Plan ID**: `phase3-storage-tail-cache`
**Status**: Completed
**Design Reference**: `design-docs/specs/design-storage-engine.md#1-opt-in-bounded-l1-tailfooter-slice-cache-tail_cachers`
**Created**: 2026-12-03
**Last Updated**: 2026-12-03
**Depends On**: `phase3-foundation`

---

## Intent and Repository Context

Implement `TailSliceCache` in `crates/soko-storage/src/tail_cache.rs` as an opt-in, hard-byte-bounded L1 tail/footer slice cache keyed strictly by immutable `(FileKey, phys_offset, len)`. Enforce synchronous pre-allocation byte admission (`accounted_bytes <= tail_cache_bytes`) independent of Moka's deferred maintenance, enforce the pre-allocation per-fill guard (`effective_max_slice = min(tail_cache_max_slice, tail_cache_bytes, inline_read_threshold, 16 MiB)`), and bind every byte reservation (`TailCacheReservation`) to the owning `ReservedSlice` allocation through blocking I/O, cancellation, duplicate races, Moka eviction, and active HTTP response `Bytes` clones.

### Non-Goals
- Do not modify `engine.rs`, `fd.rs`, `platform.rs`, `read_backend.rs`, or any `soko-server`/`soko-client` file.
- Do not store `BufferPool` `BufferLease` handles inside cached entries.
- Do not add O(N) cache scans on GC/compaction unlink (`FileKey` + `phys_offset` are strictly immutable and never reused).

---

## Target Files and Exact Contracts

### 1. `crates/soko-storage/src/tail_cache.rs`
- Imitate `moka::sync::Cache` usage in `crates/soko-storage/src/fd.rs:197-226`.
- Required public API (preserving stub types pinned in `phase3-foundation`):
```rust
pub const MAX_TAIL_FILL_BYTES: u64 = 16 * 1024 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct TailCacheKey {
    pub file_key: FileKey,
    pub phys_offset: u64,
    pub len: u64,
}

pub struct TailCacheReservation { /* Arc<AtomicU64> accounted_bytes + reserved: u64; preserve new_tracked() and Drop from Wave 1 */ }
pub struct ReservedSlice {
    data: Vec<u8>,
    _reservation: TailCacheReservation,
}
// Preserve from_parts(), AsRef<[u8]>, as_slice(), as_mut_slice(), len(), is_empty() from Wave 1

pub struct TailSliceCache { /* Option<EnabledTailCache> */ }

impl TailSliceCache {
    #[must_use]
    pub fn new(
        max_bytes: u64,
        max_slice: u64,
        inline_read_threshold: u64,
    ) -> Self;

    #[must_use]
    pub fn is_enabled(&self) -> bool;

    #[must_use]
    pub fn effective_max_slice(&self) -> u64;

    #[must_use]
    pub fn is_eligible(&self, object_size: u64, logical_offset: u64, len: u64) -> bool;

    pub fn get(&self, key: &TailCacheKey) -> Option<Bytes>;

    /// Synchronously reserve `len` bytes before allocating `ReservedSlice`.
    /// Returns `None` without modifying stats when disabled; when enabled,
    /// returns `None` (incrementing `bypasses`) if `len == 0`,
    /// `len > effective_max_slice`, or budget cannot accommodate `len` even after
    /// flushing pending Moka tasks and evicting idle resident victims.
    pub fn try_reserve_fill(&self, len: u64) -> Option<ReservedSlice>;

    /// Commit a filled `ReservedSlice` into Moka under `key`.
    /// If `key` already exists (duplicate race), drops the losing `ReservedSlice`
    /// and returns a clone of the winning cached `Bytes`.
    pub fn insert(&self, key: TailCacheKey, slice: ReservedSlice) -> Bytes;

    pub fn record_bypass(&self);

    pub fn sync_pending_tasks(&self);

    #[must_use]
    pub fn stats(&self) -> TailCacheStats;
}
```
- **Eligibility predicate (`is_eligible`)**:
  - `is_enabled()` is true, `0 < len <= effective_max_slice()`, `logical_offset.checked_add(len) == Some(end)` with `end <= object_size`, AND `end >= object_size.saturating_sub(effective_max_slice())`.
- **Hard Synchronous Byte Admission (`try_reserve_fill`)**:
  - `accounted_bytes: Arc<AtomicU64>` tracks exact bytes of all live `ReservedSlice` instances (resident in Moka + in-flight fills + evicted entries still held by response `Bytes` clones).
  - Step 1: atomic CAS loop `cur + len <= max_bytes -> cur + len`.
  - Step 2: if full, call `cache.run_pending_tasks()` and retry atomic CAS.
  - Step 3: if still full, pop oldest resident victim keys from a `Mutex<VecDeque<TailCacheKey>>` (bounded by queue length), calling `cache.invalidate(&victim)` + `cache.run_pending_tasks()` and retrying atomic CAS after each eviction until reserved or no evictable victims remain.
  - Step 4: if still full, increment `bypasses` and return `None` WITHOUT allocating `Vec<u8>`.
  - Only AFTER atomic reservation succeeds, allocate `vec![0u8; len as usize]` and wrap immediately inside `ReservedSlice { data, _reservation }`.
- **Single Allocation-Bound Release Invariant**:
  - `TailCacheReservation::drop` is the **sole** place that executes `accounted_bytes.fetch_sub(self.reserved, Ordering::AcqRel)`.
  - On `insert(key, slice)`: use Moka 0.12's atomic per-key `cache.entry(key).or_insert_with(...)` holding `let mut pending = Some(slice);` so only the winning fresh insert invokes `Bytes::from_owner(pending.take().unwrap())`. Push `key` into the victim `VecDeque` **only when `entry.is_fresh()`**, drop any losing `pending` (`Some(slice)`) synchronously before returning `entry.into_value()` (immediately returning `accounted_bytes` to single-entry weight even while both callers hold clones of the winning `Bytes`).
  - On caller cancellation / worker error / Moka eviction: `accounted_bytes` stays charged while ANY `ReservedSlice` or `Bytes` clone remains alive, and credits ONLY when the final owner drops.
- **Hit / Miss / Bypass Counters**:
  - `get(&key)`: increments `hits` on `Some`, `misses` on `None` (only when enabled).
  - `stats()`: returns `{ hits, misses, bypasses, entry_count: cache.entry_count(), accounted_bytes: accounted_bytes.load(Acquire) }`.

---

## Key Pitfalls and What NOT to Do
- **Never trust `moka::weighted_size()` for admission**: Moka 0.12 processes eviction lazily; `accounted_bytes` MUST be enforced synchronously BEFORE `vec![0u8; len]`.
- **Never credit bytes early on cancellation or Moka invalidation**: If an HTTP response holds a cloned `Bytes` or a `spawn_blocking` worker holds `ReservedSlice`, its bytes MUST remain in `accounted_bytes` until actual drop.
- **Avoid `VecDeque` unbounded growth**: Cap or prune stale keys on eviction/insert so repeated duplicate/evicted keys do not leak queue entries.
- **Keep file well under 400 lines** (put all unit/concurrency tests in `crates/soko-storage/tests/tail_cache.rs`).

---

## Tests and Verification
- Add `crates/soko-storage/tests/tail_cache.rs`:
  - Disabled default (`max_bytes = 0`): `is_enabled() == false`, `is_eligible(...) == false`, `get` -> `None`, `try_reserve_fill` -> `None`, `stats()` all zeros.
  - Eligibility boundaries: suffix tail (`[size-64KiB, size)`), 2-step Parquet footer (`[size-8, size)` and `[size-8-64KiB, size-8)`), whole small object (`size <= effective_max_slice`) -> eligible; middle-of-file range (`[1MiB, 1MiB+64KiB)` on 10 MiB file) -> ineligible; oversized slice (`len > inline_read_threshold` even when `max_bytes = max_slice = 2 GiB`) -> ineligible (`effective_max_slice` clamped to `min(max_slice, max_bytes, inline_read_threshold, 16 MiB)`).
  - Hit/miss/immutability: inserting `(Blob(id1), off, len)` hits on repeat `get`; distinct `(Blob(id2), off, len)` (simulated overwrite) misses and never returns `id1` bytes.
  - One-slice budget concurrent distinct race (`max_bytes = 65_536`, `max_slice = 65_536`): race 2 threads reserving distinct 65,536-byte fills before `sync_pending_tasks()` runs -> at most 1 succeeds, the other gets `None` (bypass), and `accounted_bytes <= 65_536` at all times.
  - One-slice budget paused-fill cancellation test: hold `ReservedSlice` across simulated caller cancellation -> competing `try_reserve_fill(65_536)` returns `None` until the paused `ReservedSlice` is actually dropped, after which reservation succeeds.
  - Live response clone across eviction/invalidation: insert slice A (65,536 bytes), hold returned `Bytes` clone, request `try_reserve_fill(65_536)` for slice B -> returns `None` while A's response `Bytes` clone is live (`accounted_bytes == 65_536`); once A's response `Bytes` clone drops, `try_reserve_fill(65_536)` evicts idle A and succeeds with `accounted_bytes == 65_536`.
  - Duplicate key race (`max_bytes = 131_072`, `len = 65_536`): two fills for the same key commit -> losing `ReservedSlice` drops immediately and `accounted_bytes` returns to `65_536`.
- Verification commands:
  - `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p3-tail-cache CARGO_BUILD_BUILD_DIR=/tmp/soko-p3-tail-cache RUSTC_WRAPPER= cargo nextest run -p soko-storage --test tail_cache` -> all pass.
  - `CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p3-tail-cache CARGO_BUILD_BUILD_DIR=/tmp/soko-p3-tail-cache RUSTC_WRAPPER= cargo clippy -p soko-storage --all-targets -- -D warnings` -> exit 0.

---

## Completion Criteria
- [x] `TailSliceCache`, `ReservedSlice`, `TailCacheReservation`, and `TailCacheKey` fully implemented in `crates/soko-storage/src/tail_cache.rs`.
- [x] Hard synchronous byte cap, per-fill guard, eviction-assisted admission, and allocation-bound drop release verified by all tests in `crates/soko-storage/tests/tail_cache.rs`.
- [x] `cargo clippy -p soko-storage --all-targets -- -D warnings` passes cleanly.
- [x] Progress log updated.

## Progress Log
### Session: 2026-12-03
- **Status**: Completed
- **Summary**: Implemented `TailSliceCache` in `crates/soko-storage/src/tail_cache.rs` (341 lines) with synchronous atomic CAS byte admission (`accounted_bytes <= max_bytes`), per-fill `effective_max_slice` clamping (`min(max_slice, max_bytes, inline_read_threshold, 16 MiB)`), bounded victim-queue eviction-assisted admission, atomic Moka `entry(key).or_insert_with(...)` duplicate-race handling with immediate loser drop, and sole drop-bound reservation release via `TailCacheReservation::drop`. Added 8 integration/concurrency tests in `crates/soko-storage/tests/tail_cache.rs` (324 lines); `cargo clippy -p soko-storage --test tail_cache -- -D warnings` and `cargo nextest run -p soko-storage --test tail_cache` both passed with zero warnings.
