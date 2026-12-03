# Phase 3 Foundation: Feature Gating, Shared Storage Contracts, Read Hints, and Pool/FD Primitives

**Plan ID**: `phase3-foundation`
**Status**: Completed
**Design Reference**: `design-docs/specs/architecture.md`, `design-docs/specs/design-storage-engine.md#phase-3-extreme-nvme-read-scaling`, `design-docs/specs/command.md`
**Created**: 2026-12-03
**Last Updated**: 2026-12-03

---

## Intent and Repository Context

Lock the optional Linux-only `io-uring` Cargo feature/dependency, freeze all Phase 3 shared storage config/error/hint/backend types, implement advisory OS read-hint and Linux `O_NOATIME` primitives on `PlatformIo`, add `CachedFd` hint-mode deduplication, `BufferPool::try_acquire`, `BufferLease::detach_and_replenish`, and one-time `FdProvider::replenish_retired_read_permit`, and declare compiling module stubs (`tail_cache.rs`, `read_backend.rs`) in `soko-storage` so all four Wave 2 plans can execute in parallel with zero file overlap.

### Non-Goals
- Do not implement full L1 tail-cache logic (`tail_cache.rs` stub only — owned by `phase3-storage-tail-cache`).
- Do not implement full `io_uring` ring/batch execution (`read_backend.rs` stub only — owned by `phase3-storage-read-backend`).
- Do not modify `crates/soko-s3-core/`, `crates/soko-client/`, `crates/soko-server/src/`, `crates/soko-storage/src/engine.rs`, `verification/*.lean`, or `design-docs/`.
- Do not add Linux-only dependencies outside `[target.'cfg(target_os = "linux")'.dependencies]`.

---

## Target Files and Exact Contracts

### 1. Cargo Manifests & Lockfile
- `crates/soko-storage/Cargo.toml`:
  - Add `[features]`: `default = []`, `io-uring = ["dep:io-uring"]`.
  - Add `[target.'cfg(target_os = "linux")'.dependencies]`: `io-uring = { version = "0.7", optional = true }`.
- `crates/soko-server/Cargo.toml`:
  - Add `[features]`: `default = []`, `io-uring = ["soko-storage/io-uring"]`.
- `Cargo.lock`: updated cleanly via `cargo check` for the new target-gated optional dependency (macOS builds compile/link zero Linux-only crates).

### 2. Shared Phase 3 Storage Config & Error Types (`crates/soko-storage/src/config.rs`)
- Imitate `SyncMode`, `StorageConfig`, and `StorageError` in `crates/soko-storage/src/config.rs:5-92`.
- Add public types:
```rust
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum ReadHintPolicy { #[default] Auto, Sequential, Random, Off }

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum IoEngineMode { #[default] Auto, Pread, IoUring }

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ActiveReadBackend { Pread, IoUring }

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct TailCacheStats {
    pub hits: u64,
    pub misses: u64,
    pub bypasses: u64,
    pub entry_count: u64,
    pub accounted_bytes: u64,
}
```
- Extend `StorageConfig` (keeping `StorageConfig::new` safe for Phase 1/2 tests):
  - `pub tail_cache_bytes: u64` (default `0`)
  - `pub tail_cache_max_slice: u64` (default `262_144`)
  - `pub read_hint: ReadHintPolicy` (default `ReadHintPolicy::Auto`)
  - `pub io_engine: IoEngineMode` (default `IoEngineMode::Auto`)
- Extend `StorageError`: add `#[error("unsupported io engine: {0}")] UnsupportedIoEngine(String)`.

### 3. Advisory OS Read Hints & Linux `O_NOATIME` (`crates/soko-storage/src/platform.rs`)
- Imitate `NativePlatformIo` and `mac_fcntl` in `crates/soko-storage/src/platform.rs:79-350`.
- Define constants & types:
```rust
pub const SEQUENTIAL_HINT_MIN_BYTES: u64 = 262_144;
pub const RANDOM_PREFETCH_MIN_BYTES: u64 = 4_096;
pub const PREFETCH_MAX_BYTES: u64 = 4_194_304;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EffectiveReadHint {
    None,
    Sequential { offset: u64, len: u64 },
    Random { offset: u64, len: u64, prefetch_len: u64 },
}

#[must_use]
pub fn classify_read_hint(
    policy: ReadHintPolicy,
    is_packed: bool,
    is_partial_range: bool,
    phys_offset: u64,
    slice_len: u64,
) -> EffectiveReadHint
```
- `classify_read_hint` rules:
  - `Off` or `slice_len == 0` -> `None`.
  - `Sequential` -> `Sequential { offset: phys_offset, len: slice_len }`.
  - `Random` -> `Random { offset: phys_offset, len: slice_len, prefetch_len: slice_len.min(PREFETCH_MAX_BYTES) }`.
  - `Auto`: if `is_packed || is_partial_range` -> `Random { offset: phys_offset, len: slice_len, prefetch_len: if slice_len >= RANDOM_PREFETCH_MIN_BYTES { slice_len.min(PREFETCH_MAX_BYTES) } else { 0 } }`; else if `slice_len >= SEQUENTIAL_HINT_MIN_BYTES` -> `Sequential { offset: phys_offset, len: slice_len }`; else `None`.
- Extend `PlatformIo` trait with **default implementations** (so existing test doubles `CountingIo`, `TraceIo`, `PreallocateIo` remain source-compatible):
  - `fn openat_read_with_noatime(&self, dir: BorrowedFd<'_>, name: &str, use_noatime: bool) -> io::Result<OwnedFd>` (default delegates to `self.openat_read(dir, name)`).
  - `fn advise_read(&self, _fd: BorrowedFd<'_>, _hint: EffectiveReadHint, _apply_fd_mode: bool) {}` (strictly advisory, returns `()`, never fails reads).
- Implement on `NativePlatformIo`:
  - `openat_read_with_noatime`: on Linux when `use_noatime` is true, attempt `openat` with `OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NOFOLLOW | OFlags::NOATIME`; on `EPERM | EINVAL | EOPNOTSUPP`, retry without `OFlags::NOATIME`. On macOS (or when `use_noatime` is false), delegate to `openat_read`.
  - `advise_read`:
    - Linux: when `apply_fd_mode` is true, call `posix_fadvise` with `SEQUENTIAL` or `RANDOM`; always call bounded `WILLNEED` (`min(len, PREFETCH_MAX_BYTES)` for `Sequential`, `prefetch_len` when `> 0` for `Random`). Swallow all errors/overflows (`tracing::trace!`).
    - macOS: when `apply_fd_mode` is true, call `fcntl(F_RDAHEAD, 1)` for `Sequential` or `fcntl(F_RDAHEAD, 0)` for `Random`; issue `fcntl(F_RDADVISE, &libc::radvisory { ra_offset, ra_count })` for `Sequential` when `len >= 65_536` (clamped to `PREFETCH_MAX_BYTES`) and for `Random` when `prefetch_len > 0` (checked `off_t` and `c_int`). Swallow all errors/overflows (`tracing::trace!`).

### 4. FD Hint Deduplication, One-Time Permit Replenishment & `BufferPool` Extensions (`crates/soko-storage/src/fd.rs`)
- Imitate `CachedFd`, `FdProvider`, `BufferPool`, `BufferLease` in `crates/soko-storage/src/fd.rs:177-371`.
- `CachedFd`: add `hint_mode: AtomicU8` (keep `pub fd: OwnedFd` declared BEFORE `_permit: FdPermit`!) and `pub fn try_update_hint_mode(&self, next_mode: u8) -> bool` (`swap` returns `prev != next_mode`).
- `FdProvider`:
  - Add `retired_permit_replenished: Arc<AtomicBool>` (default `false`).
  - Keep `open_with_permit` signature unchanged (delegating to `open_with_permit_noatime(..., false)`).
  - Add `pub fn open_with_permit_noatime(&self, key: FileKey, permit: FdPermit, io: &dyn PlatformIo, dir: BorrowedFd<'_>, name: &str, use_noatime: bool) -> Result<Arc<CachedFd>, StorageError>`.
  - Add `pub fn replenish_retired_read_permit(&self) -> bool` (idempotent CAS `false -> true`; adds `+1` permit to `self.semaphore`, waking waiters; strictly capped at `+1` per `FdProvider` lifetime).
- `BufferPool` / `BufferLease`:
  - Store `chunk_size: usize` in `PoolState`; change `BufferLease.buffer` to `Option<bytes::BytesMut>` (panicking/empty-guarded cleanly in `Deref`/`DerefMut`/`AsRef`, returning `Some` buffer on `Drop`).
  - Add `pub fn try_acquire(&self) -> Result<Option<BufferLease>, StorageError>` (non-blocking pop).
  - Add `pub fn detach_and_replenish(mut self) -> bytes::BytesMut` (takes original `BytesMut` leaving `None` so `Drop` skips it, pushes fresh `BytesMut::with_capacity(chunk_size)` into `PoolState.buffers`, calls `changed.notify_one()`, returns original `BytesMut` with untouched heap allocation).

### 5. Module Stubs & Exports (`crates/soko-storage/src/lib.rs`, `tail_cache.rs`, `read_backend.rs`)
- `crates/soko-storage/src/tail_cache.rs` (compiling stub pinning shared Wave 2 signatures, including real `Drop`-tracked `TailCacheReservation` + `ReservedSlice` so `phase3-storage-read-backend` can test `ReservedSlice` retention independently in Wave 2):
  - `pub const MAX_TAIL_FILL_BYTES: u64 = 16 * 1024 * 1024;`
  - `#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)] pub struct TailCacheKey { pub file_key: FileKey, pub phys_offset: u64, pub len: u64 }`
  - `pub struct TailCacheReservation { accounted_bytes: Arc<AtomicU64>, reserved: u64 }` with `pub(crate) fn from_parts(accounted_bytes: Arc<AtomicU64>, reserved: u64) -> Self`, `pub fn new_tracked(accounted_bytes: Arc<AtomicU64>, reserved: u64) -> Self` (adds `reserved` on creation; `Drop` executes `accounted_bytes.fetch_sub(self.reserved, Ordering::AcqRel)`).
  - `pub struct ReservedSlice { data: Vec<u8>, _reservation: TailCacheReservation }` with `pub fn from_parts(data: Vec<u8>, reservation: TailCacheReservation) -> Self`, `pub fn as_slice(&self) -> &[u8]`, `pub fn as_mut_slice(&mut self) -> &mut [u8]`, `pub fn len(&self) -> usize`, `pub fn is_empty(&self) -> bool`, and `impl AsRef<[u8]> for ReservedSlice` (required for `Bytes::from_owner`).
  - `pub struct TailSliceCache` (minimal compiling stub).
- `crates/soko-storage/src/read_backend.rs` (compiling stub pinning shared Wave 2 signatures):
  - `pub enum OwnedReadBuf { Vec(Vec<u8>), ReservedSlice(crate::tail_cache::ReservedSlice), BufferLease(crate::fd::BufferLease) }`
  - `pub enum OwnedReadFd { Cached { file_key: FileKey, fd: Arc<crate::fd::CachedFd> }, Probe(std::os::fd::OwnedFd) }`
  - `pub struct OwnedReadSlice { pub offset: u64, pub buf: OwnedReadBuf }`
  - `pub struct OwnedReadBatch { pub fd: OwnedReadFd, pub location_pin: Option<Arc<crate::lease::PinnedObject>>, pub slices: Vec<OwnedReadSlice> }`
  - `pub trait ReadBackend: Send + Sync { fn active_engine(&self) -> ActiveReadBackend; fn read_batch(&self, batch: OwnedReadBatch) -> Result<Vec<OwnedReadBuf>, StorageError>; }`
  - `pub struct PreadBackend` (minimal compiling stub).
- `crates/soko-storage/src/lib.rs`: add `pub mod tail_cache; pub mod read_backend;` and re-export `ActiveReadBackend`, `EffectiveReadHint`, `IoEngineMode`, `ReadHintPolicy`, `TailCacheStats`, `classify_read_hint`.

---

## Key Pitfalls and What NOT to Do
- **Keep `CachedFd.fd` before `_permit`**: Rust drops struct fields in declaration order; `fd` MUST close before `_permit` returns to the semaphore.
- **No Linux-only code outside `#[cfg(target_os = "linux")]`**: `OFlags::NOATIME` and `posix_fadvise` do not exist on macOS; gate strictly with `#[cfg(target_os = "linux")]`.
- **Advisory hints MUST NEVER fail reads**: Never propagate `errno` from `fcntl(F_RDAHEAD|F_RDADVISE)` or `posix_fadvise` or integer conversion overflow.
- **External build directory**: Run Cargo commands with `CARGO_TARGET_DIR=/tmp/soko-p3-foundation CARGO_BUILD_BUILD_DIR=/tmp/soko-p3-foundation RUSTC_WRAPPER=` so `target/` and `.mise/cache/sccache/` are untouched.

---

## Tests and Verification
- Add `crates/soko-storage/tests/platform_read_hints.rs`:
  - `classify_read_hint`: `Off` -> `None`; `Sequential` -> `Sequential`; `Random` -> `Random` capped at `4 MiB`; `Auto` on packed/partial `< 4 KiB` -> `Random { prefetch_len: 0 }`; `Auto` on packed/partial `>= 4 KiB` -> `Random { prefetch_len: min(len, 4 MiB) }`; `Auto` on full blob `< 256 KiB` -> `None`; `Auto` on full blob `>= 256 KiB` -> `Sequential`; `len == 0` -> `None`.
  - `NativePlatformIo::advise_read`: succeeds (no panic/error) on valid temp file for `Sequential`, `Random`, `None`, and on extreme overflowing offset (`u64::MAX`) without failing.
  - `NativePlatformIo::openat_read_with_noatime`: reads file bytes cleanly for both `true` and `false`.
  - `CachedFd::try_update_hint_mode`: returns `true` on first transition, `false` on repeat same mode, `true` when switching sequential <-> random.
  - `BufferPool::try_acquire` and `BufferLease::detach_and_replenish`: on a 1-chunk pool (`BufferPool::new(1, 64)`), `try_acquire()` returns `None` while sole lease is held; detaching original lease returns its untouched bytes while waking a blocked `acquire()` thread with a fresh buffer.
  - `FdProvider::replenish_retired_read_permit`: on a 1-permit provider (`FdProvider::with_cache(0, 1)`), first call returns `true` and wakes a blocked `acquire_permit_async` waiter; second call returns `false` and does not add another permit.
- Verification commands:
  - `CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p3-foundation CARGO_BUILD_BUILD_DIR=/tmp/soko-p3-foundation RUSTC_WRAPPER= cargo check --workspace --all-targets` -> exit 0.
  - `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p3-foundation CARGO_BUILD_BUILD_DIR=/tmp/soko-p3-foundation RUSTC_WRAPPER= cargo nextest run -p soko-storage --test platform_read_hints --test fd_cache_and_budget --test durability` -> all pass.
  - `CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p3-foundation CARGO_BUILD_BUILD_DIR=/tmp/soko-p3-foundation RUSTC_WRAPPER= cargo clippy -p soko-storage --all-targets -- -D warnings` -> exit 0.

---

## Completion Criteria
- [x] Optional `io-uring` feature gated on `target_os = "linux"` in `crates/soko-storage/Cargo.toml` and forwarded in `crates/soko-server/Cargo.toml`; `Cargo.lock` updated cleanly.
- [x] Phase 3 config/error types, `classify_read_hint`, `PlatformIo` advisory methods, `CachedFd`/`FdProvider`/`BufferPool` extensions, and compiling stubs in `tail_cache.rs` & `read_backend.rs` implemented.
- [x] `platform_read_hints`, `fd_cache_and_budget`, `durability`, and clippy `-D warnings` pass cleanly.
- [x] Progress log updated.

## Progress Log
### Session: 2026-12-03
- **Status**: Planned (Ready for Wave 1 execution).
- **Completed**:
  - Added Linux-gated optional `io-uring` feature and dependency in `crates/soko-storage/Cargo.toml`, forwarded `io-uring` feature in `crates/soko-server/Cargo.toml`, and updated `Cargo.lock`.
  - Added `ReadHintPolicy`, `IoEngineMode`, `ActiveReadBackend`, `TailCacheStats`, `StorageConfig` Phase 3 fields, and `StorageError::UnsupportedIoEngine` in `crates/soko-storage/src/config.rs`.
  - Added `SEQUENTIAL_HINT_MIN_BYTES`, `RANDOM_PREFETCH_MIN_BYTES`, `PREFETCH_MAX_BYTES`, `EffectiveReadHint`, `classify_read_hint`, `PlatformIo::{openat_read_with_noatime, advise_read}` with default impls, and `NativePlatformIo` macOS/Linux implementations in `crates/soko-storage/src/platform.rs`.
  - Added `CachedFd::try_update_hint_mode`, `FdProvider::{open_with_permit_noatime, replenish_retired_read_permit}`, `BufferPool::try_acquire`, and `BufferLease::detach_and_replenish` in `crates/soko-storage/src/fd.rs`.
  - Added compiling Phase 3 Wave 2 contract stubs in `crates/soko-storage/src/tail_cache.rs` (including `Drop`-tracked `TailCacheReservation` + `ReservedSlice`) and `crates/soko-storage/src/read_backend.rs`, and wired exports in `crates/soko-storage/src/lib.rs`.
  - Added `crates/soko-storage/tests/platform_read_hints.rs` (7 tests) and verified `cargo fmt --all`, `cargo check --workspace --all-targets`, `cargo clippy --workspace --all-targets -- -D warnings`, and `cargo nextest run -p soko-storage` (66 passed, 0 failed).
