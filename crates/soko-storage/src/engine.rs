use std::{
    sync::{Arc, Mutex},
    time::{SystemTime, UNIX_EPOCH},
};

use dashmap::DashMap;
use redb::{ReadableDatabase, ReadableTable};

use crate::{
    config::{StorageConfig, StorageError},
    fd::{FdBudget, PinnedDirs},
    lease::LeaseTable,
    meta::{self, BucketMeta, ObjectMeta},
    platform::{NativePlatformIo, PlatformIo},
};

pub trait MultipartCommitHook: Send + Sync {
    fn before_final_commit(&self, _upload_id: &str) -> Result<(), StorageError> {
        Ok(())
    }
    fn after_final_commit_uncertain(&self, _upload_id: &str) -> Result<(), StorageError> {
        Ok(())
    }
    fn on_rollback_write(&self, _upload_id: &str) -> Result<(), StorageError> {
        Ok(())
    }
    fn on_reconcile_read(&self, _upload_id: &str) -> Result<(), StorageError> {
        Ok(())
    }
}
pub struct NoopMultipartCommitHook;
impl MultipartCommitHook for NoopMultipartCommitHook {}

pub struct StorageEngine {
    pub(crate) db: redb::Database,
    pub(crate) index: DashMap<(String, String), Arc<ObjectMeta>>,
    pub(crate) publication: Mutex<()>,
    pub(crate) index_dirty: std::sync::atomic::AtomicBool,
    pub(crate) dirs: PinnedDirs,
    pub(crate) io: Arc<dyn PlatformIo>,
    pub(crate) hook: Arc<dyn MultipartCommitHook>,
    pub(crate) leases: LeaseTable,
    pub(crate) fd_provider: crate::fd::FdProvider,
    pub(crate) buffer_pool: crate::fd::BufferPool,
    pub(crate) staging: Arc<Mutex<std::collections::HashSet<[u8; 16]>>>,
    pub(crate) upload_locks: DashMap<String, Arc<Mutex<()>>>,
    pub(crate) config: StorageConfig,
}

pub(crate) fn db_error(error: impl std::fmt::Display) -> StorageError {
    StorageError::Metadata(error.to_string())
}
pub(crate) fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| i64::try_from(d.as_secs()).unwrap_or(i64::MAX))
}

impl StorageEngine {
    pub fn open(config: StorageConfig) -> Result<Self, StorageError> {
        Self::open_with_hooks(
            config,
            Arc::new(NativePlatformIo),
            Arc::new(NoopMultipartCommitHook),
        )
    }
    pub fn open_with_platform(
        config: StorageConfig,
        io: Arc<dyn PlatformIo>,
    ) -> Result<Self, StorageError> {
        Self::open_with_hooks(config, io, Arc::new(NoopMultipartCommitHook))
    }
    pub fn open_with_hooks(
        config: StorageConfig,
        io: Arc<dyn PlatformIo>,
        hook: Arc<dyn MultipartCommitHook>,
    ) -> Result<Self, StorageError> {
        if config.packed_threshold_bytes > 0 {
            return Err(StorageError::UnsupportedPhase1("packed object storage"));
        }
        let limit = rustix::process::getrlimit(rustix::process::Resource::Nofile)
            .current
            .unwrap_or(u64::MAX);
        let _budget = FdBudget::calculate(
            limit,
            config.fd_cache_size,
            config.max_concurrent_reads,
            config.fd_reserve,
        )?;
        let dirs = PinnedDirs::open(&config.data_dir, io.as_ref(), config.sync_mode)?;
        let db =
            redb::Database::create(config.data_dir.join("metadata.db")).map_err(
                |error| match error {
                    redb::DatabaseError::DatabaseAlreadyOpen => StorageError::DatabaseLocked,
                    other => db_error(other),
                },
            )?;
        let write = db.begin_write().map_err(db_error)?;
        {
            write.open_table(meta::BUCKETS).map_err(db_error)?;
            write.open_table(meta::OBJECTS).map_err(db_error)?;
            write.open_table(meta::SEGMENTS).map_err(db_error)?;
            write.open_table(meta::MULTIPART).map_err(db_error)?;
            write.open_table(meta::GC_QUEUE).map_err(db_error)?;
            write.open_table(meta::META_SEQ).map_err(db_error)?;
        }
        write.commit().map_err(db_error)?;
        recover_multipart(&db, &config.data_dir)?;
        if config.buffer_pool_chunks == 0 || config.stream_chunk_size == 0 {
            return Err(StorageError::Metadata(
                "buffer pool configuration must be nonzero".into(),
            ));
        }
        let buffer_pool =
            crate::fd::BufferPool::new(config.buffer_pool_chunks, config.stream_chunk_size);
        let fd_provider = crate::fd::FdProvider::new(config.max_concurrent_reads);
        let engine = Self {
            db,
            index: DashMap::new(),
            publication: Mutex::new(()),
            index_dirty: std::sync::atomic::AtomicBool::new(false),
            dirs,
            io,
            hook,
            leases: LeaseTable::default(),
            fd_provider,
            buffer_pool,
            staging: Arc::new(Mutex::new(std::collections::HashSet::new())),
            upload_locks: DashMap::new(),
            config,
        };
        engine.run_gc()?;
        {
            let read = engine.db.begin_read().map_err(db_error)?;
            let objects = read.open_table(meta::OBJECTS).map_err(db_error)?;
            for entry in objects.iter().map_err(db_error)? {
                let (key, value) = entry.map_err(db_error)?;
                let (bucket, key) = key.value();
                engine.index.insert(
                    (bucket.to_owned(), key.to_owned()),
                    Arc::new(meta::decode(value.value())?),
                );
            }
        }
        recover_segments(&engine.db, &engine.config.data_dir)?;
        Ok(engine)
    }
    pub fn create_bucket(&self, bucket: &str, public_read: bool) -> Result<(), StorageError> {
        let _guard = self.publication.lock().map_err(db_error)?;
        let txn = self.db.begin_write().map_err(db_error)?;
        {
            let mut table = txn.open_table(meta::BUCKETS).map_err(db_error)?;
            if table.get(bucket).map_err(db_error)?.is_some() {
                return Err(StorageError::BucketAlreadyExists);
            }
            table
                .insert(
                    bucket,
                    meta::encode(&BucketMeta {
                        created_at: now(),
                        public_read,
                    })?
                    .as_slice(),
                )
                .map_err(db_error)?;
        }
        txn.commit().map_err(db_error)
    }
    pub fn head_bucket(&self, bucket: &str) -> Result<BucketMeta, StorageError> {
        let txn = self.db.begin_read().map_err(db_error)?;
        let table = txn.open_table(meta::BUCKETS).map_err(db_error)?;
        let value = table
            .get(bucket)
            .map_err(db_error)?
            .ok_or(StorageError::NoSuchBucket)?;
        meta::decode(value.value())
    }
    pub fn list_buckets(&self) -> Result<Vec<(String, BucketMeta)>, StorageError> {
        let txn = self.db.begin_read().map_err(db_error)?;
        let table = txn.open_table(meta::BUCKETS).map_err(db_error)?;
        let mut buckets = Vec::new();
        for entry in table.iter().map_err(db_error)? {
            let (key, value) = entry.map_err(db_error)?;
            buckets.push((key.value().to_owned(), meta::decode(value.value())?));
        }
        Ok(buckets)
    }
}

impl StorageEngine {
    pub fn begin_blob_write(
        &self,
        expected_len: Option<u64>,
    ) -> Result<crate::io_ops::StagedBlobWriter, StorageError> {
        use std::os::fd::AsFd;
        let mut id = [0_u8; 16];
        getrandom::fill(&mut id).map_err(db_error)?;
        let name = format!("{}.part", hex::encode(id));
        let cold = self.config.cold_write_threshold > 0
            && expected_len.is_some_and(|n| n >= self.config.cold_write_threshold);
        let fd = self
            .io
            .openat_create_tmp(self.dirs.tmp.as_fd(), &name, cold)?;
        let tmp = std::fs::File::from(self.dirs.tmp.as_fd().try_clone_to_owned()?);
        let shard = std::fs::File::from(
            self.dirs.shards[usize::from(id[0])]
                .as_fd()
                .try_clone_to_owned()?,
        );
        self.staging.lock().map_err(db_error)?.insert(id);
        Ok(crate::io_ops::StagedBlobWriter::new(
            fd.into(),
            tmp,
            shard,
            name,
            id,
            (self.config.sync_mode, cold),
            (Arc::clone(&self.io), Arc::clone(&self.staging)),
        ))
    }
    pub fn get_pinned(
        &self,
        bucket: &str,
        key: &str,
    ) -> Result<Option<crate::lease::PinnedObject>, StorageError> {
        let _guard = self.publication.lock().map_err(db_error)?;
        self.ensure_index_consistent()?;
        self.head_bucket(bucket)?;
        Ok(self
            .index
            .get(&(bucket.to_owned(), key.to_owned()))
            .map(|value| self.leases.pin(Arc::clone(value.value()))))
    }
    pub fn open_blob_reader(
        &self,
        pinned: &crate::lease::PinnedObject,
    ) -> Result<crate::fd::PinnedBlobFd, StorageError> {
        use std::os::fd::AsFd;
        let crate::meta::ObjectLocation::Blob { blob_id } = pinned.meta.location else {
            return Err(StorageError::UnsupportedPhase1("packed reads"));
        };
        self.fd_provider
            .open(
                self.io.as_ref(),
                self.dirs.shards[usize::from(blob_id[0])].as_fd(),
                &hex::encode(blob_id),
            )
            .map_err(|error| match error {
                StorageError::Io(e) if e.kind() == std::io::ErrorKind::NotFound => {
                    StorageError::CorruptedObject
                }
                other => other,
            })
    }
    pub fn read_slice_single_block(
        &self,
        pinned: &crate::lease::PinnedObject,
        offset: u64,
        len: u64,
    ) -> Result<bytes::Bytes, StorageError> {
        use std::os::fd::AsFd;
        if offset
            .checked_add(len)
            .is_none_or(|end| end > pinned.meta.size)
        {
            return Err(StorageError::CorruptedObject);
        }
        let fd = self.open_blob_reader(pinned)?;
        let mut data = vec![0_u8; usize::try_from(len).map_err(db_error)?];
        let mut done = 0;
        while done < data.len() {
            let n = self
                .io
                .pread(fd.fd.as_fd(), &mut data[done..], offset + done as u64)?;
            if n == 0 {
                return Err(StorageError::CorruptedObject);
            }
            done += n;
        }
        Ok(data.into())
    }
    pub fn publish_blob<F>(
        &self,
        bucket: &str,
        key: &str,
        staged: crate::io_ops::StagedBlob,
        content_type: String,
        user_meta: std::collections::BTreeMap<String, String>,
        precondition: F,
    ) -> Result<ObjectMeta, StorageError>
    where
        F: FnOnce(Option<&ObjectMeta>) -> Result<(), StorageError>,
    {
        let _guard = self.publication.lock().map_err(db_error)?;
        self.ensure_index_consistent()?;
        self.head_bucket(bucket)?;
        let previous = self
            .index
            .get(&(bucket.to_owned(), key.to_owned()))
            .map(|v| Arc::clone(v.value()));
        precondition(previous.as_deref())?;
        let txn = self.db.begin_write().map_err(db_error)?;
        let generation;
        let meta;
        {
            let mut seq = txn.open_table(meta::META_SEQ).map_err(db_error)?;
            generation = seq
                .get("generation")
                .map_err(db_error)?
                .map_or(0, |v| v.value())
                .checked_add(1)
                .ok_or_else(|| StorageError::Metadata("generation overflow".into()))?;
            seq.insert("generation", generation).map_err(db_error)?;
            drop(seq);
            meta = ObjectMeta {
                generation,
                location: meta::ObjectLocation::Blob {
                    blob_id: staged.blob_id,
                },
                size: staged.size,
                etag: staged.etag.clone(),
                last_modified: now(),
                content_type,
                user_meta,
            };
            let mut objects = txn.open_table(meta::OBJECTS).map_err(db_error)?;
            objects
                .insert((bucket, key), meta::encode(&meta)?.as_slice())
                .map_err(db_error)?;
            if let Some(old) = &previous {
                crate::operations::queue_location(&txn, &old.location)?;
            }
        }
        if let Err(error) = txn.commit() {
            self.index_dirty
                .store(true, std::sync::atomic::Ordering::Release);
            let _ = self.ensure_index_consistent();
            return Err(db_error(error));
        }
        self.index
            .insert((bucket.to_owned(), key.to_owned()), Arc::new(meta.clone()));
        if let Some(old) = previous {
            self.leases.mark_pending((&old.location).into());
        }
        Ok(meta)
    }
}

fn recover_multipart(db: &redb::Database, data_dir: &std::path::Path) -> Result<(), StorageError> {
    use std::collections::HashSet;
    let txn = db.begin_write().map_err(db_error)?;
    let mut referenced = HashSet::new();
    {
        let mut table = txn.open_table(meta::MULTIPART).map_err(db_error)?;
        let mut recovering = Vec::new();
        for row in table.iter().map_err(db_error)? {
            let (id, value) = row.map_err(db_error)?;
            let mut upload: meta::MultipartMeta = meta::decode(value.value())?;
            if matches!(upload.state, meta::MultipartState::Completing) {
                upload.state = meta::MultipartState::Active;
                recovering.push((id.value().to_owned(), upload.clone()));
            }
            if matches!(upload.state, meta::MultipartState::Active) {
                referenced.extend(upload.parts.values().map(|part| part.tmp_name.clone()));
            }
        }
        for (id, upload) in recovering {
            table
                .insert(id.as_str(), meta::encode(&upload)?.as_slice())
                .map_err(db_error)?;
        }
    }
    txn.commit().map_err(db_error)?;
    for entry in std::fs::read_dir(data_dir.join("tmp"))? {
        let entry = entry?;
        let name = entry.file_name();
        if !referenced.contains(&name.to_string_lossy().into_owned())
            && entry.file_type()?.is_file()
        {
            std::fs::remove_file(entry.path())?;
        }
    }
    Ok(())
}

impl StorageEngine {
    pub fn read_slice_chunk(
        &self,
        fd: std::os::fd::BorrowedFd<'_>,
        offset: u64,
        len: usize,
    ) -> Result<bytes::Bytes, StorageError> {
        if len > self.config.stream_chunk_size {
            return Err(StorageError::Metadata(
                "requested chunk exceeds pool size".into(),
            ));
        }
        let mut buffer = self.buffer_pool.acquire()?;
        buffer.resize(len, 0);
        let mut done = 0;
        while done < len {
            let n = self.io.pread(
                fd,
                &mut buffer[done..],
                offset
                    .checked_add(done as u64)
                    .ok_or(StorageError::CorruptedObject)?,
            )?;
            if n == 0 {
                return Err(StorageError::CorruptedObject);
            }
            done += n;
        }
        Ok(bytes::Bytes::from_owner(buffer))
    }
}

fn recover_segments(db: &redb::Database, data_dir: &std::path::Path) -> Result<(), StorageError> {
    let txn = db.begin_read().map_err(db_error)?;
    let segments = txn.open_table(meta::SEGMENTS).map_err(db_error)?;
    for row in segments.iter().map_err(db_error)? {
        let (id, value) = row.map_err(db_error)?;
        let segment: meta::SegmentMeta = meta::decode(value.value())?;
        let file = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(
                data_dir
                    .join("segments")
                    .join(format!("seg-{:08}.dat", id.value())),
            )
            .map_err(|_| StorageError::CorruptedObject)?;
        let actual = file.metadata()?.len();
        if actual < segment.committed_len {
            return Err(StorageError::CorruptedObject);
        }
        if actual > segment.committed_len {
            file.set_len(segment.committed_len)?;
            file.sync_all()?;
        }
    }
    Ok(())
}

impl StorageEngine {
    pub(crate) fn ensure_index_consistent(&self) -> Result<(), StorageError> {
        use std::{collections::HashMap, sync::atomic::Ordering};
        if !self.index_dirty.load(Ordering::Acquire) {
            return Ok(());
        }
        let txn = self.db.begin_read().map_err(db_error)?;
        let objects = txn.open_table(meta::OBJECTS).map_err(db_error)?;
        let mut current = HashMap::new();
        for row in objects.iter().map_err(db_error)? {
            let (key, value) = row.map_err(db_error)?;
            let (bucket, key) = key.value();
            current.insert(
                (bucket.to_owned(), key.to_owned()),
                Arc::new(meta::decode::<ObjectMeta>(value.value())?),
            );
        }
        for entry in &self.index {
            if current
                .get(entry.key())
                .is_none_or(|object| object.generation != entry.value().generation)
            {
                self.leases.mark_pending((&entry.value().location).into());
            }
        }
        self.index.clear();
        for (key, object) in current {
            self.index.insert(key, object);
        }
        self.index_dirty.store(false, Ordering::Release);
        Ok(())
    }
}
