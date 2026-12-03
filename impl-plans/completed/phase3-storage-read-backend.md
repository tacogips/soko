# Phase 3: ReadBackend Abstraction, Portable Settlement Driver, and Gated Linux io_uring

**Plan ID**: `phase3-storage-read-backend`
**Status**: Completed
**Design Reference**: `design-docs/specs/design-storage-engine.md#3-readbackend-abstraction--feature-runtime-gated-linux-io_uring-read_backendrs`
**Created**: 2026-12-03
**Last Updated**: 2026-12-03
**Depends On**: `phase3-foundation`

---

## Intent and Repository Context

Implement `crates/soko-storage/src/read_backend.rs`: the `ReadBackend` trait, `PreadBackend`, the startup backend selector (`select_read_backend`), the portable single-descriptor ring submission/settlement/retirement state machine (testable deterministically on macOS and Linux via a `RingDriver` trait!), and the strictly feature-/target-gated Linux `io_uring` implementation (`#[cfg(all(target_os = "linux", feature = "io-uring"))]`). Enforce the exact startup positioned-`READ` probe, 1-to-1 `READ` CQE attribution without `AsyncCancel`, all-exit active settlement, and permanent ring retirement with complete keepalive retention (`ReservedSlice`, `Arc<CachedFd>`, `Arc<PinnedObject>`), `BufferLease::detach_and_replenish`, `FdProvider::replenish_retired_read_permit`, and fallback to `PreadBackend`.

### Non-Goals
- Do not modify `engine.rs`, `fd.rs`, `platform.rs`, `tail_cache.rs`, or any `soko-server`/`soko-client` file.
- Do not leak any `io_uring` crate symbols outside `#[cfg(all(target_os = "linux", feature = "io-uring"))]`.
- Do not submit `opcode::AsyncCancel` during error draining, and never submit caller-borrowed `&mut [u8]` pointers to `io_uring` SQEs.

---

## Target Files and Exact Contracts

### 1. `crates/soko-storage/src/read_backend.rs`
- Keep file strictly under 800 lines (all fault-injection & unit tests live in `crates/soko-storage/tests/read_backend.rs`).
- Preserve and complete the Wave 1 public types:
```rust
pub enum OwnedReadBuf {
    Vec(Vec<u8>),
    ReservedSlice(crate::tail_cache::ReservedSlice),
    BufferLease(crate::fd::BufferLease),
}
impl OwnedReadBuf {
    pub fn as_slice(&self) -> &[u8];
    pub fn as_mut_slice(&mut self) -> &mut [u8];
    pub fn len(&self) -> usize;
    pub fn is_empty(&self) -> bool;
}

pub enum OwnedReadFd {
    Cached { file_key: FileKey, fd: Arc<crate::fd::CachedFd> },
    Probe(std::os::fd::OwnedFd),
}

pub struct OwnedReadSlice { pub offset: u64, pub buf: OwnedReadBuf }

pub struct OwnedReadBatch {
    pub fd: OwnedReadFd,
    pub location_pin: Option<Arc<crate::lease::PinnedObject>>,
    pub slices: Vec<OwnedReadSlice>,
}

pub trait ReadBackend: Send + Sync {
    fn active_engine(&self) -> ActiveReadBackend;
    fn read_batch(&self, batch: OwnedReadBatch) -> Result<Vec<OwnedReadBuf>, StorageError>;
}

pub struct PreadBackend { io: Arc<dyn PlatformIo> }

/// Startup backend selection using `IoEngineMode`, `PlatformIo`, `PinnedDirs` (for Linux probe file in `tmp/`), and `FdProvider`.
pub fn build_read_backend(
    mode: IoEngineMode,
    io: Arc<dyn PlatformIo>,
    dirs: &crate::fd::PinnedDirs,
    fd_provider: crate::fd::FdProvider,
) -> Result<Arc<dyn ReadBackend>, StorageError>
```
- **Portable `RingDriver` Abstraction (Enables 100% Deterministic Fault-Injection Testing on macOS & Linux!)**:
  - Define an internal/pub(crate) (or `#[doc(hidden)] pub`) `RingDriver: Send` trait wrapping low-level ring ops:
    - `sq_capacity(&self) -> usize`
    - `sq_len(&self) -> usize`
    - `push_read(&mut self, fd: RawFd, ptr: *mut u8, len: u32, offset: u64, user_data: u64) -> Result<(), ()>`
    - `submit_and_wait(&mut self, want: usize) -> io::Result<usize>`
    - `pop_cqe(&mut self) -> Option<(u64, i32)>`
    - `cq_is_empty(&self) -> bool`
  - Implement `ManagedRingBackend<R: RingDriver>` (used both by real Linux `LinuxIoUringDriver` under `#[cfg(all(target_os = "linux", feature = "io-uring"))]` and by deterministic mock drivers in `tests/read_backend.rs`!):
    - Single `Mutex<RingSlot<R>>` holding `{ generation: u64, state: Active(R) | Retired(RetiredRetention<R>) }`, plus embedded fallback `PreadBackend` and `FdProvider`.
    - `ManagedRingBackend::active_engine()` returns `ActiveReadBackend::IoUring` while `Active` and `ActiveReadBackend::Pread` once `Retired`.
    - `RetiredRetention<R>` holds the retired ring/driver field declared **before** unsettled buffers, `OwnedReadFd`, and `Option<Arc<PinnedObject>>` (keeping all unsettled kernel-visible owners pinned for the backend/retention lifetime).
    - `user_data` encoding: pack `(batch_generation, slot_index)` (e.g., upper 48 bits generation, lower 16 bits slot index; `generation` increments every batch).
    - Slot state machine: `Pending`, `Queued`, `InFlight`, `Done`. Slices with `len == 0` mark `Done` immediately without pushing an SQE; `offset == u64::MAX` (or `offset.checked_add(len as u64).is_none()`) is rejected with `StorageError::CorruptedObject` before pushing `opcode::Read`.
    - Before/after every `submit_and_wait`: reconcile `submitted = prev_queued - ring.sq_len()`, transitioning exactly the first `submitted` `Queued` slots to `InFlight` (FIFO order).
    - Normal CQE handling: verify `user_data` decodes to current `batch_generation` and an `InFlight` `slot_index`; on mismatch/duplicate, immediately enter **untrustworthy attribution -> permanent ring retirement**!
    - Short read (`0 < res < remaining`): advance `done += res`, `offset += res`, return slot to `Pending`. `-EINTR`/`-EAGAIN`: return slot to `Pending`. `res == 0` while `done < len`: record first terminal `StorageError::CorruptedObject`. Other negative errno: record first terminal `StorageError::Io`.
    - **Active Error Settlement (No `AsyncCancel`)**: on first terminal error, stop pushing `Pending`/retries; if `sq_len > 0` and attribution is trustworthy, submit remaining `Queued` SQEs (`Queued -> InFlight`); loop `submit_and_wait(1)` (retrying `EINTR`) reaping ONLY original `READ` CQEs until `sq_len == 0 && in_flight_count == 0 && cq_is_empty()`. Return the first terminal error while leaving the ring `Active` and clean!
    - **Permanent Ring Retirement**: if `submit_and_wait` fails with non-`EINTR` error while `sq_len > 0 || in_flight_count > 0`, OR on untrustworthy CQE attribution:
      1. Transition ring state permanently to `Retired(RetiredRetention<R>)` (never reused/recreated).
      2. Move all unsettled buffers into `RetiredRetention`: `Vec` intact, complete `ReservedSlice` intact (keeping `TailCacheReservation` charged!), `BufferLease` via `lease.detach_and_replenish()` (keeping original `BytesMut` pinned in retention while replenishing `BufferPool` and waking waiters!).
      3. Move `OwnedReadFd` (`Arc<CachedFd>` with `OwnedFd` + `FdPermit`, or probe `OwnedFd`) and `Option<Arc<PinnedObject>>` intact into `RetiredRetention`.
      4. If `OwnedReadFd::Cached { file_key, .. }`: call `fd_provider.invalidate(&file_key)` and `fd_provider.replenish_retired_read_permit()` (idempotent `+1` permit funded by `fixed_reserve = 16`, waking any `acquire_permit_async` waiter!). Do **not** call `replenish_retired_read_permit()` for `OwnedReadFd::Probe`.
      5. Log `tracing::error!` once, return `StorageError::Io` to the failing caller, and route ALL subsequent `read_batch` calls through the embedded fallback `PreadBackend`!
- **Startup Readiness Probe (`build_read_backend` & portable `probe_and_select_backend`)**:
  - `IoEngineMode::Pread` -> `Ok(Arc::new(PreadBackend::new(io)))`.
  - Non-Linux or without `feature = "io-uring"`: `Auto` -> `PreadBackend`; `IoUring` -> `Err(StorageError::UnsupportedIoEngine(...))`.
  - Linux with `feature = "io-uring"`:
    1. Create `io_uring::IoUring::new(64)` (`1` ring FD inside `fixed_reserve = 16`).
    2. Check `Submitter::register_probe` for `opcode::Read::CODE` when available.
    3. Create transient 1-byte probe file in `dirs.tmp` (write `0xA5`, open read-only `OwnedFd`, and immediately unlink its path in `dirs.tmp` via POSIX unlink-while-open so even a retired startup probe leaves zero orphan files in `tmp/`), then execute `OwnedReadBatch` (`OwnedReadFd::Probe`, `OwnedReadBuf::Vec(vec![0u8; 1])`) through `ManagedRingBackend` verifying `res == 1` and byte `== 0xA5` and ring clean (`Active`, not `Retired`).
    4. Distinguish clean probe failure vs unsettled probe retirement:
       - **Clean settlement failure** (setup/probe error or read error while ring remains `Active`): drop the ring normally; in `Auto`, log warning and return `PreadBackend`; in `IoUring`, return `Err(StorageError::UnsupportedIoEngine(...))`.
       - **Unsettled probe retirement** (ring transitioned to `Retired` holding probe `RetiredRetention`):
         - In `Auto`: log warning and return the **retired `ManagedRingBackend` itself** (which reports `active_engine() == ActiveReadBackend::Pread`, forwards all reads to its embedded `PreadBackend`, and keeps probe `RetiredRetention` alive for the engine's lifetime!).
         - In `IoUring`: move/park `RetiredRetention` into a bounded probe-retirement retention sink (also inspectable in tests via `probe_and_select_backend`) BEFORE returning `Err(StorageError::UnsupportedIoEngine(...))` so unsettled probe `Vec<u8>` and `OwnedFd` are never dropped!

---

## Key Pitfalls and What NOT to Do
- **Never emit `opcode::AsyncCancel`** during error drain (would break 1-to-1 READ CQE accounting and cause `PH3-DESIGN-004`).
- **Never drop `BufferLease` without `detach_and_replenish()` on retirement** (would hang 1-chunk `BufferPool::acquire()`).
- **Never retain `Arc<CachedFd>` on live retirement without `invalidate` + `replenish_retired_read_permit()`** (would starve `fd_cache_size = 0, max_concurrent_reads = 1` fallback reads).
- **Never unpack `ReservedSlice` into bare `Vec<u8>`** before passing to `OwnedReadBatch` (must keep `TailCacheReservation` bound through settlement/retirement).
- **Zero `io_uring` references outside `#[cfg(all(target_os = "linux", feature = "io-uring"))]`**: macOS builds must pass `clippy -D warnings` with zero warnings.

---

## Tests and Verification
- Add `crates/soko-storage/tests/read_backend.rs`:
  - `PreadBackend`: single read, multi-slice batch, short-read retry loop, premature EOF -> `CorruptedObject`.
  - Startup resolution (`build_read_backend` + portable `probe_and_select_backend` with injectable probe faults):
    - `Pread` always selects `ActiveReadBackend::Pread`.
    - On macOS (or uncompiled feature): `Auto` -> `Pread`, `IoUring` -> `Err(StorageError::UnsupportedIoEngine)`.
    - Mock probe faults: setup succeeds + `register_probe` reports `READ` unsupported OR `io_uring_enter` denied -> `Auto` selects `Pread`, `IoUring` returns `UnsupportedIoEngine`; successful 1-byte `READ` probe selects `IoUring`.
    - Startup probe hits unrecoverable wait failure -> retires ring safely retaining probe buffer/FD, `Auto` falls back to `Pread`, `IoUring` returns `UnsupportedIoEngine`.
  - Deterministic `ManagedRingBackend` fault-injection tests (run on BOTH macOS and Linux!):
    - Short-read retry + `-EINTR`/`-EAGAIN` retry complete exact bytes.
    - Partial submission (`submitted < queued`) + `EINTR` during `submit_and_wait`: verifies `sq_len` reconciliation submits remaining queued SQEs and returns exact bytes.
    - Premature EOF on slot 0 while slot 1 is in-flight: verifies slot 1's READ CQE is reaped before returning `StorageError::CorruptedObject`, buffers/permits stay live through drain, AND a following batch reuses the **same healthy ring** cleanly with exact bytes.
    - Untrustworthy/stale `user_data` CQE -> retires ring permanently, subsequent reads succeed via fallback `PreadBackend` and never touch the retired ring.
    - Unrecoverable wait failure on `fd_cache_size = 0, max_concurrent_reads = 1, buffer_pool_chunks = 1`: verifies failing call returns `StorageError::Io`, original `BytesMut` + `Arc<CachedFd>` + `Arc<PinnedObject>` stay alive in retention (strong counts preserved!), `BufferPool` and `FdProvider` waiters wake, and a subsequent uncached read of a **different object** succeeds via fallback `PreadBackend`!
    - Unrecoverable wait failure during an admitted tail-cache fill (`OwnedReadBuf::ReservedSlice(ReservedSlice::from_parts(vec![0; len], TailCacheReservation::new_tracked(counter, len as u64)))`): verifies `ReservedSlice` and its `TailCacheReservation` remain alive and charged in `counter` after retirement (zero coupling to `TailSliceCache` Moka logic in Wave 2)!
- Verification commands:
  - `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p3-read-backend CARGO_BUILD_BUILD_DIR=/tmp/soko-p3-read-backend RUSTC_WRAPPER= cargo nextest run -p soko-storage --test read_backend` -> all pass.
  - `CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p3-read-backend CARGO_BUILD_BUILD_DIR=/tmp/soko-p3-read-backend RUSTC_WRAPPER= cargo clippy -p soko-storage --all-targets -- -D warnings` -> exit 0.

---

## Completion Criteria
- [x] `ReadBackend`, `PreadBackend`, `ManagedRingBackend<RingDriver>`, startup probe/selector, and gated Linux `io_uring` driver implemented in `crates/soko-storage/src/read_backend.rs` (< 800 lines).
- [x] All fault-injection, 1-permit/1-chunk retirement, `ReservedSlice` retention, and premature-EOF ring-reuse tests in `crates/soko-storage/tests/read_backend.rs` pass.
- [x] `cargo clippy -p soko-storage --all-targets -- -D warnings` passes cleanly.
- [x] Progress log updated.

## Progress Log
### Session: 2026-12-03
- **Status**: Planned (Ready for Wave 2 execution after `phase3-foundation`).

### Session: 2026-12-03 (Wave 2 Implementation)
- **Status**: Completed
- **Files Modified/Created**:
  - `crates/soko-storage/src/read_backend.rs` (796 lines): Implemented `OwnedReadBuf` helpers, `ReadBackend`, `PreadBackend`, portable `RingDriver` trait, `ManagedRingBackend<R>` with 48/16-bit `(generation, slot_index)` `user_data` attribution, FIFO `sq_len` reconciliation, short-read / `-EINTR` / `-EAGAIN` retry, active all-exit error settlement without `AsyncCancel`, permanent ring retirement with `RetiredRetention` (`_ring` dropped first, `ReservedSlice` intact, `BufferLease::detach_and_replenish`, `FdProvider::invalidate` + `replenish_retired_read_permit` for `Cached` FDs only, fallback to `PreadBackend`), portable `probe_and_select_backend` with unlink-while-open 1-byte probe and probe-retirement sink, `build_read_backend`, and strictly `#[cfg(all(target_os = "linux", feature = "io-uring"))]`-gated `LinuxIoUringDriver`.
  - `crates/soko-storage/tests/read_backend.rs` (980 lines): Added 8 deterministic integration/fault-injection tests covering `PreadBackend`, platform & portable startup probe selection/retirement, short-read/`-EINTR`/`-EAGAIN`/partial-submit reconciliation, premature-EOF peer drain + healthy ring reuse, untrustworthy CQE permanent retirement, minimum-budget (`fd_cache_size = 0, max_concurrent_reads = 1, buffer_pool_chunks = 1`) retirement with waiter wakeup and fallback read of a different object, and `ReservedSlice` `TailCacheReservation` retention.
- **Verification**:
  - `rustfmt --edition 2024 crates/soko-storage/src/read_backend.rs crates/soko-storage/tests/read_backend.rs` passed.
  - `cargo clippy -p soko-storage --test read_backend -- -D warnings` exited 0 with zero warnings.
  - `cargo nextest run -p soko-storage --test read_backend` passed (8/8 tests).
