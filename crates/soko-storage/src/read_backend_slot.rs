use std::sync::{
    Arc, LazyLock, Mutex,
    atomic::{AtomicU8, Ordering},
};

/// Exclusive admission state for one process-wide ring.
pub struct ProcessSlot(AtomicU8);

impl ProcessSlot {
    #[must_use]
    pub const fn new() -> Self {
        Self(AtomicU8::new(0))
    }

    pub(crate) fn acquire(self: &Arc<Self>) -> Option<ProcessIoUringLease> {
        self.0
            .compare_exchange(0, 1, Ordering::AcqRel, Ordering::Acquire)
            .ok()?;
        Some(ProcessIoUringLease {
            slot: Arc::clone(self),
            retired: false,
        })
    }
}

impl Default for ProcessSlot {
    fn default() -> Self {
        Self::new()
    }
}

pub(crate) struct ProcessIoUringLease {
    slot: Arc<ProcessSlot>,
    retired: bool,
}

impl ProcessIoUringLease {
    pub(crate) fn retire(&mut self) {
        self.slot.0.store(2, Ordering::Release);
        self.retired = true;
    }
}

impl Drop for ProcessIoUringLease {
    fn drop(&mut self) {
        if !self.retired {
            self.slot.0.store(0, Ordering::Release);
        }
    }
}

pub(crate) static PROCESS_IO_URING_STATE: LazyLock<Arc<ProcessSlot>> =
    LazyLock::new(|| Arc::new(ProcessSlot::new()));
#[cfg(not(test))]
static RETIRED_URING_SINK: Mutex<Vec<Box<dyn Send>>> = Mutex::new(Vec::new());
#[cfg(test)]
static RETIRED_URING_SINK: Mutex<Vec<Box<dyn std::any::Any + Send>>> = Mutex::new(Vec::new());

#[cfg(test)]
type AuditHook = Box<dyn FnMut(&'static str)>;
#[cfg(test)]
thread_local! { pub(crate) static AUDIT_HOOK: std::cell::RefCell<Option<AuditHook>> = std::cell::RefCell::new(None); }
#[cfg(test)]
pub(crate) fn audit_event(event: &'static str) {
    AUDIT_HOOK.with(|hook| {
        if let Some(hook) = hook.borrow_mut().as_mut() {
            hook(event);
        }
    });
}
#[cfg(test)]
pub(crate) fn inspect_parked<T: 'static>(predicate: impl Fn(&T) -> bool) -> bool {
    RETIRED_URING_SINK
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .iter()
        .filter_map(|value| value.downcast_ref::<T>())
        .any(predicate)
}

pub(crate) fn park(value: impl Send + 'static) {
    RETIRED_URING_SINK
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .push(Box::new(value));
}

pub(crate) fn parked_count() -> usize {
    RETIRED_URING_SINK
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .len()
}

#[cfg(test)]
mod retirement_audit_tests {
    use super::*;
    use crate::{
        FdProvider, NativePlatformIo, ObjectLocation, ObjectMeta,
        fd::BufferPool,
        lease::{FileKey, LeaseTable},
        read_backend::{
            ManagedRingBackend, OwnedReadBatch, OwnedReadBuf, OwnedReadFd, OwnedReadSlice,
            PreadBackend, ReadBackend, RingDriver, audit_retention,
        },
        tail_cache::{ReservedSlice, TailCacheReservation},
    };
    use std::{
        collections::BTreeMap,
        fs::File,
        io,
        os::fd::{AsFd, AsRawFd, RawFd},
        sync::atomic::AtomicU64,
    };

    struct StrayRing(bool);
    impl RingDriver for StrayRing {
        fn sq_capacity(&self) -> usize {
            4
        }
        fn sq_len(&mut self) -> usize {
            0
        }
        unsafe fn push_read(
            &mut self,
            _: RawFd,
            _: *mut u8,
            _: u32,
            _: u64,
            _: u64,
        ) -> Result<(), ()> {
            Err(())
        }
        fn submit_and_wait(&mut self, _: usize) -> io::Result<usize> {
            self.0 = true;
            Err(io::Error::other("stray completion"))
        }
        fn pop_cqe(&mut self) -> Option<(u64, i32)> {
            None
        }
        fn cq_is_empty(&mut self) -> bool {
            !self.0
        }
    }

    #[test]
    fn originals_are_in_sink_before_allocation_notification_and_permit() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("a"), b"abc").unwrap();
        let dir_fd = File::open(dir.path()).unwrap();
        let provider = Arc::new(FdProvider::with_cache(0, 1));
        let key = FileKey::Blob([7; 16]);
        let cached = provider
            .open_with_permit(
                key,
                provider.try_acquire_permit().unwrap(),
                &NativePlatformIo,
                dir_fd.as_fd(),
                "a",
            )
            .unwrap();
        let raw_fd = cached.fd.as_raw_fd();
        let pin = Arc::new(LeaseTable::default().pin(Arc::new(ObjectMeta {
            generation: 1,
            location: ObjectLocation::Blob { blob_id: [7; 16] },
            size: 3,
            etag: String::new(),
            last_modified: 0,
            content_type: String::new(),
            user_meta: BTreeMap::new(),
            derived_source: None,
        })));
        let pin_ptr = Arc::as_ptr(&pin) as usize;
        let pool = BufferPool::new(1, 8);
        let mut buffer = pool.acquire().unwrap();
        buffer.resize(1, 0);
        let vector = vec![0; 1];
        let reserved = ReservedSlice::from_parts(
            vec![0; 1],
            TailCacheReservation::new_tracked(Arc::new(AtomicU64::new(0)), 1),
        );
        let pointers = [
            vector.as_ptr() as usize,
            buffer.as_ptr() as usize,
            reserved.as_slice().as_ptr() as usize,
        ];
        let observed = Arc::new(Mutex::new(Vec::new()));
        let events = Arc::clone(&observed);
        AUDIT_HOOK.with(|hook| {
            *hook.borrow_mut() = Some(Box::new(move |event| {
                let parked = audit_retention::<StrayRing>(pointers, raw_fd, pin_ptr);
                events.lock().unwrap().push((event, parked));
            }))
        });
        let backend = ManagedRingBackend::try_new_with_slot(
            Arc::new(ProcessSlot::new()),
            || Ok(StrayRing(false)),
            Arc::new(PreadBackend::new(Arc::new(NativePlatformIo))),
            provider,
        )
        .unwrap();
        let result = backend.read_batch(OwnedReadBatch {
            fd: OwnedReadFd::Cached {
                file_key: key,
                fd: cached,
            },
            location_pin: Some(pin),
            slices: vec![
                OwnedReadSlice {
                    offset: 0,
                    buf: OwnedReadBuf::Vec(vector),
                },
                OwnedReadSlice {
                    offset: 1,
                    buf: OwnedReadBuf::BufferLease(buffer),
                },
                OwnedReadSlice {
                    offset: 2,
                    buf: OwnedReadBuf::ReservedSlice(reserved),
                },
            ],
        });
        AUDIT_HOOK.with(|hook| *hook.borrow_mut() = None);
        assert!(result.is_err());
        assert!(backend.is_retired());
        assert_eq!(
            *observed.lock().unwrap(),
            vec![
                ("buffer-allocation", true),
                ("buffer-notify", true),
                ("fd-permit", true)
            ]
        );
    }
}
