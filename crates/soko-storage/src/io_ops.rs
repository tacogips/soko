#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReadDispatch {
    Empty,
    SingleBlock(u64),
    Streamed(u64),
}

#[must_use]
pub fn choose_read_dispatch(inline_threshold: u64, slice_len: u64) -> ReadDispatch {
    if slice_len == 0 {
        ReadDispatch::Empty
    } else if slice_len <= inline_threshold {
        ReadDispatch::SingleBlock(slice_len)
    } else {
        ReadDispatch::Streamed(slice_len)
    }
}

use crate::{
    config::{StorageError, SyncMode},
    fd::{PinnedDirs, WriteMaintenancePermit},
    platform::PlatformIo,
};
use md5::{Digest, Md5};
use sha2::Sha256;
use std::{
    collections::HashSet,
    fs::File,
    io::{self, Seek, SeekFrom, Write},
    os::fd::{AsFd, BorrowedFd},
    sync::{Arc, Mutex},
};

type StagingRegistry = Arc<Mutex<HashSet<[u8; 16]>>>;
type StagingContext = (Arc<dyn PlatformIo>, StagingRegistry);

pub struct StagedBlob {
    pub blob_id: [u8; 16],
    pub size: u64,
    pub etag: String,
    pub raw_md5: [u8; 16],
    pub sha256_hex: String,
    staging: Arc<Mutex<HashSet<[u8; 16]>>>,
}
impl StagedBlob {
    pub(crate) fn from_clone(
        blob_id: [u8; 16],
        size: u64,
        etag: String,
        raw_md5: [u8; 16],
        staging: StagingRegistry,
    ) -> Self {
        Self {
            blob_id,
            size,
            etag,
            raw_md5,
            sha256_hex: String::new(),
            staging,
        }
    }
}
impl Drop for StagedBlob {
    fn drop(&mut self) {
        if let Ok(mut staging) = self.staging.lock() {
            staging.remove(&self.blob_id);
        }
    }
}

struct WriterDirs {
    dirs: Arc<PinnedDirs>,
    shard_index: usize,
}
impl WriterDirs {
    fn tmp(&self) -> BorrowedFd<'_> {
        self.dirs.tmp.as_fd()
    }
    fn shard(&self) -> BorrowedFd<'_> {
        self.dirs.shards[self.shard_index].as_fd()
    }
}
pub struct StagedBlobWriter {
    file: File,
    _maint_permit: Option<WriteMaintenancePermit>,
    dirs: WriterDirs,
    tmp_name: String,
    blob_id: [u8; 16],
    size: u64,
    md5: Md5,
    sha256: Sha256,
    mode: SyncMode,
    cold: bool,
    io: Arc<dyn PlatformIo>,
    renamed: bool,
    staging: Arc<Mutex<HashSet<[u8; 16]>>>,
    transferred: bool,
}

impl StagedBlobWriter {
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn new_with_pinned_dirs(
        file: File,
        dirs: Arc<PinnedDirs>,
        tmp_name: String,
        blob_id: [u8; 16],
        expected_len: Option<u64>,
        policy: (SyncMode, bool),
        context: StagingContext,
        permit: Option<WriteMaintenancePermit>,
    ) -> Result<Self, StorageError> {
        let shard_index = usize::from(blob_id[0]);
        if shard_index >= dirs.shards.len() {
            return Err(StorageError::InvalidArgument("missing pinned shard".into()));
        }
        if let Some(len) = expected_len.filter(|len| *len > 0) {
            let _ = context.0.preallocate(file.as_fd(), len);
        }
        Ok(Self {
            file,
            _maint_permit: permit,
            dirs: WriterDirs { dirs, shard_index },
            tmp_name,
            blob_id,
            size: 0,
            md5: Md5::new(),
            sha256: Sha256::new(),
            mode: policy.0,
            cold: policy.1,
            io: context.0,
            staging: context.1,
            renamed: false,
            transferred: false,
        })
    }
    pub(crate) fn append_part(
        &mut self,
        src: BorrowedFd<'_>,
        len: u64,
    ) -> Result<(), StorageError> {
        let size = self
            .size
            .checked_add(len)
            .ok_or(StorageError::CorruptedObject)?;
        let start = self.file.stream_position()?;
        loop {
            match self.io.copy_file_seam(src, self.file.as_fd(), len) {
                Ok(copied) if copied == len => break,
                Ok(_) => return Err(StorageError::CorruptedObject),
                Err(error) if error.kind() == io::ErrorKind::Interrupted => {
                    self.file.set_len(start)?;
                    self.file.seek(SeekFrom::Start(start))?;
                }
                Err(error) => return Err(error.into()),
            }
        }
        self.size = size;
        Ok(())
    }
    pub fn finish(mut self) -> Result<StagedBlob, StorageError> {
        self.file.flush()?;
        self.io.sync_file(self.file.as_fd(), self.mode)?;
        if self.cold
            && let Err(error) = self.io.post_sync_cold_hint(self.file.as_fd())
        {
            tracing::trace!(%error, "post-sync cold hint ignored");
        }
        let name = hex::encode(self.blob_id);
        self.io
            .renameat_into_shard(self.dirs.tmp(), &self.tmp_name, self.dirs.shard(), &name)?;
        self.renamed = true;
        if let Err(error) = self.io.sync_dir(self.dirs.shard(), self.mode) {
            let _ = self.io.unlinkat_file(self.dirs.shard(), &name);
            return Err(error.into());
        }
        let raw_md5: [u8; 16] = self.md5.clone().finalize().into();
        self.transferred = true;
        Ok(StagedBlob {
            staging: Arc::clone(&self.staging),
            blob_id: self.blob_id,
            size: self.size,
            etag: format!("\"{}\"", hex::encode(raw_md5)),
            raw_md5,
            sha256_hex: hex::encode(self.sha256.clone().finalize()),
        })
    }
}
impl Write for StagedBlobWriter {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let n = self.file.write(buf)?;
        self.md5.update(&buf[..n]);
        self.sha256.update(&buf[..n]);
        self.size = self
            .size
            .checked_add(n as u64)
            .ok_or_else(|| io::Error::other("object size overflow"))?;
        Ok(n)
    }
    fn flush(&mut self) -> io::Result<()> {
        self.file.flush()
    }
}
impl Drop for StagedBlobWriter {
    fn drop(&mut self) {
        if !self.renamed {
            let _ = self.io.unlinkat_file(self.dirs.tmp(), &self.tmp_name);
        }
        if !self.transferred
            && let Ok(mut staging) = self.staging.lock()
        {
            staging.remove(&self.blob_id);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::platform::NativePlatformIo;
    use std::{
        os::fd::OwnedFd,
        sync::atomic::{AtomicUsize, Ordering},
    };

    struct PreallocateIo(AtomicUsize);
    impl PlatformIo for PreallocateIo {
        fn preallocate(&self, _fd: BorrowedFd<'_>, len: u64) -> io::Result<()> {
            self.0.store(len as usize, Ordering::SeqCst);
            Err(io::Error::other("injected preallocate failure"))
        }
        fn sync_file(&self, fd: BorrowedFd<'_>, mode: SyncMode) -> io::Result<()> {
            NativePlatformIo.sync_file(fd, mode)
        }
        fn sync_dir(&self, fd: BorrowedFd<'_>, mode: SyncMode) -> io::Result<()> {
            NativePlatformIo.sync_dir(fd, mode)
        }
        fn pread(&self, fd: BorrowedFd<'_>, buf: &mut [u8], offset: u64) -> io::Result<usize> {
            NativePlatformIo.pread(fd, buf, offset)
        }
        fn openat_read(&self, dir: BorrowedFd<'_>, name: &str) -> io::Result<OwnedFd> {
            NativePlatformIo.openat_read(dir, name)
        }
        fn openat_create_tmp(
            &self,
            dir: BorrowedFd<'_>,
            name: &str,
            cold: bool,
        ) -> io::Result<OwnedFd> {
            NativePlatformIo.openat_create_tmp(dir, name, cold)
        }
        fn renameat_into_shard(
            &self,
            tmp: BorrowedFd<'_>,
            name: &str,
            shard: BorrowedFd<'_>,
            blob: &str,
        ) -> io::Result<()> {
            NativePlatformIo.renameat_into_shard(tmp, name, shard, blob)
        }
        fn unlinkat_file(&self, dir: BorrowedFd<'_>, name: &str) -> io::Result<()> {
            NativePlatformIo.unlinkat_file(dir, name)
        }
        fn post_sync_cold_hint(&self, fd: BorrowedFd<'_>) -> io::Result<()> {
            NativePlatformIo.post_sync_cold_hint(fd)
        }
        fn copy_file_seam(
            &self,
            src: BorrowedFd<'_>,
            dst: BorrowedFd<'_>,
            len: u64,
        ) -> io::Result<u64> {
            NativePlatformIo.copy_file_seam(src, dst, len)
        }
    }

    #[test]
    fn pinned_staging_reuses_dirs_and_preallocates_best_effort() {
        let temp = tempfile::tempdir().unwrap();
        let io = Arc::new(PreallocateIo(AtomicUsize::new(0)));
        let dirs = Arc::new(PinnedDirs::open(temp.path(), io.as_ref(), SyncMode::Strict).unwrap());
        let staging = Arc::new(Mutex::new(HashSet::new()));
        let file = File::create(temp.path().join("tmp/test")).unwrap();
        let writer = StagedBlobWriter::new_with_pinned_dirs(
            file,
            Arc::clone(&dirs),
            "test".into(),
            [0; 16],
            Some(123),
            (SyncMode::Strict, false),
            (io.clone(), staging),
            None,
        )
        .unwrap();
        assert_eq!(Arc::strong_count(&dirs), 2);
        assert_eq!(io.0.load(Ordering::SeqCst), 123);
        drop(writer);
        assert_eq!(Arc::strong_count(&dirs), 1);
        assert!(!temp.path().join("tmp/test").exists());
    }
}
