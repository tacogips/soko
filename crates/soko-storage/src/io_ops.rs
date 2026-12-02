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
    platform::PlatformIo,
};
use md5::{Digest, Md5};
use sha2::Sha256;
use std::{
    collections::HashSet,
    fs::File,
    io::{self, Write},
    os::fd::AsFd,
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
impl Drop for StagedBlob {
    fn drop(&mut self) {
        if let Ok(mut staging) = self.staging.lock() {
            staging.remove(&self.blob_id);
        }
    }
}

pub struct StagedBlobWriter {
    file: File,
    tmp_dir: File,
    shard_dir: File,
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
    pub(crate) fn new(
        file: File,
        tmp_dir: File,
        shard_dir: File,
        tmp_name: String,
        blob_id: [u8; 16],
        policy: (SyncMode, bool),
        context: StagingContext,
    ) -> Self {
        Self {
            file,
            tmp_dir,
            shard_dir,
            tmp_name,
            blob_id,
            size: 0,
            md5: Md5::new(),
            sha256: Sha256::new(),
            mode: policy.0,
            cold: policy.1,
            io: context.0,
            staging: context.1,
            transferred: false,
            renamed: false,
        }
    }
    pub fn finish(mut self) -> Result<StagedBlob, StorageError> {
        self.file.flush()?;
        self.io.sync_file(self.file.as_fd(), self.mode)?;
        if self.cold {
            self.io.post_sync_cold_hint(self.file.as_fd())?;
        }
        let name = hex::encode(self.blob_id);
        self.io.renameat_into_shard(
            self.tmp_dir.as_fd(),
            &self.tmp_name,
            self.shard_dir.as_fd(),
            &name,
        )?;
        self.renamed = true;
        if let Err(error) = self.io.sync_dir(self.shard_dir.as_fd(), self.mode) {
            let _ = self.io.unlinkat_file(self.shard_dir.as_fd(), &name);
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
            let _ = self.io.unlinkat_file(self.tmp_dir.as_fd(), &self.tmp_name);
        }
        if !self.transferred
            && let Ok(mut staging) = self.staging.lock()
        {
            staging.remove(&self.blob_id);
        }
    }
}
