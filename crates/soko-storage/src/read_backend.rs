use std::{
    collections::VecDeque,
    io,
    os::fd::{AsFd, AsRawFd, BorrowedFd, OwnedFd, RawFd},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
};

use bytes::BytesMut;

pub use crate::read_backend_slot::ProcessSlot;
use crate::{
    config::{ActiveReadBackend, IoEngineMode, StorageError},
    fd::{BufferLease, BufferPoolReplenishToken, CachedFd, FdProvider, PinnedDirs},
    lease::{FileKey, PinnedObject},
    platform::PlatformIo,
    read_backend_slot::{self, PROCESS_IO_URING_STATE, ProcessIoUringLease},
    tail_cache::ReservedSlice,
};

const GEN_MASK: u64 = (1u64 << 48) - 1;
const PROBE_BYTE: u8 = 0xA5;

static PROBE_SEQ: AtomicU64 = AtomicU64::new(1);

pub enum OwnedReadBuf {
    Vec(Vec<u8>),
    ReservedSlice(ReservedSlice),
    BufferLease(BufferLease),
}

impl OwnedReadBuf {
    #[must_use]
    pub fn as_slice(&self) -> &[u8] {
        match self {
            Self::Vec(buf) => buf.as_slice(),
            Self::ReservedSlice(slice) => slice.as_slice(),
            Self::BufferLease(lease) => lease.as_ref(),
        }
    }
    pub fn as_mut_slice(&mut self) -> &mut [u8] {
        match self {
            Self::Vec(buf) => buf.as_mut_slice(),
            Self::ReservedSlice(slice) => slice.as_mut_slice(),
            Self::BufferLease(lease) => &mut lease[..],
        }
    }
    #[must_use]
    pub fn len(&self) -> usize {
        self.as_slice().len()
    }
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }
}

pub enum OwnedReadFd {
    Cached {
        file_key: FileKey,
        fd: Arc<CachedFd>,
    },
    Probe(OwnedFd),
}

impl OwnedReadFd {
    fn as_fd(&self) -> BorrowedFd<'_> {
        match self {
            Self::Cached { fd, .. } => fd.fd.as_fd(),
            Self::Probe(fd) => fd.as_fd(),
        }
    }
    fn as_raw_fd(&self) -> RawFd {
        match self {
            Self::Cached { fd, .. } => fd.fd.as_raw_fd(),
            Self::Probe(fd) => fd.as_raw_fd(),
        }
    }
}

pub struct OwnedReadSlice {
    pub offset: u64,
    pub buf: OwnedReadBuf,
}

pub struct OwnedReadBatch {
    pub fd: OwnedReadFd,
    pub location_pin: Option<Arc<PinnedObject>>,
    pub slices: Vec<OwnedReadSlice>,
}

pub trait ReadBackend: Send + Sync {
    fn active_engine(&self) -> ActiveReadBackend;
    fn read_batch(&self, batch: OwnedReadBatch) -> Result<Vec<OwnedReadBuf>, StorageError>;
}

#[derive(Clone)]
pub struct PreadBackend {
    io: Arc<dyn PlatformIo>,
}

impl PreadBackend {
    #[must_use]
    pub fn new(io: Arc<dyn PlatformIo>) -> Self {
        Self { io }
    }
}

impl ReadBackend for PreadBackend {
    fn active_engine(&self) -> ActiveReadBackend {
        ActiveReadBackend::Pread
    }

    fn read_batch(&self, batch: OwnedReadBatch) -> Result<Vec<OwnedReadBuf>, StorageError> {
        let fd = batch.fd.as_fd();
        let mut out = Vec::with_capacity(batch.slices.len());
        for mut slice in batch.slices {
            let mut offset = slice.offset;
            let buf = slice.buf.as_mut_slice();
            if offset == u64::MAX || offset.checked_add(buf.len() as u64).is_none() {
                return Err(StorageError::CorruptedObject);
            }
            let mut done = 0usize;
            while done < buf.len() {
                let n = match self.io.pread(fd, &mut buf[done..], offset) {
                    Ok(n) => n,
                    Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
                    Err(err) => return Err(StorageError::Io(err)),
                };
                if n == 0 {
                    return Err(StorageError::CorruptedObject);
                }
                done += n;
                offset = offset
                    .checked_add(n as u64)
                    .ok_or(StorageError::CorruptedObject)?;
            }
            out.push(slice.buf);
        }
        Ok(out)
    }
}

#[doc(hidden)]
pub trait RingDriver: Send + 'static {
    fn sq_capacity(&self) -> usize;
    fn sq_len(&mut self) -> usize;
    /// # Safety
    /// Caller guarantees `ptr..ptr+len` remains valid, exclusively accessible to the kernel,
    /// and unmoved until the corresponding CQE is reaped or the ring is permanently retired.
    #[allow(clippy::result_unit_err)]
    unsafe fn push_read(
        &mut self,
        fd: RawFd,
        ptr: *mut u8,
        len: u32,
        offset: u64,
        user_data: u64,
    ) -> Result<(), ()>;
    fn submit_and_wait(&mut self, want: usize) -> io::Result<usize>;
    fn pop_cqe(&mut self) -> Option<(u64, i32)>;
    fn cq_is_empty(&mut self) -> bool;
}

#[cfg_attr(
    not(test),
    expect(
        dead_code,
        reason = "retained solely to keep unsettled kernel-visible allocations alive"
    )
)]
enum RetiredBuf {
    Vec(Vec<u8>),
    ReservedSlice(ReservedSlice),
    DetachedLease(BytesMut),
}

fn retire_buf(buf: OwnedReadBuf, tokens: &mut Vec<BufferPoolReplenishToken>) -> RetiredBuf {
    match buf {
        OwnedReadBuf::Vec(vec) => RetiredBuf::Vec(vec),
        OwnedReadBuf::ReservedSlice(slice) => RetiredBuf::ReservedSlice(slice),
        OwnedReadBuf::BufferLease(lease) => {
            let (buffer, token) = lease.detach_without_replenish();
            tokens.push(token);
            RetiredBuf::DetachedLease(buffer)
        }
    }
}

/// Holds a permanently retired ring driver and all unsettled kernel-visible owners.
///
/// Field drop order is significant: `_ring` is declared first so the ring descriptor is closed
/// before any retained buffers, file descriptor, or location pin are ever dropped.
struct RetiredRetention<R> {
    _ring: R,
    _bufs: Vec<RetiredBuf>,
    _fd: OwnedReadFd,
    _location_pin: Option<Arc<PinnedObject>>,
}

#[cfg(test)]
pub(crate) fn audit_retention<R: RingDriver>(
    pointers: [usize; 3],
    raw_fd: RawFd,
    pin: usize,
) -> bool {
    read_backend_slot::inspect_parked::<RetiredRetention<R>>(|retained| {
        let mut found = [false; 3];
        for buf in &retained._bufs {
            match buf {
                RetiredBuf::Vec(value) => found[0] |= value.as_ptr() as usize == pointers[0],
                RetiredBuf::DetachedLease(value) => {
                    found[1] |= value.as_ptr() as usize == pointers[1]
                }
                RetiredBuf::ReservedSlice(value) => {
                    found[2] |= value.as_slice().as_ptr() as usize == pointers[2]
                }
            }
        }
        found.into_iter().all(|value| value)
            && retained._fd.as_raw_fd() == raw_fd
            && retained
                ._location_pin
                .as_ref()
                .is_some_and(|value| Arc::as_ptr(value) as usize == pin)
    })
}

enum RingState<R> {
    Active(R),
    Retired,
    Transitioning,
}

struct RingSlot<R> {
    generation: u64,
    state: RingState<R>,
    lease: ProcessIoUringLease,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SlotState {
    Pending,
    Queued,
    InFlight,
    Done,
}

struct ReadSlot {
    offset: u64,
    done: usize,
    buf: OwnedReadBuf,
    state: SlotState,
}

enum RingExecOutcome {
    Completed,
    SettledError(StorageError),
    Retire { err: io::Error, untrustworthy: bool },
}

struct BatchGuard<'a, R: RingDriver> {
    backend: &'a ManagedRingBackend<R>,
    ring: &'a mut RingSlot<R>,
    slots: Option<Vec<ReadSlot>>,
    fd: Option<OwnedReadFd>,
    location_pin: Option<Arc<PinnedObject>>,
    armed: bool,
}

impl<R: RingDriver> BatchGuard<'_, R> {
    fn retire(&mut self, untrustworthy: bool, err: &io::Error) {
        let Some(slots) = self.slots.take() else {
            return;
        };
        let Some(fd) = self.fd.take() else { return };
        let key = self.backend.retire_ring(
            self.ring,
            slots,
            fd,
            self.location_pin.take(),
            untrustworthy,
            err,
        );
        self.armed = false;
        if let Some(key) = key {
            self.backend.fd_provider.invalidate(&key);
            self.backend.fd_provider.replenish_retired_read_permit();
        }
    }
}

impl<R: RingDriver> Drop for BatchGuard<'_, R> {
    fn drop(&mut self) {
        if self.armed {
            self.retire(true, &io::Error::other("io_uring batch unwound"));
        }
    }
}

#[inline]
fn encode_user_data(generation: u64, slot_index: usize) -> u64 {
    ((generation & GEN_MASK) << 16) | (slot_index as u64 & 0xFFFF)
}

#[inline]
fn decode_user_data(user_data: u64) -> (u64, usize) {
    (user_data >> 16, (user_data & 0xFFFF) as usize)
}

#[doc(hidden)]
pub struct ManagedRingBackend<R: RingDriver> {
    slot: Mutex<RingSlot<R>>,
    retired: AtomicBool,
    fallback: Arc<PreadBackend>,
    fd_provider: Arc<FdProvider>,
}

impl<R: RingDriver> ManagedRingBackend<R> {
    pub fn try_new<F>(
        create_driver: F,
        fallback: Arc<PreadBackend>,
        fd_provider: Arc<FdProvider>,
    ) -> Result<Self, StorageError>
    where
        F: FnOnce() -> io::Result<R>,
    {
        Self::try_new_with_slot(
            Arc::clone(&PROCESS_IO_URING_STATE),
            create_driver,
            fallback,
            fd_provider,
        )
    }

    pub fn try_new_with_slot<F>(
        slot: Arc<ProcessSlot>,
        create_driver: F,
        fallback: Arc<PreadBackend>,
        fd_provider: Arc<FdProvider>,
    ) -> Result<Self, StorageError>
    where
        F: FnOnce() -> io::Result<R>,
    {
        let lease = slot.acquire().ok_or_else(|| {
            StorageError::UnsupportedIoEngine("io_uring process slot unavailable".into())
        })?;
        let ring = create_driver().map_err(StorageError::Io)?;
        Ok(Self {
            slot: Mutex::new(RingSlot {
                generation: 0,
                state: RingState::Active(ring),
                lease,
            }),
            retired: AtomicBool::new(false),
            fallback,
            fd_provider,
        })
    }

    #[must_use]
    pub fn is_retired(&self) -> bool {
        self.retired.load(Ordering::Acquire)
    }

    fn retire_ring(
        &self,
        guard: &mut RingSlot<R>,
        slots: Vec<ReadSlot>,
        fd: OwnedReadFd,
        location_pin: Option<Arc<PinnedObject>>,
        untrustworthy: bool,
        err: &io::Error,
    ) -> Option<FileKey> {
        let prev = std::mem::replace(&mut guard.state, RingState::Transitioning);
        let ring = match prev {
            RingState::Active(ring) => ring,
            RingState::Retired => {
                guard.state = RingState::Retired;
                return None;
            }
            RingState::Transitioning => {
                unreachable!("ring state cannot be Transitioning on entry to retire_ring");
            }
        };

        guard.lease.retire();
        let mut retired_bufs = Vec::new();
        let mut tokens = Vec::new();
        for slot in slots {
            retired_bufs.push(retire_buf(slot.buf, &mut tokens));
        }

        let cached_key = match &fd {
            OwnedReadFd::Cached { file_key, .. } => Some(*file_key),
            OwnedReadFd::Probe(_) => None,
        };

        guard.state = RingState::Retired;
        read_backend_slot::park(RetiredRetention {
            _ring: ring,
            _bufs: retired_bufs,
            _fd: fd,
            _location_pin: location_pin,
        });
        self.retired.store(true, Ordering::Release);
        for token in tokens {
            token.replenish();
        }
        tracing::error!(
            %err,
            untrustworthy,
            "io_uring read backend permanently retired; routing subsequent reads to pread"
        );
        cached_key
    }
}

fn retire_msg(msg: &'static str, untrustworthy: bool) -> RingExecOutcome {
    RingExecOutcome::Retire {
        err: io::Error::other(msg),
        untrustworthy,
    }
}

fn execute_on_ring<R: RingDriver>(
    ring: &mut R,
    raw_fd: RawFd,
    batch_gen: u64,
    slots: &mut [ReadSlot],
) -> RingExecOutcome {
    if ring.sq_len() != 0 || !ring.cq_is_empty() {
        return retire_msg("io_uring ring not clean at batch start", true);
    }

    let sq_capacity = ring.sq_capacity();
    if sq_capacity == 0 {
        return retire_msg("io_uring submission queue capacity is zero", false);
    }

    let mut queued_fifo: VecDeque<usize> = VecDeque::with_capacity(sq_capacity.min(slots.len()));
    let mut in_flight_count: usize = 0;
    let mut first_error: Option<StorageError> = None;

    loop {
        if first_error.is_none() {
            for (idx, slot) in slots.iter_mut().enumerate() {
                if slot.state != SlotState::Pending {
                    continue;
                }
                if ring.sq_len() >= sq_capacity {
                    break;
                }
                let remaining = slot.buf.len() - slot.done;
                let chunk_len = u32::try_from(remaining).unwrap_or(u32::MAX);
                let ptr = slot.buf.as_mut_slice()[slot.done..].as_mut_ptr();
                let user_data = encode_user_data(batch_gen, idx);
                // SAFETY: `slot.buf` is heap-allocated and owned for the lifetime of this batch
                // (or moved intact into `RetiredRetention` on retirement), `raw_fd` and
                // `location_pin` stay pinned identically, and `ptr..ptr+chunk_len` is in-bounds.
                match unsafe { ring.push_read(raw_fd, ptr, chunk_len, slot.offset, user_data) } {
                    Ok(()) => {
                        slot.state = SlotState::Queued;
                        queued_fifo.push_back(idx);
                    }
                    Err(()) => break,
                }
            }
        }

        let has_pending =
            first_error.is_none() && slots.iter().any(|slot| slot.state == SlotState::Pending);
        if !has_pending && queued_fifo.is_empty() && in_flight_count == 0 {
            if ring.sq_len() != 0 || !ring.cq_is_empty() {
                return retire_msg(
                    "io_uring unexpected queue entries after batch completion",
                    true,
                );
            }
            return match first_error {
                Some(err) => RingExecOutcome::SettledError(err),
                None => RingExecOutcome::Completed,
            };
        }

        if !queued_fifo.is_empty() || ring.cq_is_empty() {
            let want = usize::from(ring.cq_is_empty());
            let prev_queued = queued_fifo.len();
            let submit_res = ring.submit_and_wait(want);
            let after_sq_len = ring.sq_len();
            if after_sq_len > prev_queued {
                return retire_msg("io_uring submission queue length grew unexpectedly", true);
            }
            let submitted = prev_queued - after_sq_len;
            for _ in 0..submitted {
                let Some(idx) = queued_fifo.pop_front() else {
                    return retire_msg("io_uring FIFO queue underflow", true);
                };
                slots[idx].state = SlotState::InFlight;
                in_flight_count += 1;
            }

            match submit_res {
                Ok(0) if submitted == 0 && want > 0 && ring.cq_is_empty() => {
                    return retire_msg("io_uring submit_and_wait returned zero progress", false);
                }
                Ok(_) => {}
                Err(err) if err.kind() == io::ErrorKind::Interrupted => {}
                Err(err) => {
                    if !queued_fifo.is_empty() || in_flight_count > 0 || !ring.cq_is_empty() {
                        let untrustworthy = queued_fifo.is_empty() && in_flight_count == 0;
                        return RingExecOutcome::Retire { err, untrustworthy };
                    }
                    return RingExecOutcome::SettledError(StorageError::Io(err));
                }
            }
        }

        while let Some((user_data, cqe_res)) = ring.pop_cqe() {
            let (cqe_gen, idx) = decode_user_data(user_data);
            if cqe_gen != batch_gen || idx >= slots.len() || slots[idx].state != SlotState::InFlight
            {
                return retire_msg("io_uring untrustworthy CQE attribution", true);
            }
            in_flight_count -= 1;

            if first_error.is_some() {
                slots[idx].state = SlotState::Done;
                continue;
            }

            if cqe_res > 0 {
                let n = usize::try_from(cqe_res).unwrap_or(usize::MAX);
                let remaining = slots[idx].buf.len() - slots[idx].done;
                if n > remaining {
                    return retire_msg("io_uring CQE byte count exceeded requested length", true);
                }
                slots[idx].done += n;
                let Some(next_offset) = slots[idx].offset.checked_add(n as u64) else {
                    return retire_msg("io_uring offset overflow", true);
                };
                slots[idx].offset = next_offset;
                slots[idx].state = if slots[idx].done == slots[idx].buf.len() {
                    SlotState::Done
                } else {
                    SlotState::Pending
                };
            } else if cqe_res == 0 {
                slots[idx].state = SlotState::Done;
                first_error = Some(StorageError::CorruptedObject);
            } else {
                let Some(errno) = cqe_res.checked_neg() else {
                    slots[idx].state = SlotState::Done;
                    first_error = Some(StorageError::Io(io::Error::other(
                        "io_uring invalid negative CQE result",
                    )));
                    continue;
                };
                if errno == libc::EINTR || errno == libc::EAGAIN {
                    slots[idx].state = SlotState::Pending;
                } else {
                    slots[idx].state = SlotState::Done;
                    first_error = Some(StorageError::Io(io::Error::from_raw_os_error(errno)));
                }
            }
        }
    }
}

impl<R: RingDriver> ReadBackend for ManagedRingBackend<R> {
    fn active_engine(&self) -> ActiveReadBackend {
        if self.retired.load(Ordering::Acquire) {
            ActiveReadBackend::Pread
        } else {
            ActiveReadBackend::IoUring
        }
    }

    fn read_batch(&self, batch: OwnedReadBatch) -> Result<Vec<OwnedReadBuf>, StorageError> {
        if self.retired.load(Ordering::Acquire) || batch.slices.len() > usize::from(u16::MAX) {
            return self.fallback.read_batch(batch);
        }

        let mut slots = Vec::with_capacity(batch.slices.len());
        let mut any_non_empty = false;
        for slice in batch.slices {
            if slice.offset == u64::MAX
                || slice.offset.checked_add(slice.buf.len() as u64).is_none()
            {
                return Err(StorageError::CorruptedObject);
            }
            let state = if slice.buf.is_empty() {
                SlotState::Done
            } else {
                any_non_empty = true;
                SlotState::Pending
            };
            slots.push(ReadSlot {
                offset: slice.offset,
                done: 0,
                buf: slice.buf,
                state,
            });
        }

        if !any_non_empty {
            return Ok(slots.into_iter().map(|slot| slot.buf).collect());
        }

        let raw_fd = batch.fd.as_raw_fd();
        let mut guard = self
            .slot
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);

        if matches!(guard.state, RingState::Retired)
            || matches!(&guard.state, RingState::Active(ring) if slots.len() > ring.sq_capacity())
        {
            drop(guard);
            let fallback_batch = OwnedReadBatch {
                fd: batch.fd,
                location_pin: batch.location_pin,
                slices: slots
                    .into_iter()
                    .map(|slot| OwnedReadSlice {
                        offset: slot.offset,
                        buf: slot.buf,
                    })
                    .collect(),
            };
            return self.fallback.read_batch(fallback_batch);
        }

        guard.generation = guard.generation.wrapping_add(1);
        let batch_gen = guard.generation & GEN_MASK;

        let mut batch_guard = BatchGuard {
            backend: self,
            ring: &mut guard,
            slots: Some(slots),
            fd: Some(batch.fd),
            location_pin: batch.location_pin,
            armed: true,
        };
        let outcome = match &mut batch_guard.ring.state {
            RingState::Active(ring) => execute_on_ring(
                ring,
                raw_fd,
                batch_gen,
                batch_guard.slots.as_mut().expect("armed batch owns slots"),
            ),
            RingState::Retired | RingState::Transitioning => {
                unreachable!("checked ring is Active before execution")
            }
        };

        match outcome {
            RingExecOutcome::Completed => {
                batch_guard.armed = false;
                Ok(batch_guard
                    .slots
                    .take()
                    .unwrap_or_default()
                    .into_iter()
                    .map(|slot| slot.buf)
                    .collect())
            }
            RingExecOutcome::SettledError(err) => {
                batch_guard.armed = false;
                Err(err)
            }
            RingExecOutcome::Retire { err, untrustworthy } => {
                batch_guard.retire(untrustworthy, &err);
                Err(StorageError::Io(err))
            }
        }
    }
}

fn create_probe_fd(io: &dyn PlatformIo, dirs: &PinnedDirs) -> io::Result<OwnedFd> {
    let seq = PROBE_SEQ.fetch_add(1, Ordering::Relaxed);
    let pid = std::process::id();
    let probe_name = format!("probe-io-uring-{pid}-{seq}.tmp");
    let write_fd = io.openat_create_tmp(dirs.tmp.as_fd(), &probe_name, false)?;
    let write_res = io.pwrite_all(write_fd.as_fd(), &[PROBE_BYTE], 0);
    if let Err(err) = write_res {
        drop(write_fd);
        let _ = io.unlinkat_file(dirs.tmp.as_fd(), &probe_name);
        return Err(err);
    }
    let read_res = io.openat_read(dirs.tmp.as_fd(), &probe_name);
    drop(write_fd);
    let _ = io.unlinkat_file(dirs.tmp.as_fd(), &probe_name);
    read_res
}

#[doc(hidden)]
#[must_use]
pub fn retired_probe_retention_count() -> usize {
    read_backend_slot::parked_count()
}

fn fallback_or_unsupported(
    mode: IoEngineMode,
    io: Arc<dyn PlatformIo>,
    reason: String,
) -> Result<Arc<dyn ReadBackend>, StorageError> {
    match mode {
        IoEngineMode::Auto => {
            tracing::warn!(%reason, "io_uring unavailable; falling back to pread");
            Ok(Arc::new(PreadBackend::new(io)))
        }
        IoEngineMode::IoUring => Err(StorageError::UnsupportedIoEngine(reason)),
        IoEngineMode::Pread => Ok(Arc::new(PreadBackend::new(io))),
    }
}

#[doc(hidden)]
pub fn probe_and_select_backend<R, F>(
    mode: IoEngineMode,
    io: Arc<dyn PlatformIo>,
    dirs: &PinnedDirs,
    fd_provider: FdProvider,
    create_driver: F,
) -> Result<Arc<dyn ReadBackend>, StorageError>
where
    R: RingDriver,
    F: FnOnce() -> io::Result<R>,
{
    probe_and_select_backend_with_slot(
        mode,
        io,
        dirs,
        fd_provider,
        create_driver,
        Arc::clone(&PROCESS_IO_URING_STATE),
    )
}

#[doc(hidden)]
pub fn probe_and_select_backend_with_slot<R, F>(
    mode: IoEngineMode,
    io: Arc<dyn PlatformIo>,
    dirs: &PinnedDirs,
    fd_provider: FdProvider,
    create_driver: F,
    slot: Arc<ProcessSlot>,
) -> Result<Arc<dyn ReadBackend>, StorageError>
where
    R: RingDriver,
    F: FnOnce() -> io::Result<R>,
{
    if mode == IoEngineMode::Pread {
        return Ok(Arc::new(PreadBackend::new(io)));
    }

    let backend = match ManagedRingBackend::try_new_with_slot(
        slot,
        create_driver,
        Arc::new(PreadBackend::new(Arc::clone(&io))),
        Arc::new(fd_provider),
    ) {
        Ok(backend) => backend,
        Err(err) => {
            return fallback_or_unsupported(
                mode,
                io,
                format!("io_uring setup probe failed: {err}"),
            );
        }
    };

    let probe_fd = match create_probe_fd(io.as_ref(), dirs) {
        Ok(fd) => fd,
        Err(err) => {
            drop(backend);
            return fallback_or_unsupported(
                mode,
                io,
                format!("io_uring probe file preparation failed: {err}"),
            );
        }
    };

    let probe_batch = OwnedReadBatch {
        fd: OwnedReadFd::Probe(probe_fd),
        location_pin: None,
        slices: vec![OwnedReadSlice {
            offset: 0,
            buf: OwnedReadBuf::Vec(vec![0u8; 1]),
        }],
    };
    let probe_result = backend.read_batch(probe_batch);

    match probe_result {
        Ok(bufs)
            if bufs.len() == 1 && bufs[0].as_slice() == [PROBE_BYTE] && !backend.is_retired() =>
        {
            Ok(Arc::new(backend))
        }
        _ if backend.is_retired() => match mode {
            IoEngineMode::Auto => {
                tracing::warn!(
                    "io_uring startup probe retired ring; keeping retired fallback backend"
                );
                Ok(Arc::new(backend))
            }
            IoEngineMode::IoUring => {
                drop(backend);
                Err(StorageError::UnsupportedIoEngine(
                    "io_uring startup probe retired ring before settlement".into(),
                ))
            }
            IoEngineMode::Pread => unreachable!("handled above"),
        },
        Ok(_) => {
            drop(backend);
            fallback_or_unsupported(
                mode,
                io,
                "io_uring startup probe returned mismatched byte".into(),
            )
        }
        Err(err) => {
            drop(backend);
            fallback_or_unsupported(
                mode,
                io,
                format!("io_uring startup probe read failed: {err}"),
            )
        }
    }
}

#[cfg(all(target_os = "linux", feature = "io-uring"))]
struct LinuxIoUringDriver {
    ring: io_uring::IoUring,
    sq_capacity: usize,
}

#[cfg(all(target_os = "linux", feature = "io-uring"))]
impl LinuxIoUringDriver {
    fn new() -> io::Result<Self> {
        use io_uring::{IoUring, Probe, opcode};

        let mut ring = IoUring::new(64)?;
        let mut probe = Probe::new();
        match ring.submitter().register_probe(&mut probe) {
            Ok(()) => {
                if !probe.is_supported(opcode::Read::CODE) {
                    return Err(io::Error::new(
                        io::ErrorKind::Unsupported,
                        "IORING_OP_READ is not supported by kernel",
                    ));
                }
            }
            Err(err) if matches!(err.raw_os_error(), Some(libc::EINVAL | libc::ENOSYS)) => {}
            Err(err) => return Err(err),
        }
        let sq_capacity = ring.submission().capacity();
        Ok(Self { ring, sq_capacity })
    }
}

#[cfg(all(target_os = "linux", feature = "io-uring"))]
impl RingDriver for LinuxIoUringDriver {
    fn sq_capacity(&self) -> usize {
        self.sq_capacity
    }
    fn sq_len(&mut self) -> usize {
        self.ring.submission().len()
    }
    unsafe fn push_read(
        &mut self,
        fd: RawFd,
        ptr: *mut u8,
        len: u32,
        offset: u64,
        user_data: u64,
    ) -> Result<(), ()> {
        use io_uring::{opcode, types};

        let sqe = opcode::Read::new(types::Fd(fd), ptr, len)
            .offset(offset)
            .build()
            .user_data(user_data);
        // SAFETY: Caller guarantees buffer, fd, and location pin remain valid until CQE reap
        // or permanent ring retirement.
        unsafe { self.ring.submission().push(&sqe) }.map_err(|_| ())
    }
    fn submit_and_wait(&mut self, want: usize) -> io::Result<usize> {
        self.ring.submit_and_wait(want)
    }
    fn pop_cqe(&mut self) -> Option<(u64, i32)> {
        self.ring
            .completion()
            .next()
            .map(|cqe| (cqe.user_data(), cqe.result()))
    }
    fn cq_is_empty(&mut self) -> bool {
        self.ring.completion().is_empty()
    }
}

/// Startup backend selection using `IoEngineMode`, `PlatformIo`, `PinnedDirs`
/// (for the Linux probe file in `tmp/`), and `FdProvider`.
pub fn build_read_backend(
    mode: IoEngineMode,
    io: Arc<dyn PlatformIo>,
    dirs: &PinnedDirs,
    fd_provider: FdProvider,
) -> Result<Arc<dyn ReadBackend>, StorageError> {
    if mode == IoEngineMode::Pread {
        return Ok(Arc::new(PreadBackend::new(io)));
    }
    #[cfg(all(target_os = "linux", feature = "io-uring"))]
    {
        probe_and_select_backend(mode, io, dirs, fd_provider, LinuxIoUringDriver::new)
    }
    #[cfg(not(all(target_os = "linux", feature = "io-uring")))]
    {
        let _ = (dirs, fd_provider);
        fallback_or_unsupported(
            mode,
            io,
            "io_uring read backend requires Linux with the io-uring feature enabled".into(),
        )
    }
}
