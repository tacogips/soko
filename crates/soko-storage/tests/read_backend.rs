use soko_storage::{
    ActiveReadBackend, CachedFd, FdProvider, FileKey, IoEngineMode, NativePlatformIo,
    ObjectLocation, ObjectMeta, PlatformIo, StorageError, SyncMode,
    fd::{BufferPool, PinnedDirs},
    lease::LeaseTable,
    read_backend::{
        ManagedRingBackend, OwnedReadBatch, OwnedReadBuf, OwnedReadFd, OwnedReadSlice,
        PreadBackend, ProcessSlot, ReadBackend, RingDriver, build_read_backend,
        probe_and_select_backend, probe_and_select_backend_with_slot,
        retired_probe_retention_count,
    },
    tail_cache::{ReservedSlice, TailCacheReservation},
};
use std::{
    collections::{BTreeMap, VecDeque},
    fs, io,
    os::fd::{AsFd, BorrowedFd, OwnedFd, RawFd},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering},
    },
    time::Duration,
};
use tempfile::TempDir;
struct ShortPreadIo {
    inner: NativePlatformIo,
    max_chunk: usize,
    inject_eintr_every: usize,
    calls: AtomicUsize,
}
impl ShortPreadIo {
    fn new(max_chunk: usize, inject_eintr_every: usize) -> Self {
        Self {
            inner: NativePlatformIo,
            max_chunk,
            inject_eintr_every,
            calls: AtomicUsize::new(0),
        }
    }
}
impl PlatformIo for ShortPreadIo {
    fn sync_file(&self, fd: BorrowedFd<'_>, mode: SyncMode) -> io::Result<()> {
        self.inner.sync_file(fd, mode)
    }
    fn sync_dir(&self, fd: BorrowedFd<'_>, mode: SyncMode) -> io::Result<()> {
        self.inner.sync_dir(fd, mode)
    }
    fn pread(&self, fd: BorrowedFd<'_>, buf: &mut [u8], offset: u64) -> io::Result<usize> {
        let call = self.calls.fetch_add(1, Ordering::Relaxed) + 1;
        if self.inject_eintr_every > 0 && call.is_multiple_of(self.inject_eintr_every) {
            return Err(io::Error::from(io::ErrorKind::Interrupted));
        }
        let capped = buf.len().min(self.max_chunk);
        self.inner.pread(fd, &mut buf[..capped], offset)
    }
    fn openat_read(&self, dir: BorrowedFd<'_>, name: &str) -> io::Result<OwnedFd> {
        self.inner.openat_read(dir, name)
    }
    fn openat_create_tmp(
        &self,
        dir: BorrowedFd<'_>,
        name: &str,
        cold_write: bool,
    ) -> io::Result<OwnedFd> {
        self.inner.openat_create_tmp(dir, name, cold_write)
    }
    fn renameat_into_shard(
        &self,
        tmp: BorrowedFd<'_>,
        name: &str,
        shard: BorrowedFd<'_>,
        blob: &str,
    ) -> io::Result<()> {
        self.inner.renameat_into_shard(tmp, name, shard, blob)
    }
    fn unlinkat_file(&self, dir: BorrowedFd<'_>, name: &str) -> io::Result<()> {
        self.inner.unlinkat_file(dir, name)
    }
    fn post_sync_cold_hint(&self, fd: BorrowedFd<'_>) -> io::Result<()> {
        self.inner.post_sync_cold_hint(fd)
    }
    fn copy_file_seam(
        &self,
        src: BorrowedFd<'_>,
        dst: BorrowedFd<'_>,
        len: u64,
    ) -> io::Result<u64> {
        self.inner.copy_file_seam(src, dst, len)
    }
}
struct MockSqe {
    fd: RawFd,
    ptr: *mut u8,
    len: u32,
    offset: u64,
    user_data: u64,
}
// SAFETY: MockSqe is only accessed under ManagedRingBackend's Mutex while the owning
// buffers remain pinned for the batch or in RetiredRetention.
unsafe impl Send for MockSqe {}
#[derive(Clone, Default)]
struct MockCounters {
    submit_calls: Arc<AtomicUsize>,
    pushed_sqes: Arc<AtomicUsize>,
    reaped_cqes: Arc<AtomicUsize>,
    dropped: Arc<AtomicBool>,
}
enum SubmitAction {
    /// Submit up to `max_submit` queued SQEs (or all if None), completing each with `max_chunk`
    /// bytes (or full len if None), releasing at most `release_cqes` completions immediately.
    Execute {
        max_submit: Option<usize>,
        max_chunk: Option<usize>,
        release_cqes: Option<usize>,
        return_eintr: bool,
    },
    /// Submit up to `max_submit` queued SQEs, then return a fatal error without completing them.
    SubmitAndFail { max_submit: usize, errno: i32 },
    /// Submit all queued SQEs, complete the first with `first_res` (e.g. 0 or -EINTR or -EAGAIN),
    /// and hold remaining in-flight CQEs for the next `submit_and_wait` call.
    FirstCqeResultHoldRest { first_res: i32 },
    /// Submit all queued SQEs and inject a bogus CQE with forged `user_data`.
    InjectUntrustworthyCqe { user_data: u64, res: i32 },
    /// Complete all currently held/in-flight SQEs cleanly.
    CompleteInFlight,
}
struct MockRingDriver {
    sq_cap: usize,
    sq: VecDeque<MockSqe>,
    in_flight: VecDeque<MockSqe>,
    cq: VecDeque<(u64, i32)>,
    script: VecDeque<SubmitAction>,
    counters: MockCounters,
}
impl MockRingDriver {
    fn new(sq_cap: usize, script: Vec<SubmitAction>) -> (Self, MockCounters) {
        let counters = MockCounters::default();
        (
            Self {
                sq_cap,
                sq: VecDeque::new(),
                in_flight: VecDeque::new(),
                cq: VecDeque::new(),
                script: script.into(),
                counters: counters.clone(),
            },
            counters,
        )
    }
    fn execute_sqe(sqe: &MockSqe, max_chunk: Option<usize>) -> i32 {
        let to_read = (sqe.len as usize).min(max_chunk.unwrap_or(usize::MAX));
        // SAFETY: Test driver holds exclusive access while the batch owns the buffer.
        let slice = unsafe { std::slice::from_raw_parts_mut(sqe.ptr, to_read) };
        let fd = unsafe { BorrowedFd::borrow_raw(sqe.fd) };
        match NativePlatformIo.pread(fd, slice, sqe.offset) {
            Ok(n) => i32::try_from(n).expect("read fits in i32"),
            Err(err) => -err.raw_os_error().unwrap_or(libc::EIO),
        }
    }
}
impl Drop for MockRingDriver {
    fn drop(&mut self) {
        self.counters.dropped.store(true, Ordering::Release);
    }
}
impl RingDriver for MockRingDriver {
    fn sq_capacity(&self) -> usize {
        self.sq_cap
    }
    fn sq_len(&mut self) -> usize {
        self.sq.len()
    }
    unsafe fn push_read(
        &mut self,
        fd: RawFd,
        ptr: *mut u8,
        len: u32,
        offset: u64,
        user_data: u64,
    ) -> Result<(), ()> {
        if self.sq.len() >= self.sq_cap {
            return Err(());
        }
        self.counters.pushed_sqes.fetch_add(1, Ordering::Relaxed);
        self.sq.push_back(MockSqe {
            fd,
            ptr,
            len,
            offset,
            user_data,
        });
        Ok(())
    }
    fn submit_and_wait(&mut self, _want: usize) -> io::Result<usize> {
        self.counters.submit_calls.fetch_add(1, Ordering::Relaxed);
        let action = self.script.pop_front().unwrap_or(SubmitAction::Execute {
            max_submit: None,
            max_chunk: None,
            release_cqes: None,
            return_eintr: false,
        });

        match action {
            SubmitAction::Execute {
                max_submit,
                max_chunk,
                release_cqes,
                return_eintr,
            } => {
                let limit = max_submit.unwrap_or(self.sq.len()).min(self.sq.len());
                for _ in 0..limit {
                    if let Some(sqe) = self.sq.pop_front() {
                        self.in_flight.push_back(sqe);
                    }
                }
                let to_release = release_cqes
                    .unwrap_or(self.in_flight.len())
                    .min(self.in_flight.len());
                for _ in 0..to_release {
                    if let Some(sqe) = self.in_flight.pop_front() {
                        let res = Self::execute_sqe(&sqe, max_chunk);
                        self.cq.push_back((sqe.user_data, res));
                    }
                }
                if return_eintr {
                    Err(io::Error::from(io::ErrorKind::Interrupted))
                } else {
                    Ok(limit)
                }
            }
            SubmitAction::SubmitAndFail { max_submit, errno } => {
                let limit = max_submit.min(self.sq.len());
                for _ in 0..limit {
                    if let Some(sqe) = self.sq.pop_front() {
                        self.in_flight.push_back(sqe);
                    }
                }
                Err(io::Error::from_raw_os_error(errno))
            }
            SubmitAction::FirstCqeResultHoldRest { first_res } => {
                let count = self.sq.len();
                while let Some(sqe) = self.sq.pop_front() {
                    self.in_flight.push_back(sqe);
                }
                if let Some(first) = self.in_flight.pop_front() {
                    self.cq.push_back((first.user_data, first_res));
                }
                Ok(count)
            }
            SubmitAction::InjectUntrustworthyCqe { user_data, res } => {
                let count = self.sq.len();
                while let Some(sqe) = self.sq.pop_front() {
                    self.in_flight.push_back(sqe);
                }
                self.cq.push_back((user_data, res));
                Ok(count)
            }
            SubmitAction::CompleteInFlight => {
                let count = self.sq.len();
                while let Some(sqe) = self.sq.pop_front() {
                    self.in_flight.push_back(sqe);
                }
                while let Some(sqe) = self.in_flight.pop_front() {
                    let res = Self::execute_sqe(&sqe, None);
                    self.cq.push_back((sqe.user_data, res));
                }
                Ok(count)
            }
        }
    }

    fn pop_cqe(&mut self) -> Option<(u64, i32)> {
        let cqe = self.cq.pop_front();
        if cqe.is_some() {
            self.counters.reaped_cqes.fetch_add(1, Ordering::Relaxed);
        }
        cqe
    }

    fn cq_is_empty(&mut self) -> bool {
        self.cq.is_empty()
    }
}

fn setup_dirs() -> (TempDir, PinnedDirs) {
    let dir = TempDir::new().expect("tempdir");
    let pinned = PinnedDirs::open(dir.path(), &NativePlatformIo, SyncMode::Relaxed)
        .expect("open pinned dirs");
    (dir, pinned)
}

fn write_test_blob(dirs: &PinnedDirs, name: &str, data: &[u8]) -> (FileKey, OwnedFd) {
    let write_fd = NativePlatformIo
        .openat_create_tmp(dirs.tmp.as_fd(), name, false)
        .expect("create test file");
    NativePlatformIo
        .pwrite_all(write_fd.as_fd(), data, 0)
        .expect("write test data");
    let read_fd = NativePlatformIo
        .openat_read(dirs.tmp.as_fd(), name)
        .expect("open test file");
    drop(write_fd);
    let mut id = [0u8; 16];
    let bytes = name.as_bytes();
    let copy_len = bytes.len().min(16);
    id[..copy_len].copy_from_slice(&bytes[..copy_len]);
    (FileKey::Blob(id), read_fd)
}

fn open_cached_blob(
    fd_provider: &FdProvider,
    dirs: &PinnedDirs,
    name: &str,
    data: &[u8],
) -> (FileKey, Arc<CachedFd>) {
    let (file_key, raw_fd) = write_test_blob(dirs, name, data);
    drop(raw_fd);
    let permit = fd_provider.try_acquire_permit().expect("acquire permit");
    let cached = fd_provider
        .open_with_permit(file_key, permit, &NativePlatformIo, dirs.tmp.as_fd(), name)
        .expect("open cached fd");
    (file_key, cached)
}

fn dummy_meta(file_key: FileKey, size: u64) -> Arc<ObjectMeta> {
    let location = match file_key {
        FileKey::Blob(blob_id) => ObjectLocation::Blob { blob_id },
        FileKey::Segment(segment_id) => ObjectLocation::Packed {
            segment_id,
            offset: 40,
            length: size,
        },
    };
    Arc::new(ObjectMeta {
        generation: 1,
        location,
        size,
        etag: "\"test\"".into(),
        last_modified: 0,
        content_type: "application/octet-stream".into(),
        user_meta: BTreeMap::new(),
        derived_source: None,
    })
}

fn probe_vec_batch(fd: OwnedFd, specs: &[(u64, usize)]) -> OwnedReadBatch {
    OwnedReadBatch {
        fd: OwnedReadFd::Probe(fd),
        location_pin: None,
        slices: specs
            .iter()
            .map(|&(offset, len)| OwnedReadSlice {
                offset,
                buf: OwnedReadBuf::Vec(vec![0u8; len]),
            })
            .collect(),
    }
}

#[test]
fn pread_backend_single_multi_short_read_and_premature_eof() {
    let (_tmp, dirs) = setup_dirs();
    let payload = b"0123456789abcdefXYZ";
    let (_, fd) = write_test_blob(&dirs, "pread-data", payload);

    let short_io = Arc::new(ShortPreadIo::new(3, 2));
    let backend = PreadBackend::new(short_io);
    assert_eq!(backend.active_engine(), ActiveReadBackend::Pread);

    // Multi-slice batch with empty slice, short-read retries, and EINTR retries.
    let out = backend
        .read_batch(probe_vec_batch(fd, &[(0, 7), (7, 0), (10, 9)]))
        .expect("pread batch succeeds");
    assert_eq!(out[0].as_slice(), b"0123456");
    assert!(out[1].is_empty());
    assert_eq!(out[2].as_slice(), b"abcdefXYZ");

    // Premature EOF returns CorruptedObject.
    let (_, fd_eof) = write_test_blob(&dirs, "pread-eof", b"short");
    let err = backend
        .read_batch(probe_vec_batch(fd_eof, &[(0, 10)]))
        .err()
        .expect("premature EOF must fail");
    assert!(matches!(err, StorageError::CorruptedObject));

    // Offset overflow returns CorruptedObject.
    let (_, fd_ovf) = write_test_blob(&dirs, "pread-ovf", b"abc");
    let err = backend
        .read_batch(probe_vec_batch(fd_ovf, &[(u64::MAX, 1)]))
        .err()
        .expect("offset overflow must fail");
    assert!(matches!(err, StorageError::CorruptedObject));
}

#[test]
fn startup_build_read_backend_platform_resolution() {
    let (_tmp, dirs) = setup_dirs();
    let io: Arc<dyn PlatformIo> = Arc::new(NativePlatformIo);
    let fd_provider = FdProvider::new(4);

    let pread = build_read_backend(
        IoEngineMode::Pread,
        Arc::clone(&io),
        &dirs,
        fd_provider.clone(),
    )
    .expect("pread mode always succeeds");
    assert_eq!(pread.active_engine(), ActiveReadBackend::Pread);

    #[cfg(not(all(target_os = "linux", feature = "io-uring")))]
    {
        let auto = build_read_backend(
            IoEngineMode::Auto,
            Arc::clone(&io),
            &dirs,
            fd_provider.clone(),
        )
        .expect("auto mode falls back to pread");
        assert_eq!(auto.active_engine(), ActiveReadBackend::Pread);

        let err = build_read_backend(IoEngineMode::IoUring, io, &dirs, fd_provider)
            .err()
            .expect("explicit io_uring must fail without linux+feature");
        assert!(matches!(err, StorageError::UnsupportedIoEngine(_)));
    }
}

#[test]
fn portable_startup_probe_selection_and_retirement() {
    let (tmp_dir, dirs) = setup_dirs();
    let io: Arc<dyn PlatformIo> = Arc::new(NativePlatformIo);
    let fd_provider = FdProvider::new(2);

    // 1. Setup error (e.g. register_probe reports READ unsupported): Auto -> Pread, IoUring -> Err.
    let auto_setup_err = probe_and_select_backend::<MockRingDriver, _>(
        IoEngineMode::Auto,
        Arc::clone(&io),
        &dirs,
        fd_provider.clone(),
        || Err(io::Error::new(io::ErrorKind::Unsupported, "no READ opcode")),
    )
    .expect("auto falls back on setup error");
    assert_eq!(auto_setup_err.active_engine(), ActiveReadBackend::Pread);

    let explicit_setup_err = probe_and_select_backend::<MockRingDriver, _>(
        IoEngineMode::IoUring,
        Arc::clone(&io),
        &dirs,
        fd_provider.clone(),
        || Err(io::Error::new(io::ErrorKind::Unsupported, "no READ opcode")),
    )
    .err()
    .expect("io_uring fails on setup error");
    assert!(matches!(
        explicit_setup_err,
        StorageError::UnsupportedIoEngine(_)
    ));

    // 2. Clean probe CQE error (-EPERM): ring dropped cleanly; Auto -> Pread, IoUring -> Err.
    let (driver_eperm, counters_eperm) = MockRingDriver::new(
        8,
        vec![SubmitAction::FirstCqeResultHoldRest {
            first_res: -libc::EPERM,
        }],
    );
    let auto_eperm = probe_and_select_backend(
        IoEngineMode::Auto,
        Arc::clone(&io),
        &dirs,
        fd_provider.clone(),
        || Ok(driver_eperm),
    )
    .expect("auto falls back on clean probe EPERM");
    assert_eq!(auto_eperm.active_engine(), ActiveReadBackend::Pread);
    assert!(
        counters_eperm.dropped.load(Ordering::Acquire),
        "cleanly settled failed probe ring must be dropped"
    );

    let (driver_eperm2, counters_eperm2) = MockRingDriver::new(
        8,
        vec![SubmitAction::FirstCqeResultHoldRest {
            first_res: -libc::EPERM,
        }],
    );
    let err_eperm = probe_and_select_backend(
        IoEngineMode::IoUring,
        Arc::clone(&io),
        &dirs,
        fd_provider.clone(),
        || Ok(driver_eperm2),
    )
    .err()
    .expect("io_uring fails on probe EPERM");
    assert!(matches!(err_eperm, StorageError::UnsupportedIoEngine(_)));
    assert!(counters_eperm2.dropped.load(Ordering::Acquire));

    // 3. Successful 1-byte READ probe selects IoUring and leaves zero files in tmp/.
    let (driver_ok, _counters_ok) = MockRingDriver::new(8, vec![]);
    let selected = probe_and_select_backend(
        IoEngineMode::Auto,
        Arc::clone(&io),
        &dirs,
        fd_provider.clone(),
        || Ok(driver_ok),
    )
    .expect("probe succeeds");
    assert_eq!(selected.active_engine(), ActiveReadBackend::IoUring);
    assert_eq!(
        fs::read_dir(tmp_dir.path().join("tmp"))
            .expect("read tmp")
            .count(),
        0,
        "probe file must be unlinked immediately"
    );

    drop(selected);
    // 4. Unrecoverable wait failure during startup probe -> retires ring safely, retains probe
    //    resources, does NOT touch FdProvider permits, and leaves zero files in tmp/.
    let permits_before = fd_provider.available_permits();
    let (driver_retire_auto, counters_retire_auto) = MockRingDriver::new(
        8,
        vec![SubmitAction::SubmitAndFail {
            max_submit: 1,
            errno: libc::EIO,
        }],
    );
    let auto_retired = probe_and_select_backend_with_slot(
        IoEngineMode::Auto,
        Arc::clone(&io),
        &dirs,
        fd_provider.clone(),
        || Ok(driver_retire_auto),
        Arc::new(ProcessSlot::new()),
    )
    .expect("auto returns retired fallback backend");
    assert_eq!(auto_retired.active_engine(), ActiveReadBackend::Pread);
    assert!(
        !counters_retire_auto.dropped.load(Ordering::Acquire),
        "retired probe driver/buffer/fd must stay alive in returned fallback backend"
    );
    assert_eq!(
        fd_provider.available_permits(),
        permits_before,
        "probe retirement must not replenish FdProvider permits"
    );
    assert_eq!(
        fs::read_dir(tmp_dir.path().join("tmp"))
            .expect("read tmp")
            .count(),
        0
    );

    // Fallback reads through the retired startup backend must succeed via PreadBackend.
    let (_, test_fd) = write_test_blob(&dirs, "after-probe-retire", b"hello-fallback");
    let out = auto_retired
        .read_batch(OwnedReadBatch {
            fd: OwnedReadFd::Probe(test_fd),
            location_pin: None,
            slices: vec![OwnedReadSlice {
                offset: 0,
                buf: OwnedReadBuf::Vec(vec![0u8; 14]),
            }],
        })
        .expect("fallback read after probe retirement succeeds");
    assert_eq!(out[0].as_slice(), b"hello-fallback");

    // In explicit IoUring mode, unsettled probe retirement parks retention in sink before erroring.
    let sink_before = retired_probe_retention_count();
    let (driver_retire_explicit, counters_retire_explicit) = MockRingDriver::new(
        8,
        vec![SubmitAction::SubmitAndFail {
            max_submit: 1,
            errno: libc::EIO,
        }],
    );
    let err_retired = probe_and_select_backend_with_slot(
        IoEngineMode::IoUring,
        Arc::clone(&io),
        &dirs,
        fd_provider.clone(),
        || Ok(driver_retire_explicit),
        Arc::new(ProcessSlot::new()),
    )
    .err()
    .expect("explicit io_uring must fail on retired probe");
    assert!(matches!(err_retired, StorageError::UnsupportedIoEngine(_)));
    assert_eq!(retired_probe_retention_count(), sink_before + 1);
    assert!(
        !counters_retire_explicit.dropped.load(Ordering::Acquire),
        "unsettled probe retention must remain parked and not dropped"
    );
    assert_eq!(fd_provider.available_permits(), permits_before);
}

#[test]
fn managed_ring_short_read_eintr_eagain_and_partial_submit() {
    let (_tmp, dirs) = setup_dirs();
    let payload = b"abcdefghijklmnopqrstuvwxyz0123456789";
    let (_, fd) = write_test_blob(&dirs, "ring-retries", payload);

    let (driver, counters) = MockRingDriver::new(
        4,
        vec![
            // Partial submit: submit only 1 of 2 queued SQEs, return EINTR without completing.
            SubmitAction::Execute {
                max_submit: Some(1),
                max_chunk: Some(4),
                release_cqes: Some(0),
                return_eintr: true,
            },
            // Submit remaining 1 queued SQE; complete first in-flight with -EAGAIN and hold 2nd.
            SubmitAction::FirstCqeResultHoldRest {
                first_res: -libc::EAGAIN,
            },
            // Complete the held 2nd in-flight SQE with short chunk (4 bytes) and re-pushed 1st with -EINTR.
            SubmitAction::Execute {
                max_submit: Some(1),
                max_chunk: Some(4),
                release_cqes: Some(1),
                return_eintr: false,
            },
            SubmitAction::FirstCqeResultHoldRest {
                first_res: -libc::EINTR,
            },
            // Finish remaining bytes in 5-byte short chunks.
            SubmitAction::Execute {
                max_submit: None,
                max_chunk: Some(5),
                release_cqes: None,
                return_eintr: false,
            },
            SubmitAction::Execute {
                max_submit: None,
                max_chunk: Some(5),
                release_cqes: None,
                return_eintr: false,
            },
            SubmitAction::Execute {
                max_submit: None,
                max_chunk: None,
                release_cqes: None,
                return_eintr: false,
            },
        ],
    );

    let backend = ManagedRingBackend::try_new_with_slot(
        Arc::new(ProcessSlot::new()),
        || Ok(driver),
        Arc::new(PreadBackend::new(Arc::new(NativePlatformIo))),
        Arc::new(FdProvider::new(2)),
    )
    .expect("construct ring");
    let out = backend
        .read_batch(probe_vec_batch(fd, &[(0, 12), (20, 10)]))
        .expect("retries and partial submit succeed");
    assert_eq!(out[0].as_slice(), &payload[0..12]);
    assert_eq!(out[1].as_slice(), &payload[20..30]);
    assert!(!backend.is_retired());
    assert_eq!(backend.active_engine(), ActiveReadBackend::IoUring);
    assert!(counters.reaped_cqes.load(Ordering::Relaxed) >= 4);
}

#[test]
fn managed_ring_premature_eof_drains_peer_and_reuses_healthy_ring() {
    let (_tmp, dirs) = setup_dirs();
    let payload = b"0123456789ABCDEF";
    let (_, fd1) = write_test_blob(&dirs, "eof-drain-1", payload);
    let (_, fd2) = write_test_blob(&dirs, "eof-drain-2", payload);

    // SQ capacity = 2, batch has 2 slices.
    // - First submit submits Slot 0 and Slot 1; Slot 0 returns res == 0 (premature EOF),
    //   while Slot 1 remains InFlight.
    // - Active error settlement MUST reap Slot 1 before returning
    //   CorruptedObject.
    // - Next batch MUST reuse the same healthy ring cleanly.
    let (driver, counters) = MockRingDriver::new(
        2,
        vec![
            SubmitAction::FirstCqeResultHoldRest { first_res: 0 },
            SubmitAction::CompleteInFlight,
            SubmitAction::Execute {
                max_submit: None,
                max_chunk: None,
                release_cqes: None,
                return_eintr: false,
            },
        ],
    );

    let backend = ManagedRingBackend::try_new_with_slot(
        Arc::new(ProcessSlot::new()),
        || Ok(driver),
        Arc::new(PreadBackend::new(Arc::new(NativePlatformIo))),
        Arc::new(FdProvider::new(2)),
    )
    .expect("construct ring");

    let err = backend
        .read_batch(probe_vec_batch(fd1, &[(0, 4), (4, 4)]))
        .err()
        .expect("premature EOF must return CorruptedObject");
    assert!(matches!(err, StorageError::CorruptedObject));
    assert_eq!(
        counters.pushed_sqes.load(Ordering::Relaxed),
        2,
        "both admitted slots were submitted"
    );
    assert_eq!(
        counters.reaped_cqes.load(Ordering::Relaxed),
        2,
        "in-flight peer slot 1 CQE must be reaped before returning error"
    );
    assert!(!backend.is_retired());
    assert_eq!(backend.active_engine(), ActiveReadBackend::IoUring);

    // Following batch reuses the exact same healthy ring.
    let out = backend
        .read_batch(probe_vec_batch(fd2, &[(2, 8)]))
        .expect("subsequent batch on same healthy ring succeeds");
    assert_eq!(out[0].as_slice(), &payload[2..10]);
    assert_eq!(counters.pushed_sqes.load(Ordering::Relaxed), 3);
    assert_eq!(counters.reaped_cqes.load(Ordering::Relaxed), 3);
}

#[test]
fn managed_ring_untrustworthy_cqe_retires_permanently_and_falls_back() {
    let (_tmp, dirs) = setup_dirs();
    let payload = b"trust-but-verify-cqe";
    let (_, fd1) = write_test_blob(&dirs, "stale-cqe-1", payload);
    let (_, fd2) = write_test_blob(&dirs, "stale-cqe-2", payload);

    // Forged user_data with wrong generation (gen = 999, slot = 0).
    let (driver, counters) = MockRingDriver::new(
        4,
        vec![SubmitAction::InjectUntrustworthyCqe {
            user_data: (999u64 << 16),
            res: 4,
        }],
    );

    let backend = ManagedRingBackend::try_new_with_slot(
        Arc::new(ProcessSlot::new()),
        || Ok(driver),
        Arc::new(PreadBackend::new(Arc::new(NativePlatformIo))),
        Arc::new(FdProvider::new(2)),
    )
    .expect("construct ring");

    let err = backend
        .read_batch(probe_vec_batch(fd1, &[(0, 4)]))
        .err()
        .expect("untrustworthy CQE must fail and retire ring");
    assert!(matches!(err, StorageError::Io(_)));
    assert!(backend.is_retired());
    assert_eq!(backend.active_engine(), ActiveReadBackend::Pread);
    let submits_at_retire = counters.submit_calls.load(Ordering::Relaxed);

    // Subsequent read routes to fallback PreadBackend and never touches retired ring.
    let out = backend
        .read_batch(probe_vec_batch(fd2, &[(6, 10)]))
        .expect("fallback pread succeeds after retirement");
    assert_eq!(out[0].as_slice(), &payload[6..16]);
    assert_eq!(
        counters.submit_calls.load(Ordering::Relaxed),
        submits_at_retire,
        "retired ring must never be touched again"
    );
}

#[tokio::test]
async fn managed_ring_retirement_under_min_budget_replenishes_pool_and_fd_permit() {
    let (_tmp, dirs) = setup_dirs();
    let payload_a = b"object-a-payload-data";
    let payload_b = b"object-b-different-data";

    // Minimum budget: fd_cache_size = 0, max_concurrent_reads = 1, buffer_pool_chunks = 1.
    let fd_provider = FdProvider::with_cache(0, 1);
    let buffer_pool = BufferPool::new(1, 64);
    let leases = LeaseTable::default();

    let (key_a, cached_a) = open_cached_blob(&fd_provider, &dirs, "obj-a", payload_a);
    let (_, raw_b) = write_test_blob(&dirs, "obj-b", payload_b);
    drop(raw_b);
    let key_b = FileKey::Blob([0xBB; 16]);

    // Pin object A and mark pending reclamation so we can verify retention keeps lease alive.
    let pin_a = Arc::new(leases.pin(dummy_meta(key_a, payload_a.len() as u64)));
    leases.mark_pending(key_a);
    assert!(!leases.can_reclaim(key_a));

    let cached_a_ref = Arc::clone(&cached_a);
    let pin_a_ref = Arc::clone(&pin_a);

    // Acquire the sole BufferLease and size it to read payload_a.
    let mut lease_a = buffer_pool.acquire().expect("acquire sole buffer lease");
    lease_a.resize(payload_a.len(), 0);
    assert!(
        buffer_pool.try_acquire().expect("try_acquire").is_none(),
        "buffer pool must be exhausted"
    );
    assert_eq!(
        fd_provider.available_permits(),
        0,
        "fd provider must be exhausted"
    );

    // Spawn an async FD waiter and a blocking BufferPool waiter before triggering retirement.
    let fd_waiter_provider = fd_provider.clone();
    let fd_waiter = tokio::spawn(async move {
        fd_waiter_provider
            .acquire_permit_async(Duration::from_secs(3))
            .await
    });

    let pool_waiter_pool = buffer_pool.clone();
    let pool_acquired = Arc::new(Mutex::new(None));
    let pool_acquired_bg = Arc::clone(&pool_acquired);
    let pool_waiter = std::thread::spawn(move || {
        let lease = pool_waiter_pool
            .acquire()
            .expect("buffer pool waiter must wake after detach_and_replenish");
        *pool_acquired_bg.lock().expect("lock") = Some(lease);
    });

    // Give waiters a moment to park on the semaphore/condvar.
    tokio::time::sleep(Duration::from_millis(25)).await;

    let (driver, _counters) = MockRingDriver::new(
        4,
        vec![SubmitAction::SubmitAndFail {
            max_submit: 1,
            errno: libc::EIO,
        }],
    );
    let backend = Arc::new(
        ManagedRingBackend::try_new_with_slot(
            Arc::new(ProcessSlot::new()),
            || Ok(driver),
            Arc::new(PreadBackend::new(Arc::new(NativePlatformIo))),
            Arc::new(fd_provider.clone()),
        )
        .expect("construct ring"),
    );

    let err = backend
        .read_batch(OwnedReadBatch {
            fd: OwnedReadFd::Cached {
                file_key: key_a,
                fd: cached_a,
            },
            location_pin: Some(pin_a),
            slices: vec![OwnedReadSlice {
                offset: 0,
                buf: OwnedReadBuf::BufferLease(lease_a),
            }],
        })
        .err()
        .expect("unrecoverable wait failure must return StorageError::Io");
    assert!(matches!(err, StorageError::Io(_)));
    assert!(backend.is_retired());
    assert_eq!(backend.active_engine(), ActiveReadBackend::Pread);

    // Strong counts and location pin stay alive in RetiredRetention.
    assert_eq!(
        Arc::strong_count(&cached_a_ref),
        2,
        "CachedFd must remain alive in RetiredRetention"
    );
    assert_eq!(
        Arc::strong_count(&pin_a_ref),
        2,
        "PinnedObject must remain alive in RetiredRetention"
    );
    drop(cached_a_ref);
    drop(pin_a_ref);
    assert!(
        !leases.can_reclaim(key_a),
        "retired LocationLease must continue preventing reclamation"
    );

    // Both waiters must wake promptly.
    let permit_b = fd_waiter
        .await
        .expect("fd waiter join")
        .expect("fd waiter must acquire replenished permit");
    pool_waiter.join().expect("pool waiter thread join");
    let mut lease_b = pool_acquired
        .lock()
        .expect("lock")
        .take()
        .expect("pool waiter acquired replacement lease");
    lease_b.resize(payload_b.len(), 0);

    // Subsequent uncached read of a DIFFERENT object succeeds via fallback PreadBackend!
    let cached_b = fd_provider
        .open_with_permit(
            key_b,
            permit_b,
            &NativePlatformIo,
            dirs.tmp.as_fd(),
            "obj-b",
        )
        .expect("open object B with replenished permit");
    let out = backend
        .read_batch(OwnedReadBatch {
            fd: OwnedReadFd::Cached {
                file_key: key_b,
                fd: cached_b,
            },
            location_pin: None,
            slices: vec![OwnedReadSlice {
                offset: 0,
                buf: OwnedReadBuf::BufferLease(lease_b),
            }],
        })
        .expect("fallback read of object B must succeed");
    assert_eq!(out[0].as_slice(), payload_b);
}

#[test]
fn managed_ring_retirement_retains_reserved_slice_and_keeps_tail_budget_charged() {
    let (_tmp, dirs) = setup_dirs();
    let payload = b"tail-cache-slice-data";
    let fd_provider = FdProvider::with_cache(2, 2);
    let (file_key, cached_fd) = open_cached_blob(&fd_provider, &dirs, "tail-obj", payload);

    let accounted_bytes = Arc::new(AtomicU64::new(0));
    let len = payload.len();
    let reservation = TailCacheReservation::new_tracked(Arc::clone(&accounted_bytes), len as u64);
    let reserved_slice = ReservedSlice::from_parts(vec![0u8; len], reservation);
    assert_eq!(accounted_bytes.load(Ordering::Acquire), len as u64);

    let (driver, _counters) = MockRingDriver::new(
        4,
        vec![SubmitAction::SubmitAndFail {
            max_submit: 1,
            errno: libc::EIO,
        }],
    );
    let backend = ManagedRingBackend::try_new_with_slot(
        Arc::new(ProcessSlot::new()),
        || Ok(driver),
        Arc::new(PreadBackend::new(Arc::new(NativePlatformIo))),
        Arc::new(fd_provider.clone()),
    )
    .expect("construct ring");

    let err = backend
        .read_batch(OwnedReadBatch {
            fd: OwnedReadFd::Cached {
                file_key,
                fd: cached_fd,
            },
            location_pin: None,
            slices: vec![OwnedReadSlice {
                offset: 0,
                buf: OwnedReadBuf::ReservedSlice(reserved_slice),
            }],
        })
        .err()
        .expect("unrecoverable wait failure must retire ring");
    assert!(matches!(err, StorageError::Io(_)));
    assert!(backend.is_retired());
    assert_eq!(
        accounted_bytes.load(Ordering::Acquire),
        len as u64,
        "ReservedSlice and TailCacheReservation must remain alive and charged after retirement"
    );
    assert!(
        fd_provider.get_cached(&file_key).is_none(),
        "retired CachedFd must be invalidated from moka cache"
    );

    // The retired ring and its kernel-visible reservation remain parked after backend drop.
    drop(backend);
    assert_eq!(accounted_bytes.load(Ordering::Acquire), len as u64);
}
