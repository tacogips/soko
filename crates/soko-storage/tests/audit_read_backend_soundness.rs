use soko_storage::{
    ActiveReadBackend, FdProvider, IoEngineMode, NativePlatformIo, PlatformIo, StorageError,
    SyncMode,
    fd::{BufferPool, PinnedDirs},
    read_backend::{
        ManagedRingBackend, OwnedReadBatch, OwnedReadBuf, OwnedReadFd, OwnedReadSlice,
        PreadBackend, ProcessSlot, ReadBackend, RingDriver, probe_and_select_backend_with_slot,
        retired_probe_retention_count,
    },
};
use std::{
    io::{self, Write},
    os::fd::RawFd,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};

struct IdleRing;

struct StrayRing(bool);
impl RingDriver for StrayRing {
    fn sq_capacity(&self) -> usize {
        2
    }
    fn sq_len(&mut self) -> usize {
        0
    }
    unsafe fn push_read(&mut self, _: RawFd, _: *mut u8, _: u32, _: u64, _: u64) -> Result<(), ()> {
        Err(())
    }
    fn submit_and_wait(&mut self, _: usize) -> io::Result<usize> {
        self.0 = true;
        Err(io::Error::other("injected error with stray CQE"))
    }
    fn pop_cqe(&mut self) -> Option<(u64, i32)> {
        None
    }
    fn cq_is_empty(&mut self) -> bool {
        !self.0
    }
}

#[test]
fn stray_completion_on_failed_submit_retires_batch() {
    let backend = ManagedRingBackend::try_new_with_slot(
        Arc::new(ProcessSlot::new()),
        || Ok(StrayRing(false)),
        Arc::new(PreadBackend::new(Arc::new(NativePlatformIo))),
        Arc::new(FdProvider::new(1)),
    )
    .unwrap();
    let before = retired_probe_retention_count();
    assert!(backend.read_batch(batch(1)).is_err());
    assert!(backend.is_retired());
    assert!(retired_probe_retention_count() > before);
}

#[test]
fn constructor_slot_is_held_before_driver_creation() {
    let slot = Arc::new(ProcessSlot::new());
    let (entered_tx, entered_rx) = std::sync::mpsc::channel();
    let (release_tx, release_rx) = std::sync::mpsc::channel();
    let thread_slot = Arc::clone(&slot);
    let worker = std::thread::spawn(move || {
        ManagedRingBackend::try_new_with_slot(
            thread_slot,
            || {
                entered_tx.send(()).unwrap();
                release_rx.recv().unwrap();
                Ok(IdleRing)
            },
            Arc::new(PreadBackend::new(Arc::new(NativePlatformIo))),
            Arc::new(FdProvider::new(1)),
        )
        .unwrap()
    });
    entered_rx.recv().unwrap();
    let calls = AtomicUsize::new(0);
    let contender = ManagedRingBackend::try_new_with_slot(
        Arc::clone(&slot),
        || {
            calls.fetch_add(1, Ordering::SeqCst);
            Ok(IdleRing)
        },
        Arc::new(PreadBackend::new(Arc::new(NativePlatformIo))),
        Arc::new(FdProvider::new(1)),
    );
    assert!(matches!(
        contender,
        Err(StorageError::UnsupportedIoEngine(_))
    ));
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    release_tx.send(()).unwrap();
    drop(worker.join().unwrap());
    assert!(
        ManagedRingBackend::try_new_with_slot(
            slot,
            || Ok(IdleRing),
            Arc::new(PreadBackend::new(Arc::new(NativePlatformIo))),
            Arc::new(FdProvider::new(1))
        )
        .is_ok()
    );
}
impl RingDriver for IdleRing {
    fn sq_capacity(&self) -> usize {
        2
    }
    fn sq_len(&mut self) -> usize {
        0
    }
    unsafe fn push_read(&mut self, _: RawFd, _: *mut u8, _: u32, _: u64, _: u64) -> Result<(), ()> {
        Err(())
    }
    fn submit_and_wait(&mut self, _: usize) -> io::Result<usize> {
        Ok(0)
    }
    fn pop_cqe(&mut self) -> Option<(u64, i32)> {
        None
    }
    fn cq_is_empty(&mut self) -> bool {
        true
    }
}

struct PanicRing(Arc<AtomicUsize>);
impl RingDriver for PanicRing {
    fn sq_capacity(&self) -> usize {
        2
    }
    fn sq_len(&mut self) -> usize {
        0
    }
    unsafe fn push_read(&mut self, _: RawFd, _: *mut u8, _: u32, _: u64, _: u64) -> Result<(), ()> {
        self.0.fetch_add(1, Ordering::SeqCst);
        panic!("injected panic after pointer acceptance")
    }
    fn submit_and_wait(&mut self, _: usize) -> io::Result<usize> {
        Ok(0)
    }
    fn pop_cqe(&mut self) -> Option<(u64, i32)> {
        None
    }
    fn cq_is_empty(&mut self) -> bool {
        true
    }
}

fn batch(slice_count: usize) -> OwnedReadBatch {
    let mut file = tempfile::tempfile().unwrap();
    file.write_all(b"abcdef").unwrap();
    OwnedReadBatch {
        fd: OwnedReadFd::Probe(file.into()),
        location_pin: None,
        slices: (0..slice_count)
            .map(|offset| OwnedReadSlice {
                offset: offset as u64,
                buf: OwnedReadBuf::Vec(vec![0; 1]),
            })
            .collect(),
    }
}

#[test]
fn oversized_batch_uses_pread_without_submitting_pointers() {
    let calls = Arc::new(AtomicUsize::new(0));
    let backend = ManagedRingBackend::try_new_with_slot(
        Arc::new(ProcessSlot::new()),
        || Ok(PanicRing(Arc::clone(&calls))),
        Arc::new(PreadBackend::new(Arc::new(NativePlatformIo))),
        Arc::new(FdProvider::new(1)),
    )
    .unwrap();
    let result = backend.read_batch(batch(3)).unwrap();
    assert_eq!(
        result.iter().map(|b| b.as_slice()[0]).collect::<Vec<_>>(),
        b"abc"
    );
    assert_eq!(calls.load(Ordering::SeqCst), 0);
}

#[test]
fn panic_after_pointer_acceptance_parks_batch_and_retires_slot() {
    let slot = Arc::new(ProcessSlot::new());
    let calls = Arc::new(AtomicUsize::new(0));
    let fallback = Arc::new(PreadBackend::new(Arc::new(NativePlatformIo)));
    let backend = ManagedRingBackend::try_new_with_slot(
        Arc::clone(&slot),
        || Ok(PanicRing(Arc::clone(&calls))),
        Arc::clone(&fallback),
        Arc::new(FdProvider::new(1)),
    )
    .unwrap();
    let before = retired_probe_retention_count();
    assert!(
        std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| backend.read_batch(batch(2))))
            .is_err()
    );
    assert!(backend.is_retired());
    assert!(retired_probe_retention_count() > before);
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    assert_eq!(backend.read_batch(batch(1)).unwrap()[0].as_slice(), b"a");
    drop(backend);
    assert!(matches!(
        ManagedRingBackend::try_new_with_slot(
            slot,
            || {
                calls.fetch_add(1, Ordering::SeqCst);
                Ok(PanicRing(Arc::clone(&calls)))
            },
            fallback,
            Arc::new(FdProvider::new(1))
        ),
        Err(StorageError::UnsupportedIoEngine(_))
    ));
    assert_eq!(calls.load(Ordering::SeqCst), 1);
}

#[test]
fn slot_excludes_construction_and_is_released_on_clean_drop() {
    let slot = Arc::new(ProcessSlot::new());
    let calls = Arc::new(AtomicUsize::new(0));
    let fallback = Arc::new(PreadBackend::new(Arc::new(NativePlatformIo)));
    let first = ManagedRingBackend::try_new_with_slot(
        Arc::clone(&slot),
        || Ok(IdleRing),
        fallback.clone(),
        Arc::new(FdProvider::new(1)),
    )
    .unwrap();
    let second = ManagedRingBackend::try_new_with_slot(
        Arc::clone(&slot),
        || {
            calls.fetch_add(1, Ordering::SeqCst);
            Ok(IdleRing)
        },
        fallback.clone(),
        Arc::new(FdProvider::new(1)),
    );
    assert!(matches!(second, Err(StorageError::UnsupportedIoEngine(_))));
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    drop(first);
    assert!(
        ManagedRingBackend::try_new_with_slot(
            slot,
            || Ok(IdleRing),
            fallback,
            Arc::new(FdProvider::new(1))
        )
        .is_ok()
    );
}

#[test]
fn detached_buffer_is_not_replenished_until_token_is_used() {
    let pool = BufferPool::new(1, 32);
    let lease = pool.acquire().unwrap();
    let (original, token) = lease.detach_without_replenish();
    assert!(pool.try_acquire().unwrap().is_none());
    token.replenish();
    assert!(pool.try_acquire().unwrap().is_some());
    drop(original);
}

struct FourSlotPanicRing;
impl RingDriver for FourSlotPanicRing {
    fn sq_capacity(&self) -> usize {
        4
    }
    fn sq_len(&mut self) -> usize {
        0
    }
    unsafe fn push_read(&mut self, _: RawFd, _: *mut u8, _: u32, _: u64, _: u64) -> Result<(), ()> {
        panic!("pointer accepted before panic")
    }
    fn submit_and_wait(&mut self, _: usize) -> io::Result<usize> {
        Ok(0)
    }
    fn pop_cqe(&mut self) -> Option<(u64, i32)> {
        None
    }
    fn cq_is_empty(&mut self) -> bool {
        true
    }
}

#[tokio::test]
async fn minimum_budget_waiters_observe_parked_batch_before_replenishment() {
    use soko_storage::{
        FileKey, ObjectLocation, ObjectMeta,
        lease::LeaseTable,
        tail_cache::{ReservedSlice, TailCacheReservation},
    };
    use std::{
        collections::BTreeMap, fs::File, os::fd::AsFd, sync::atomic::AtomicU64, time::Duration,
    };

    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("a"), b"abc").unwrap();
    std::fs::write(dir.path().join("b"), b"xyz").unwrap();
    let dir_fd = File::open(dir.path()).unwrap();
    let provider = Arc::new(FdProvider::with_cache(0, 1));
    let key_a = FileKey::Blob([1; 16]);
    let key_b = FileKey::Blob([2; 16]);
    let fd = provider
        .open_with_permit(
            key_a,
            provider.try_acquire_permit().unwrap(),
            &NativePlatformIo,
            dir_fd.as_fd(),
            "a",
        )
        .unwrap();
    let weak_fd = Arc::downgrade(&fd);
    let leases = LeaseTable::default();
    let pin = Arc::new(leases.pin(Arc::new(ObjectMeta {
        generation: 1,
        location: ObjectLocation::Blob { blob_id: [1; 16] },
        size: 3,
        etag: "test".into(),
        last_modified: 0,
        content_type: String::new(),
        user_meta: BTreeMap::new(),
        derived_source: None,
    })));
    let weak_pin = Arc::downgrade(&pin);
    let accounted = Arc::new(AtomicU64::new(0));
    let reserved = ReservedSlice::from_parts(
        vec![0; 1],
        TailCacheReservation::new_tracked(Arc::clone(&accounted), 1),
    );
    let pool = BufferPool::new(1, 8);
    let mut buffer = pool.acquire().unwrap();
    buffer.resize(1, 0);
    let original = buffer.as_ptr() as usize;
    assert!(pool.try_acquire().unwrap().is_none());
    assert!(provider.try_acquire_permit().is_none());
    let before = retired_probe_retention_count();
    let (ready_tx, ready_rx) = std::sync::mpsc::channel();
    let waiter_pool = pool.clone();
    let pool_fd = weak_fd.clone();
    let pool_pin = weak_pin.clone();
    let pool_accounted = Arc::clone(&accounted);
    let pool_waiter = std::thread::spawn(move || {
        ready_tx.send(()).unwrap();
        let lease = waiter_pool.acquire().unwrap();
        assert!(retired_probe_retention_count() > before);
        assert!(pool_fd.upgrade().is_some() && pool_pin.upgrade().is_some());
        assert_eq!(pool_accounted.load(Ordering::SeqCst), 1);
        assert_ne!(lease.as_ptr() as usize, original);
        lease
    });
    ready_rx.recv().unwrap();
    let waiter_provider = Arc::clone(&provider);
    let fd_waiter = tokio::spawn(async move {
        let permit = waiter_provider
            .acquire_permit_async(Duration::from_secs(10))
            .await
            .unwrap();
        assert!(retired_probe_retention_count() > before);
        assert!(weak_fd.upgrade().is_some() && weak_pin.upgrade().is_some());
        assert_eq!(accounted.load(Ordering::SeqCst), 1);
        permit
    });
    tokio::task::yield_now().await;
    let backend = ManagedRingBackend::try_new_with_slot(
        Arc::new(ProcessSlot::new()),
        || Ok(FourSlotPanicRing),
        Arc::new(PreadBackend::new(Arc::new(NativePlatformIo))),
        Arc::clone(&provider),
    )
    .unwrap();
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        backend.read_batch(OwnedReadBatch {
            fd: OwnedReadFd::Cached {
                file_key: key_a,
                fd,
            },
            location_pin: Some(pin),
            slices: vec![
                OwnedReadSlice {
                    offset: 0,
                    buf: OwnedReadBuf::BufferLease(buffer),
                },
                OwnedReadSlice {
                    offset: 1,
                    buf: OwnedReadBuf::Vec(vec![0; 1]),
                },
                OwnedReadSlice {
                    offset: 2,
                    buf: OwnedReadBuf::ReservedSlice(reserved),
                },
            ],
        })
    }));
    assert!(result.is_err());
    let permit = fd_waiter.await.unwrap();
    let mut buffer = pool_waiter.join().unwrap();
    buffer.resize(3, 0);
    let fd_b = provider
        .open_with_permit(key_b, permit, &NativePlatformIo, dir_fd.as_fd(), "b")
        .unwrap();
    let output = backend
        .read_batch(OwnedReadBatch {
            fd: OwnedReadFd::Cached {
                file_key: key_b,
                fd: fd_b,
            },
            location_pin: None,
            slices: vec![OwnedReadSlice {
                offset: 0,
                buf: OwnedReadBuf::BufferLease(buffer),
            }],
        })
        .unwrap();
    assert_eq!(output[0].as_slice(), b"xyz");
}

#[derive(Default)]
struct ProbeThenRetireRing {
    queued: Option<u64>,
    completion: Option<u64>,
    submitted: usize,
}

impl RingDriver for ProbeThenRetireRing {
    fn sq_capacity(&self) -> usize {
        2
    }
    fn sq_len(&mut self) -> usize {
        usize::from(self.queued.is_some())
    }
    unsafe fn push_read(
        &mut self,
        _: RawFd,
        ptr: *mut u8,
        len: u32,
        _: u64,
        user_data: u64,
    ) -> Result<(), ()> {
        if self.queued.is_some() || len == 0 {
            return Err(());
        }
        // SAFETY: the backend promises a writable buffer of `len` bytes until settlement.
        unsafe { ptr.write(0xA5) };
        self.queued = Some(user_data);
        Ok(())
    }
    fn submit_and_wait(&mut self, _: usize) -> io::Result<usize> {
        let queued = self.queued.take().expect("a request is queued");
        self.submitted += 1;
        if self.submitted == 1 {
            self.completion = Some(queued);
            Ok(1)
        } else {
            Err(io::Error::other("unsettled read"))
        }
    }
    fn pop_cqe(&mut self) -> Option<(u64, i32)> {
        self.completion.take().map(|id| (id, 1))
    }
    fn cq_is_empty(&mut self) -> bool {
        self.completion.is_none()
    }
}

#[test]
fn probe_selection_respects_active_clean_release_and_retired_slot() {
    let dir = tempfile::tempdir().unwrap();
    let dirs =
        Arc::new(PinnedDirs::open(dir.path(), &NativePlatformIo, SyncMode::Relaxed).unwrap());
    let io: Arc<dyn PlatformIo> = Arc::new(NativePlatformIo);
    let slot = Arc::new(ProcessSlot::new());
    let (entered_tx, entered_rx) = std::sync::mpsc::channel();
    let (release_tx, release_rx) = std::sync::mpsc::channel();
    let thread_slot = Arc::clone(&slot);
    let thread_dirs = Arc::clone(&dirs);
    let thread_io = Arc::clone(&io);
    let first = std::thread::spawn(move || {
        probe_and_select_backend_with_slot(
            IoEngineMode::IoUring,
            thread_io,
            &thread_dirs,
            FdProvider::new(1),
            || {
                entered_tx.send(()).unwrap();
                release_rx.recv().unwrap();
                Ok(ProbeThenRetireRing::default())
            },
            thread_slot,
        )
        .unwrap()
    });
    entered_rx.recv().unwrap();
    let calls = AtomicUsize::new(0);
    for mode in [IoEngineMode::Auto, IoEngineMode::IoUring] {
        let selection = probe_and_select_backend_with_slot(
            mode,
            Arc::clone(&io),
            &dirs,
            FdProvider::new(1),
            || {
                calls.fetch_add(1, Ordering::SeqCst);
                Ok(ProbeThenRetireRing::default())
            },
            Arc::clone(&slot),
        );
        match mode {
            IoEngineMode::Auto => {
                assert_eq!(selection.unwrap().active_engine(), ActiveReadBackend::Pread)
            }
            IoEngineMode::IoUring => assert!(matches!(
                selection,
                Err(StorageError::UnsupportedIoEngine(_))
            )),
            IoEngineMode::Pread => unreachable!(),
        }
    }
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    release_tx.send(()).unwrap();
    let first = first.join().unwrap();
    assert_eq!(first.active_engine(), ActiveReadBackend::IoUring);
    drop(first);
    let selected = probe_and_select_backend_with_slot(
        IoEngineMode::IoUring,
        Arc::clone(&io),
        &dirs,
        FdProvider::new(1),
        || {
            calls.fetch_add(1, Ordering::SeqCst);
            Ok(ProbeThenRetireRing::default())
        },
        Arc::clone(&slot),
    )
    .unwrap();
    assert_eq!(selected.active_engine(), ActiveReadBackend::IoUring);
    assert!(selected.read_batch(batch(1)).is_err());
    assert_eq!(selected.active_engine(), ActiveReadBackend::Pread);
    drop(selected);
    for mode in [IoEngineMode::Auto, IoEngineMode::IoUring] {
        let selection = probe_and_select_backend_with_slot(
            mode,
            Arc::clone(&io),
            &dirs,
            FdProvider::new(1),
            || {
                calls.fetch_add(1, Ordering::SeqCst);
                Ok(ProbeThenRetireRing::default())
            },
            Arc::clone(&slot),
        );
        match mode {
            IoEngineMode::Auto => {
                assert_eq!(selection.unwrap().active_engine(), ActiveReadBackend::Pread)
            }
            IoEngineMode::IoUring => assert!(matches!(
                selection,
                Err(StorageError::UnsupportedIoEngine(_))
            )),
            IoEngineMode::Pread => unreachable!(),
        }
    }
    assert_eq!(calls.load(Ordering::SeqCst), 1);
}
