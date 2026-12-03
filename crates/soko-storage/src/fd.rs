use std::{
    fs::{self, File},
    os::fd::{AsFd, BorrowedFd, OwnedFd},
    path::Path,
    sync::{
        Arc, Condvar, Mutex,
        atomic::{AtomicBool, AtomicU8, Ordering},
    },
    time::Duration,
};

use crate::{
    config::{StorageError, SyncMode},
    platform::PlatformIo,
};

pub struct PinnedDirs {
    pub shards: Vec<OwnedFd>,
    pub tmp: OwnedFd,
    pub segments: OwnedFd,
}

fn durable_dir(path: &Path, io: &dyn PlatformIo, mode: SyncMode) -> Result<(), StorageError> {
    if path.is_dir() {
        return Ok(());
    }
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    durable_dir(parent, io, mode)?;
    match fs::create_dir(path) {
        Ok(()) => {
            let dir = File::open(path)?;
            let parent_dir = File::open(parent)?;
            io.sync_dir(dir.as_fd(), mode)?;
            io.sync_dir(parent_dir.as_fd(), mode)?;
        }
        Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists && path.is_dir() => {}
        Err(error) => return Err(error.into()),
    }
    Ok(())
}

impl PinnedDirs {
    pub fn open(path: &Path, io: &dyn PlatformIo, mode: SyncMode) -> Result<Self, StorageError> {
        durable_dir(path, io, mode)?;
        let tmp = path.join("tmp");
        let segments = path.join("segments");
        let objects = path.join("objects");
        for dir in [&tmp, &segments, &objects] {
            durable_dir(dir, io, mode)?;
        }
        let mut shards = Vec::with_capacity(256);
        for shard in 0..=255_u8 {
            let dir = objects.join(format!("{shard:02x}"));
            durable_dir(&dir, io, mode)?;
            shards.push(File::open(dir)?.into());
        }
        Ok(Self {
            shards,
            tmp: File::open(tmp)?.into(),
            segments: File::open(segments)?.into(),
        })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FdBudget {
    pub fd_cache_size: usize,
    pub max_concurrent_reads: usize,
    pub fixed_reserve: usize,
    pub max_write_maintenance_fds: usize,
    pub max_connections: usize,
}
impl FdBudget {
    pub fn calculate(
        limit: u64,
        requested_cache: usize,
        reads: usize,
        reserve: usize,
    ) -> Result<Self, StorageError> {
        Self::calculate_phase2(limit, requested_cache, reads, reserve, None, false)
    }
    pub fn calculate_phase2(
        limit: u64,
        requested_cache: usize,
        reads: usize,
        reserve: usize,
        custom_write_maintenance: Option<usize>,
        derivatives_enabled: bool,
    ) -> Result<Self, StorageError> {
        let fixed = 258_u64
            .checked_add(u64::try_from(reads).map_err(|_| StorageError::InsufficientFdLimit)?)
            .and_then(|v| v.checked_add(u64::try_from(reserve).ok()?))
            .ok_or(StorageError::InsufficientFdLimit)?;
        let min_write = if derivatives_enabled { 4 } else { 2 };
        let fixed_reserve = 16_usize;
        if reads == 0 || fixed > limit || reserve < fixed_reserve + min_write + 1 {
            return Err(StorageError::InsufficientFdLimit);
        }
        let max_write_maintenance_fds = custom_write_maintenance
            .unwrap_or_else(|| 32.min(reserve - fixed_reserve - 1).max(min_write));
        if max_write_maintenance_fds < min_write
            || max_write_maintenance_fds >= reserve - fixed_reserve
        {
            return Err(StorageError::InsufficientFdLimit);
        }
        let available = usize::try_from(limit - fixed).unwrap_or(usize::MAX);
        let fd_cache_size = requested_cache.min(available);
        if fd_cache_size < requested_cache {
            tracing::warn!(
                requested_cache,
                fd_cache_size,
                "FD cache size clamped by descriptor limit"
            );
        }
        Ok(Self {
            fd_cache_size,
            max_concurrent_reads: reads,
            fixed_reserve,
            max_write_maintenance_fds,
            max_connections: reserve - fixed_reserve - max_write_maintenance_fds,
        })
    }
}

#[derive(Clone)]
pub struct WriteMaintenancePool {
    semaphore: Arc<tokio::sync::Semaphore>,
    capacity: usize,
}
pub struct WriteMaintenancePermit {
    _permit: tokio::sync::OwnedSemaphorePermit,
}
impl WriteMaintenancePool {
    #[must_use]
    pub fn new(capacity: usize) -> Self {
        Self {
            semaphore: Arc::new(tokio::sync::Semaphore::new(capacity)),
            capacity,
        }
    }
    fn validate(&self, count: u32) -> Result<(), StorageError> {
        if count == 0 || count as usize > self.capacity {
            return Err(StorageError::InvalidArgument(
                "invalid maintenance permit count".into(),
            ));
        }
        Ok(())
    }
    pub async fn acquire_batch(
        &self,
        count: u32,
        timeout: Duration,
    ) -> Result<WriteMaintenancePermit, StorageError> {
        self.validate(count)?;
        let permit = tokio::time::timeout(
            timeout,
            Arc::clone(&self.semaphore).acquire_many_owned(count),
        )
        .await
        .map_err(|_| StorageError::SlowDown)?
        .map_err(|_| StorageError::SlowDown)?;
        Ok(WriteMaintenancePermit { _permit: permit })
    }
    pub fn try_acquire_batch(
        &self,
        count: u32,
    ) -> Result<Option<WriteMaintenancePermit>, StorageError> {
        self.validate(count)?;
        Ok(Arc::clone(&self.semaphore)
            .try_acquire_many_owned(count)
            .ok()
            .map(|permit| WriteMaintenancePermit { _permit: permit }))
    }
}

pub use crate::lease::FileKey;
pub struct CachedFd {
    pub fd: OwnedFd,
    hint_mode: AtomicU8,
    _permit: FdPermit,
}
impl CachedFd {
    #[must_use]
    pub fn try_update_hint_mode(&self, next_mode: u8) -> bool {
        self.hint_mode.swap(next_mode, Ordering::AcqRel) != next_mode
    }
}
type CacheSlot = Arc<Mutex<Option<Arc<CachedFd>>>>;

#[derive(Clone)]
pub struct FdProvider {
    semaphore: Arc<tokio::sync::Semaphore>,
    cache: Option<moka::sync::Cache<FileKey, CacheSlot>>,
    retired_permit_replenished: Arc<AtomicBool>,
}
pub struct FdPermit {
    _permit: tokio::sync::OwnedSemaphorePermit,
}
impl FdProvider {
    #[must_use]
    pub fn new(capacity: usize) -> Self {
        Self::with_cache(0, capacity)
    }
    #[must_use]
    pub fn with_cache(fd_cache_size: usize, max_concurrent_reads: usize) -> Self {
        Self {
            semaphore: Arc::new(tokio::sync::Semaphore::new(
                fd_cache_size.saturating_add(max_concurrent_reads),
            )),
            cache: (fd_cache_size > 0).then(|| {
                moka::sync::Cache::builder()
                    .eviction_policy(moka::policy::EvictionPolicy::lru())
                    .eviction_listener(|_, slot: CacheSlot, _| {
                        let evicted = slot
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner)
                            .take();
                        drop(evicted);
                    })
                    .max_capacity(fd_cache_size as u64)
                    .build()
            }),
            retired_permit_replenished: Arc::new(AtomicBool::new(false)),
        }
    }
    pub fn get_cached(&self, key: &FileKey) -> Option<Arc<CachedFd>> {
        self.cache
            .as_ref()
            .and_then(|cache| cache.get(key))
            .and_then(|slot| {
                slot.lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .clone()
            })
    }
    pub fn try_acquire_permit(&self) -> Option<FdPermit> {
        let acquire = || {
            Arc::clone(&self.semaphore)
                .try_acquire_owned()
                .ok()
                .map(|permit| FdPermit { _permit: permit })
        };
        acquire().or_else(|| {
            self.run_pending_tasks();
            acquire()
        })
    }
    pub async fn acquire_permit_async(&self, timeout: Duration) -> Result<FdPermit, StorageError> {
        if let Some(permit) = self.try_acquire_permit() {
            return Ok(permit);
        }
        let permit = tokio::time::timeout(timeout, Arc::clone(&self.semaphore).acquire_owned())
            .await
            .map_err(|_| StorageError::SlowDown)?
            .map_err(|_| StorageError::SlowDown)?;
        Ok(FdPermit { _permit: permit })
    }
    pub fn open_with_permit(
        &self,
        key: FileKey,
        permit: FdPermit,
        io: &dyn PlatformIo,
        dir: BorrowedFd<'_>,
        name: &str,
    ) -> Result<Arc<CachedFd>, StorageError> {
        self.open_with_permit_noatime(key, permit, io, dir, name, false)
    }
    pub fn open_with_permit_noatime(
        &self,
        key: FileKey,
        permit: FdPermit,
        io: &dyn PlatformIo,
        dir: BorrowedFd<'_>,
        name: &str,
        use_noatime: bool,
    ) -> Result<Arc<CachedFd>, StorageError> {
        let fd = io.openat_read_with_noatime(dir, name, use_noatime)?;
        let fd = Arc::new(CachedFd {
            fd,
            hint_mode: AtomicU8::new(0),
            _permit: permit,
        });
        if let Some(cache) = &self.cache {
            cache.insert(key, Arc::new(Mutex::new(Some(Arc::clone(&fd)))));
            cache.run_pending_tasks();
        }
        Ok(fd)
    }
    pub fn replenish_retired_read_permit(&self) -> bool {
        if self
            .retired_permit_replenished
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .is_ok()
        {
            #[cfg(test)]
            crate::read_backend_slot::audit_event("fd-permit");
            self.semaphore.add_permits(1);
            true
        } else {
            false
        }
    }
    pub fn invalidate(&self, key: &FileKey) {
        if let Some(cache) = &self.cache {
            cache.invalidate(key);
            cache.run_pending_tasks();
        }
    }
    pub fn run_pending_tasks(&self) {
        if let Some(cache) = &self.cache {
            cache.run_pending_tasks();
        }
    }
    #[must_use]
    pub fn available_permits(&self) -> usize {
        self.semaphore.available_permits()
    }
    pub fn open(
        &self,
        io: &dyn PlatformIo,
        dir: BorrowedFd<'_>,
        name: &str,
    ) -> Result<PinnedBlobFd, StorageError> {
        let permit = self.try_acquire_permit().ok_or(StorageError::SlowDown)?;
        let fd = io.openat_read(dir, name)?;
        Ok(PinnedBlobFd {
            fd,
            _permit: permit,
        })
    }
}
pub struct PinnedBlobFd {
    pub fd: OwnedFd,
    _permit: FdPermit,
}

struct PoolState {
    buffers: Mutex<Vec<bytes::BytesMut>>,
    changed: Condvar,
    chunk_size: usize,
}
#[derive(Clone)]
pub struct BufferPool {
    state: Arc<PoolState>,
}
pub struct BufferLease {
    buffer: Option<bytes::BytesMut>,
    state: Arc<PoolState>,
}
/// Restores a detached buffer slot after its original allocation is safely parked.
pub struct BufferPoolReplenishToken {
    pool: Arc<PoolState>,
}

impl BufferPoolReplenishToken {
    pub fn replenish(self) {
        if let Ok(mut buffers) = self.pool.buffers.lock() {
            #[cfg(test)]
            crate::read_backend_slot::audit_event("buffer-allocation");
            buffers.push(bytes::BytesMut::with_capacity(self.pool.chunk_size));
            #[cfg(test)]
            crate::read_backend_slot::audit_event("buffer-notify");
            self.pool.changed.notify_one();
        }
    }
}
impl BufferPool {
    #[must_use]
    pub fn new(chunks: usize, chunk_size: usize) -> Self {
        let buffers = (0..chunks)
            .map(|_| bytes::BytesMut::with_capacity(chunk_size))
            .collect();
        Self {
            state: Arc::new(PoolState {
                buffers: Mutex::new(buffers),
                changed: Condvar::new(),
                chunk_size,
            }),
        }
    }
    pub fn try_acquire(&self) -> Result<Option<BufferLease>, StorageError> {
        let mut buffers = self
            .state
            .buffers
            .lock()
            .map_err(|_| StorageError::Metadata("buffer pool lock poisoned".into()))?;
        Ok(buffers.pop().map(|buffer| BufferLease {
            buffer: Some(buffer),
            state: Arc::clone(&self.state),
        }))
    }
    pub fn acquire(&self) -> Result<BufferLease, StorageError> {
        let mut buffers = self
            .state
            .buffers
            .lock()
            .map_err(|_| StorageError::Metadata("buffer pool lock poisoned".into()))?;
        while buffers.is_empty() {
            buffers = self
                .state
                .changed
                .wait(buffers)
                .map_err(|_| StorageError::Metadata("buffer pool lock poisoned".into()))?;
        }
        Ok(BufferLease {
            buffer: Some(buffers.pop().unwrap_or_default()),
            state: Arc::clone(&self.state),
        })
    }
}
impl BufferLease {
    #[must_use]
    pub fn detach_without_replenish(mut self) -> (bytes::BytesMut, BufferPoolReplenishToken) {
        let detached = self.buffer.take().unwrap_or_default();
        let token = BufferPoolReplenishToken {
            pool: Arc::clone(&self.state),
        };
        (detached, token)
    }

    #[must_use]
    pub fn detach_and_replenish(self) -> bytes::BytesMut {
        let (detached, token) = self.detach_without_replenish();
        token.replenish();
        detached
    }
}
impl std::ops::Deref for BufferLease {
    type Target = bytes::BytesMut;
    fn deref(&self) -> &Self::Target {
        match self.buffer.as_ref() {
            Some(buf) => buf,
            None => unreachable!("buffer lease already detached"),
        }
    }
}
impl std::ops::DerefMut for BufferLease {
    fn deref_mut(&mut self) -> &mut Self::Target {
        match self.buffer.as_mut() {
            Some(buf) => buf,
            None => unreachable!("buffer lease already detached"),
        }
    }
}
impl Drop for BufferLease {
    fn drop(&mut self) {
        if let Some(mut buffer) = self.buffer.take() {
            buffer.clear();
            if let Ok(mut buffers) = self.state.buffers.lock() {
                buffers.push(buffer);
                self.state.changed.notify_one();
            }
        }
    }
}

impl AsRef<[u8]> for BufferLease {
    fn as_ref(&self) -> &[u8] {
        self.buffer.as_deref().unwrap_or(&[])
    }
}
