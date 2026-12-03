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
    fn before_packed_commit(&self) -> Result<(), StorageError> {
        Ok(())
    }
    fn simulate_packed_commit_rollback(&self) -> bool {
        false
    }
    fn after_packed_commit_uncertain(&self) -> Result<(), StorageError> {
        Ok(())
    }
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
    fn on_read_snapshot_between_bucket_and_object(&self, _bucket: &str, _key: &str) {}
}
pub struct NoopMultipartCommitHook;
impl MultipartCommitHook for NoopMultipartCommitHook {}

/// Optional provenance that activates derivative destination protection.
pub type DerivedPublishPolicy = Option<meta::DerivedSource>;

pub struct OpenedReader {
    pub cached_fd: Arc<crate::fd::CachedFd>,
    pub base_offset: u64,
    pub length: u64,
}

#[derive(Debug)]
pub enum BucketReadSnapshot {
    MissingBucket,
    Present {
        bucket: BucketMeta,
        object: Option<crate::lease::PinnedObject>,
    },
}

pub struct StorageEngine {
    pub(crate) db: redb::Database,
    pub(crate) index: DashMap<(String, String), Arc<ObjectMeta>>,
    pub(crate) buckets: DashMap<String, BucketMeta>,
    pub(crate) publication: Mutex<()>,
    pub(crate) index_dirty: std::sync::atomic::AtomicBool,
    pub(crate) dirs: Arc<PinnedDirs>,
    pub(crate) io: Arc<dyn PlatformIo>,
    pub(crate) hook: Arc<dyn MultipartCommitHook>,
    pub(crate) leases: LeaseTable,
    pub(crate) fd_provider: crate::fd::FdProvider,
    pub(crate) budget: FdBudget,
    pub(crate) write_maint_pool: crate::fd::WriteMaintenancePool,
    pub(crate) active_segment: Mutex<crate::packed::ActiveSegmentState>,
    pub(crate) buffer_pool: crate::fd::BufferPool,
    pub(crate) tail_cache: crate::tail_cache::TailSliceCache,
    pub(crate) read_backend: Arc<dyn crate::read_backend::ReadBackend>,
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
        let limit = rustix::process::getrlimit(rustix::process::Resource::Nofile)
            .current
            .unwrap_or(u64::MAX);
        if config.segment_max_bytes == 0
            || !config.compact_min_dead_ratio.is_finite()
            || !(0.0 < config.compact_min_dead_ratio && config.compact_min_dead_ratio <= 1.0)
        {
            return Err(StorageError::InvalidArgument(
                "invalid segment size or compaction ratio".into(),
            ));
        }
        if config.tail_cache_max_slice == 0 || config.tail_cache_max_slice > u64::from(u32::MAX) {
            return Err(StorageError::InvalidArgument(
                "invalid tail_cache_max_slice".into(),
            ));
        }
        let budget = FdBudget::calculate_phase2(
            limit,
            config.fd_cache_size,
            config.max_concurrent_reads,
            config.fd_reserve,
            config.max_write_maintenance_fds,
            config.derivatives_enabled,
        )?;
        let dirs = Arc::new(PinnedDirs::open(
            &config.data_dir,
            io.as_ref(),
            config.sync_mode,
        )?);
        let db =
            redb::Database::create(config.data_dir.join("metadata.db")).map_err(
                |error| match error {
                    redb::DatabaseError::DatabaseAlreadyOpen => StorageError::DatabaseLocked,
                    other => db_error(other),
                },
            )?;
        let write = db.begin_write().map_err(db_error)?;
        {
            let mut buckets = write.open_table(meta::BUCKETS).map_err(db_error)?;
            let mut legacy = Vec::new();
            for row in buckets.iter().map_err(db_error)? {
                let (name, value) = row.map_err(db_error)?;
                let mut bucket: BucketMeta = meta::decode(value.value())?;
                if bucket.bucket_id == [0; 16] {
                    bucket.bucket_id = meta::new_bucket_id()?;
                    legacy.push((name.value().to_owned(), bucket));
                }
            }
            for (name, bucket) in legacy {
                buckets
                    .insert(name.as_str(), meta::encode(&bucket)?.as_slice())
                    .map_err(db_error)?;
            }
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
        let fd_provider =
            crate::fd::FdProvider::with_cache(budget.fd_cache_size, budget.max_concurrent_reads);
        let write_maint_pool =
            crate::fd::WriteMaintenancePool::new(budget.max_write_maintenance_fds);
        let tail_cache = crate::tail_cache::TailSliceCache::new(
            config.tail_cache_bytes,
            config.tail_cache_max_slice,
            config.inline_read_threshold,
        );
        let read_backend = crate::read_backend::build_read_backend(
            config.io_engine,
            Arc::clone(&io),
            &dirs,
            fd_provider.clone(),
        )?;
        let engine = Self {
            db,
            index: DashMap::new(),
            buckets: DashMap::new(),
            publication: Mutex::new(()),
            index_dirty: std::sync::atomic::AtomicBool::new(false),
            dirs,
            io,
            hook,
            leases: LeaseTable::default(),
            fd_provider,
            budget,
            write_maint_pool,
            active_segment: Mutex::new(crate::packed::ActiveSegmentState::default()),
            buffer_pool,
            tail_cache,
            read_backend,
            staging: Arc::new(Mutex::new(std::collections::HashSet::new())),
            upload_locks: DashMap::new(),
            config,
        };
        recover_segments(&engine)?;
        engine.run_gc()?;
        {
            let read = engine.db.begin_read().map_err(db_error)?;
            let buckets = read.open_table(meta::BUCKETS).map_err(db_error)?;
            for entry in buckets.iter().map_err(db_error)? {
                let (key, value) = entry.map_err(db_error)?;
                engine
                    .buckets
                    .insert(key.value().to_owned(), meta::decode(value.value())?);
            }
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
        Ok(engine)
    }
    pub fn create_bucket(&self, bucket: &str, public_read: bool) -> Result<(), StorageError> {
        let _guard = self.publication.lock().map_err(db_error)?;
        let txn = self.db.begin_write().map_err(db_error)?;
        let bucket_meta = BucketMeta {
            created_at: now(),
            public_read,
            bucket_id: meta::new_bucket_id()?,
        };
        {
            let mut table = txn.open_table(meta::BUCKETS).map_err(db_error)?;
            if table.get(bucket).map_err(db_error)?.is_some() {
                return Err(StorageError::BucketAlreadyExists);
            }
            table
                .insert(bucket, meta::encode(&bucket_meta)?.as_slice())
                .map_err(db_error)?;
        }
        txn.commit().map_err(db_error)?;
        self.buckets.insert(bucket.to_owned(), bucket_meta);
        Ok(())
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
    pub fn ensure_bucket_id(&self, bucket: &str) -> Result<BucketMeta, StorageError> {
        if let Some(value) = self.buckets.get(bucket)
            && value.bucket_id != [0; 16]
        {
            return Ok(value.clone());
        }
        let _guard = self.publication.lock().map_err(db_error)?;
        let txn = self.db.begin_write().map_err(db_error)?;
        let result;
        {
            let mut table = txn.open_table(meta::BUCKETS).map_err(db_error)?;
            result = {
                let value = table
                    .get(bucket)
                    .map_err(db_error)?
                    .ok_or(StorageError::NoSuchBucket)?;
                let mut value: BucketMeta = meta::decode(value.value())?;
                if value.bucket_id == [0; 16] {
                    value.bucket_id = meta::new_bucket_id()?;
                }
                value
            };
            table
                .insert(bucket, meta::encode(&result)?.as_slice())
                .map_err(db_error)?;
        }
        txn.commit().map_err(db_error)?;
        self.buckets.insert(bucket.to_owned(), result.clone());
        Ok(result)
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
    pub fn max_connections(&self) -> usize {
        self.budget.max_connections
    }
    pub fn write_maintenance_pool(&self) -> &crate::fd::WriteMaintenancePool {
        &self.write_maint_pool
    }
    pub fn fd_provider(&self) -> &crate::fd::FdProvider {
        &self.fd_provider
    }
    pub fn fd_wait_timeout(&self) -> std::time::Duration {
        std::time::Duration::from_millis(self.config.fd_wait_timeout_ms)
    }
    pub fn packed_threshold_bytes(&self) -> u64 {
        self.config.packed_threshold_bytes
    }
    pub fn begin_blob_write(
        &self,
        expected_len: Option<u64>,
    ) -> Result<crate::io_ops::StagedBlobWriter, StorageError> {
        self.begin_blob_write_with_permit(expected_len, None)
    }
    pub fn begin_blob_write_with_permit(
        &self,
        expected_len: Option<u64>,
        permit: Option<crate::fd::WriteMaintenancePermit>,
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
        self.staging.lock().map_err(db_error)?.insert(id);
        crate::io_ops::StagedBlobWriter::new_with_pinned_dirs(
            fd.into(),
            Arc::clone(&self.dirs),
            name,
            id,
            expected_len,
            (self.config.sync_mode, cold),
            (Arc::clone(&self.io), Arc::clone(&self.staging)),
            permit,
        )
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
    pub(crate) fn reader_extent(meta: &ObjectMeta) -> Result<(u64, u64), StorageError> {
        match meta.location {
            meta::ObjectLocation::Blob { .. } => Ok((0, meta.size)),
            meta::ObjectLocation::Packed { offset, length, .. } if length == meta.size => {
                Ok((offset, length))
            }
            _ => Err(StorageError::CorruptedObject),
        }
    }
    pub fn try_open_reader_cached(
        &self,
        pinned: &crate::lease::PinnedObject,
    ) -> Option<OpenedReader> {
        let (base_offset, length) = Self::reader_extent(&pinned.meta).ok()?;
        let cached_fd = self
            .fd_provider
            .get_cached(&(&pinned.meta.location).into())?;
        Some(OpenedReader {
            cached_fd,
            base_offset,
            length,
        })
    }
    fn open_meta_with_permit(
        &self,
        meta: &ObjectMeta,
        permit: crate::fd::FdPermit,
    ) -> Result<OpenedReader, StorageError> {
        use std::os::fd::AsFd;
        let (base_offset, length) = Self::reader_extent(meta)?;
        let (dir, name) = match meta.location {
            meta::ObjectLocation::Blob { blob_id } => (
                self.dirs.shards[usize::from(blob_id[0])].as_fd(),
                hex::encode(blob_id),
            ),
            meta::ObjectLocation::Packed { segment_id, .. } => (
                self.dirs.segments.as_fd(),
                crate::packed::segment_file_name(segment_id),
            ),
        };
        let use_noatime = self.config.read_hint != crate::config::ReadHintPolicy::Off;
        let cached_fd = self
            .fd_provider
            .open_with_permit_noatime(
                (&meta.location).into(),
                permit,
                self.io.as_ref(),
                dir,
                &name,
                use_noatime,
            )
            .map_err(|e| match e {
                StorageError::Io(e) if e.kind() == std::io::ErrorKind::NotFound => {
                    StorageError::CorruptedObject
                }
                other => other,
            })?;
        Ok(OpenedReader {
            cached_fd,
            base_offset,
            length,
        })
    }
    pub fn open_reader_with_permit(
        &self,
        pinned: &crate::lease::PinnedObject,
        permit: crate::fd::FdPermit,
    ) -> Result<OpenedReader, StorageError> {
        self.open_meta_with_permit(&pinned.meta, permit)
    }
    pub async fn open_reader_async(
        self: &Arc<Self>,
        pinned: &crate::lease::PinnedObject,
    ) -> Result<OpenedReader, StorageError> {
        if let Some(reader) = self.try_open_reader_cached(pinned) {
            return Ok(reader);
        }
        let permit = self
            .fd_provider
            .acquire_permit_async(self.fd_wait_timeout())
            .await?;
        let engine = Arc::clone(self);
        let meta = Arc::clone(&pinned.meta);
        tokio::task::spawn_blocking(move || engine.open_meta_with_permit(&meta, permit))
            .await
            .map_err(db_error)?
    }
    pub fn read_slice_single_block(
        &self,
        pinned: &crate::lease::PinnedObject,
        offset: u64,
        len: u64,
    ) -> Result<bytes::Bytes, StorageError> {
        let reader = match self.try_open_reader_cached(pinned) {
            Some(reader) => reader,
            None => self.open_reader_with_permit(
                pinned,
                self.fd_provider
                    .try_acquire_permit()
                    .ok_or(StorageError::SlowDown)?,
            )?,
        };
        self.read_slice_single_block_with_reader(&reader, offset, len)
    }
    pub fn read_slice_single_block_with_reader(
        &self,
        reader: &OpenedReader,
        offset: u64,
        len: u64,
    ) -> Result<bytes::Bytes, StorageError> {
        use std::os::fd::AsFd;
        if offset
            .checked_add(len)
            .is_none_or(|end| end > reader.length)
        {
            return Err(StorageError::CorruptedObject);
        }
        let physical_offset = reader
            .base_offset
            .checked_add(offset)
            .ok_or(StorageError::CorruptedObject)?;
        let mut data = vec![0_u8; usize::try_from(len).map_err(db_error)?];
        let mut done = 0;
        while done < data.len() {
            let n = match self.io.pread(
                reader.cached_fd.fd.as_fd(),
                &mut data[done..],
                physical_offset
                    .checked_add(done as u64)
                    .ok_or(StorageError::CorruptedObject)?,
            ) {
                Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
                result => result?,
            };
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
        self.publish_blob_with_derived(
            bucket,
            key,
            staged,
            content_type,
            user_meta,
            None,
            precondition,
        )
    }
    #[allow(clippy::too_many_arguments)]
    pub fn publish_blob_with_derived<F>(
        &self,
        bucket: &str,
        key: &str,
        staged: crate::io_ops::StagedBlob,
        content_type: String,
        user_meta: std::collections::BTreeMap<String, String>,
        derived_source: DerivedPublishPolicy,
        precondition: F,
    ) -> Result<ObjectMeta, StorageError>
    where
        F: FnOnce(Option<&ObjectMeta>) -> Result<(), StorageError>,
    {
        self.publish_blob_inner(
            bucket,
            key,
            staged,
            content_type,
            user_meta,
            derived_source,
            None,
            precondition,
        )
    }
    #[allow(clippy::too_many_arguments)]
    pub fn publish_blob_for_destination_instance<F>(
        &self,
        bucket: &str,
        key: &str,
        staged: crate::io_ops::StagedBlob,
        content_type: String,
        user_meta: std::collections::BTreeMap<String, String>,
        derived_source: meta::DerivedSource,
        expected_dst_bucket_id: [u8; 16],
        precondition: F,
    ) -> Result<ObjectMeta, StorageError>
    where
        F: FnOnce(Option<&ObjectMeta>) -> Result<(), StorageError>,
    {
        self.publish_blob_inner(
            bucket,
            key,
            staged,
            content_type,
            user_meta,
            Some(derived_source),
            Some(expected_dst_bucket_id),
            precondition,
        )
    }
    #[allow(clippy::too_many_arguments)]
    fn publish_blob_inner<F>(
        &self,
        bucket: &str,
        key: &str,
        staged: crate::io_ops::StagedBlob,
        content_type: String,
        user_meta: std::collections::BTreeMap<String, String>,
        derived_source: DerivedPublishPolicy,
        expected_dst_bucket_id: Option<[u8; 16]>,
        precondition: F,
    ) -> Result<ObjectMeta, StorageError>
    where
        F: FnOnce(Option<&ObjectMeta>) -> Result<(), StorageError>,
    {
        use std::os::fd::AsFd;
        let mut commit_attempted = false;
        let result = (|| {
            let _guard = self.publication.lock().map_err(db_error)?;
            self.ensure_index_consistent()?;
            self.head_bucket(bucket)?;
            let previous = self
                .index
                .get(&(bucket.to_owned(), key.to_owned()))
                .map(|v| Arc::clone(v.value()));
            precondition(previous.as_deref())?;
            let txn = self.db.begin_write().map_err(db_error)?;
            self.check_derived_destination(
                &txn,
                bucket,
                previous.as_deref(),
                derived_source.as_ref(),
                expected_dst_bucket_id,
            )?;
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
                    derived_source,
                };
                let mut objects = txn.open_table(meta::OBJECTS).map_err(db_error)?;
                objects
                    .insert((bucket, key), meta::encode(&meta)?.as_slice())
                    .map_err(db_error)?;
                if let Some(old) = &previous {
                    crate::operations::dereference_location_in_txn(&txn, &old.location)?;
                }
            }
            commit_attempted = true;
            if let Err(error) = txn.commit() {
                self.index_dirty
                    .store(true, std::sync::atomic::Ordering::Release);
                let _ = self.ensure_index_consistent();
                return Err(db_error(error));
            }
            self.index
                .insert((bucket.to_owned(), key.to_owned()), Arc::new(meta.clone()));
            if let Some(old) = previous
                && matches!(old.location, meta::ObjectLocation::Blob { .. })
            {
                self.leases.mark_pending((&old.location).into());
            }
            Ok(meta)
        })();
        if result.is_err() && !commit_attempted {
            let shard = self.dirs.shards[usize::from(staged.blob_id[0])].as_fd();
            let _ = self.io.unlinkat_file(shard, &hex::encode(staged.blob_id));
        }
        result
    }
    pub(crate) fn check_derived_destination(
        &self,
        txn: &redb::WriteTransaction,
        dst_bucket: &str,
        previous: Option<&ObjectMeta>,
        source: Option<&meta::DerivedSource>,
        expected_dst_bucket_id: Option<[u8; 16]>,
    ) -> Result<(), StorageError> {
        let Some(source) = source else {
            return Ok(());
        };
        let buckets = txn.open_table(meta::BUCKETS).map_err(db_error)?;
        let lookup = |name: &str| -> Result<Option<BucketMeta>, StorageError> {
            buckets
                .get(name)
                .map_err(db_error)?
                .map(|v| meta::decode(v.value()))
                .transpose()
        };
        if source.src_bucket_id == [0; 16]
            || lookup(&source.src_bucket)?.is_none_or(|b| b.bucket_id != source.src_bucket_id)
        {
            return Err(StorageError::PreconditionFailed);
        }
        if let Some(dst_id) = expected_dst_bucket_id
            && (dst_id == [0; 16] || lookup(dst_bucket)?.is_none_or(|b| b.bucket_id != dst_id))
        {
            return Err(StorageError::PreconditionFailed);
        }
        if let Some(previous) = previous {
            let prior = previous
                .derived_source
                .as_ref()
                .ok_or(StorageError::PreconditionFailed)?;
            if prior.src_bucket != source.src_bucket
                || prior.src_key != source.src_key
                || (prior.src_bucket_id == source.src_bucket_id
                    && prior.src_generation > source.src_generation)
            {
                return Err(StorageError::PreconditionFailed);
            }
        }
        Ok(())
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
            let n = match self.io.pread(
                fd,
                &mut buffer[done..],
                offset
                    .checked_add(done as u64)
                    .ok_or(StorageError::CorruptedObject)?,
            ) {
                Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
                result => result?,
            };
            if n == 0 {
                return Err(StorageError::CorruptedObject);
            }
            done += n;
        }
        Ok(bytes::Bytes::from_owner(buffer))
    }
}

fn recover_segments(engine: &StorageEngine) -> Result<(), StorageError> {
    use std::{collections::HashMap, os::fd::AsFd};
    let txn = engine.db.begin_read().map_err(db_error)?;
    let segments = txn.open_table(meta::SEGMENTS).map_err(db_error)?;
    let objects = txn.open_table(meta::OBJECTS).map_err(db_error)?;
    let mut rows = HashMap::new();
    for row in segments.iter().map_err(db_error)? {
        let (id, value) = row.map_err(db_error)?;
        let segment: meta::SegmentMeta = meta::decode(value.value())?;
        rows.insert(id.value(), segment);
    }
    for row in objects.iter().map_err(db_error)? {
        let (_, value) = row.map_err(db_error)?;
        let object: ObjectMeta = meta::decode(value.value())?;
        if let meta::ObjectLocation::Packed {
            segment_id,
            offset,
            length,
        } = object.location
        {
            let segment = rows.get(&segment_id).ok_or(StorageError::CorruptedObject)?;
            if segment.state == meta::SegmentState::Retired
                || offset < crate::packed::PACKED_HEADER_LEN
                || length != object.size
                || offset
                    .checked_add(length)
                    .is_none_or(|end| end > segment.committed_len)
            {
                return Err(StorageError::CorruptedObject);
            }
        }
    }
    let dir = engine.config.data_dir.join("segments");
    let mut tails = Vec::new();
    for (&id, segment) in &rows {
        if segment.state == meta::SegmentState::Retired {
            continue;
        }
        let name = crate::packed::segment_file_name(id);
        let fd = engine
            .io
            .openat_read(engine.dirs.segments.as_fd(), &name)
            .map_err(|_| StorageError::CorruptedObject)?;
        let actual = std::fs::File::from(fd).metadata()?.len();
        if actual < segment.committed_len {
            return Err(StorageError::CorruptedObject);
        }
        if actual > segment.committed_len {
            tails.push((name, segment.committed_len));
        }
    }
    drop(objects);
    drop(segments);
    drop(txn);
    for (name, length) in tails {
        let fd = engine
            .io
            .openat_segment_rw(engine.dirs.segments.as_fd(), &name, false, false)?;
        engine.io.ftruncate_file(fd.as_fd(), length)?;
        engine.io.sync_file(fd.as_fd(), engine.config.sync_mode)?;
    }
    for entry in std::fs::read_dir(dir)? {
        let entry = entry?;
        let Some(id) = entry
            .file_name()
            .to_str()
            .and_then(crate::packed::parse_segment_file_name)
        else {
            continue;
        };
        if rows
            .get(&id)
            .is_none_or(|segment| segment.state == meta::SegmentState::Retired)
        {
            engine.io.unlinkat_file(
                engine.dirs.segments.as_fd(),
                &crate::packed::segment_file_name(id),
            )?;
        }
    }
    let write = engine.db.begin_write().map_err(db_error)?;
    {
        let mut table = write.open_table(meta::SEGMENTS).map_err(db_error)?;
        for (id, segment) in rows {
            if segment.state == meta::SegmentState::Retired {
                table.remove(id).map_err(db_error)?;
            }
        }
    }
    write.commit().map_err(db_error)?;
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
        self.index.retain(|key, old| {
            if current.get(key).is_some_and(|object| {
                object.generation == old.generation && object.location == old.location
            }) {
                return true;
            }
            if matches!(old.location, meta::ObjectLocation::Blob { .. }) {
                self.leases.mark_pending((&old.location).into());
            }
            current.contains_key(key)
        });
        for (key, object) in current {
            if self.index.get(&key).is_none_or(|old| {
                old.generation != object.generation || old.location != object.location
            }) {
                self.index.insert(key, object);
            }
        }
        let buckets = txn.open_table(meta::BUCKETS).map_err(db_error)?;
        let mut current_buckets = HashMap::new();
        for row in buckets.iter().map_err(db_error)? {
            let (key, value) = row.map_err(db_error)?;
            current_buckets.insert(
                key.value().to_owned(),
                meta::decode::<BucketMeta>(value.value())?,
            );
        }
        self.buckets
            .retain(|key, _| current_buckets.contains_key(key));
        for (key, bucket) in current_buckets {
            self.buckets.insert(key, bucket);
        }
        self.index_dirty.store(false, Ordering::Release);
        Ok(())
    }
}
