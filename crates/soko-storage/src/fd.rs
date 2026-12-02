use std::{
    fs::{self, File},
    os::fd::{AsFd, BorrowedFd, OwnedFd},
    path::Path,
    sync::{Arc, Condvar, Mutex},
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
}
impl FdBudget {
    pub fn calculate(
        limit: u64,
        requested_cache: usize,
        reads: usize,
        reserve: usize,
    ) -> Result<Self, StorageError> {
        let fixed = 258_u64
            .checked_add(u64::try_from(reads).map_err(|_| StorageError::InsufficientFdLimit)?)
            .and_then(|v| v.checked_add(reserve as u64))
            .ok_or(StorageError::InsufficientFdLimit)?;
        if reads == 0 || fixed > limit {
            return Err(StorageError::InsufficientFdLimit);
        }
        let available = usize::try_from(limit - fixed).unwrap_or(usize::MAX);
        Ok(Self {
            fd_cache_size: requested_cache.min(available),
            max_concurrent_reads: reads,
        })
    }
}

struct PermitState {
    available: Mutex<usize>,
    changed: Condvar,
}
#[derive(Clone)]
pub struct FdProvider {
    state: Arc<PermitState>,
}
pub struct FdPermit {
    state: Arc<PermitState>,
}
impl FdProvider {
    #[must_use]
    pub fn new(capacity: usize) -> Self {
        Self {
            state: Arc::new(PermitState {
                available: Mutex::new(capacity),
                changed: Condvar::new(),
            }),
        }
    }
    pub fn acquire(&self) -> Result<FdPermit, StorageError> {
        let mut available = self
            .state
            .available
            .lock()
            .map_err(|_| StorageError::Metadata("FD permit lock poisoned".into()))?;
        while *available == 0 {
            available = self
                .state
                .changed
                .wait(available)
                .map_err(|_| StorageError::Metadata("FD permit lock poisoned".into()))?;
        }
        *available -= 1;
        Ok(FdPermit {
            state: Arc::clone(&self.state),
        })
    }
    pub fn open(
        &self,
        io: &dyn PlatformIo,
        dir: BorrowedFd<'_>,
        name: &str,
    ) -> Result<PinnedBlobFd, StorageError> {
        let permit = self.acquire()?;
        let fd = io.openat_read(dir, name)?;
        Ok(PinnedBlobFd {
            fd,
            _permit: permit,
        })
    }
}
impl Drop for FdPermit {
    fn drop(&mut self) {
        if let Ok(mut available) = self.state.available.lock() {
            *available += 1;
            self.state.changed.notify_one();
        }
    }
}
pub struct PinnedBlobFd {
    pub fd: OwnedFd,
    _permit: FdPermit,
}

struct PoolState {
    buffers: Mutex<Vec<bytes::BytesMut>>,
    changed: Condvar,
}
#[derive(Clone)]
pub struct BufferPool {
    state: Arc<PoolState>,
}
pub struct BufferLease {
    buffer: bytes::BytesMut,
    state: Arc<PoolState>,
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
            }),
        }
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
            buffer: buffers.pop().unwrap_or_default(),
            state: Arc::clone(&self.state),
        })
    }
}
impl std::ops::Deref for BufferLease {
    type Target = bytes::BytesMut;
    fn deref(&self) -> &Self::Target {
        &self.buffer
    }
}
impl std::ops::DerefMut for BufferLease {
    fn deref_mut(&mut self) -> &mut Self::Target {
        &mut self.buffer
    }
}
impl Drop for BufferLease {
    fn drop(&mut self) {
        self.buffer.clear();
        if let Ok(mut buffers) = self.state.buffers.lock() {
            buffers.push(std::mem::take(&mut self.buffer));
            self.state.changed.notify_one();
        }
    }
}

impl AsRef<[u8]> for BufferLease {
    fn as_ref(&self) -> &[u8] {
        &self.buffer
    }
}
