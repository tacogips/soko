use std::{os::fd::AsFd, sync::Arc};

use bytes::Bytes;

use crate::{
    config::{ActiveReadBackend, StorageError, TailCacheStats},
    engine::{BucketReadSnapshot, OpenedReader, StorageEngine, db_error},
    lease::{FileKey, PinnedObject},
    meta::ObjectLocation,
    platform::{EffectiveReadHint, classify_read_hint},
    read_backend::{OwnedReadBatch, OwnedReadBuf, OwnedReadFd, OwnedReadSlice},
    tail_cache::TailCacheKey,
};

const HINT_MODE_SEQUENTIAL: u8 = 1;
const HINT_MODE_RANDOM: u8 = 2;
const MAX_STREAMING_BATCH_CHUNKS: usize = 4;

impl StorageEngine {
    fn reconcile_if_dirty(&self) -> Result<(), StorageError> {
        if self.index_dirty.load(std::sync::atomic::Ordering::Acquire) {
            let _guard = self.publication.lock().map_err(db_error)?;
            self.ensure_index_consistent()?;
        }
        Ok(())
    }
    pub fn get_pinned(
        &self,
        bucket: &str,
        key: &str,
    ) -> Result<Option<crate::lease::PinnedObject>, StorageError> {
        self.reconcile_if_dirty()?;
        if !self.buckets.contains_key(bucket) {
            return Err(StorageError::NoSuchBucket);
        }
        Ok(self
            .index
            .get(&(bucket.to_owned(), key.to_owned()))
            .map(|value| self.leases.pin(Arc::clone(value.value()))))
    }
    pub fn get_pinned_with_bucket(
        &self,
        bucket: &str,
        key: &str,
    ) -> Result<BucketReadSnapshot, StorageError> {
        for _ in 0..8 {
            self.reconcile_if_dirty()?;
            let Some(before) = self.buckets.get(bucket).map(|entry| entry.clone()) else {
                return Ok(BucketReadSnapshot::MissingBucket);
            };
            if before.bucket_id == [0; 16] {
                match self.ensure_bucket_id(bucket) {
                    Ok(_) => continue,
                    Err(StorageError::NoSuchBucket) => {
                        return Ok(BucketReadSnapshot::MissingBucket);
                    }
                    Err(error) => return Err(error),
                }
            }
            self.hook
                .on_read_snapshot_between_bucket_and_object(bucket, key);
            let object = self
                .index
                .get(&(bucket.to_owned(), key.to_owned()))
                .map(|value| self.leases.pin(Arc::clone(value.value())));
            let Some(after) = self.buckets.get(bucket).map(|entry| entry.clone()) else {
                return Ok(BucketReadSnapshot::MissingBucket);
            };
            if before.bucket_id == after.bucket_id && before.public_read == after.public_read {
                return Ok(BucketReadSnapshot::Present {
                    bucket: before,
                    object,
                });
            }
        }
        Err(StorageError::BucketInstanceChanged)
    }
    #[must_use]
    pub fn active_io_engine(&self) -> ActiveReadBackend {
        self.read_backend.active_engine()
    }

    #[must_use]
    pub fn tail_cache_stats(&self) -> TailCacheStats {
        self.tail_cache.stats()
    }

    pub fn sync_tail_cache(&self) {
        self.tail_cache.sync_pending_tasks();
    }

    #[must_use]
    pub fn tail_cache_enabled(&self) -> bool {
        self.tail_cache.is_enabled()
    }

    /// Compute immutable `(FileKey, physical_offset, len)` for a pinned object slice.
    pub fn tail_cache_key(
        pinned: &PinnedObject,
        logical_offset: u64,
        len: u64,
    ) -> Result<TailCacheKey, StorageError> {
        let (base_offset, object_len) = Self::reader_extent(&pinned.meta)?;
        if logical_offset
            .checked_add(len)
            .is_none_or(|end| end > object_len)
        {
            return Err(StorageError::CorruptedObject);
        }
        let phys_offset = base_offset
            .checked_add(logical_offset)
            .ok_or(StorageError::CorruptedObject)?;
        if phys_offset.checked_add(len).is_none() {
            return Err(StorageError::CorruptedObject);
        }
        Ok(TailCacheKey {
            file_key: FileKey::from(&pinned.meta.location),
            phys_offset,
            len,
        })
    }

    /// Check whether `(logical_offset, len)` on `pinned` passes the tail eligibility & per-fill guard.
    #[must_use]
    pub fn is_tail_cache_eligible(
        &self,
        pinned: &PinnedObject,
        logical_offset: u64,
        len: u64,
    ) -> bool {
        self.tail_cache
            .is_eligible(pinned.meta.size, logical_offset, len)
    }

    /// Zero-syscall L1 lookup on an already-authorized `PinnedObject`.
    pub fn try_get_tail_cached(
        &self,
        pinned: &PinnedObject,
        logical_offset: u64,
        len: u64,
    ) -> Option<Bytes> {
        if !self.is_tail_cache_eligible(pinned, logical_offset, len) {
            return None;
        }
        let key = Self::tail_cache_key(pinned, logical_offset, len).ok()?;
        self.tail_cache.get(&key)
    }

    /// Apply advisory OS read hints (with `CachedFd` mode deduplication).
    pub fn advise_read(
        &self,
        reader: &OpenedReader,
        is_packed: bool,
        is_partial_range: bool,
        physical_offset: u64,
        slice_len: u64,
    ) {
        let hint = classify_read_hint(
            self.config.read_hint,
            is_packed,
            is_partial_range,
            physical_offset,
            slice_len,
        );
        let apply_fd_mode = match hint {
            EffectiveReadHint::None => return,
            EffectiveReadHint::Sequential { .. } => {
                reader.cached_fd.try_update_hint_mode(HINT_MODE_SEQUENTIAL)
            }
            EffectiveReadHint::Random { .. } => {
                reader.cached_fd.try_update_hint_mode(HINT_MODE_RANDOM)
            }
        };
        self.io
            .advise_read(reader.cached_fd.fd.as_fd(), hint, apply_fd_mode);
    }

    /// Attempt admitted L1 tail-cache miss fill (`Ok(Some(bytes))` when admitted & cached,
    /// `Ok(None)` when ineligible or byte-budget admission declined -> caller MUST bypass to
    /// normal streaming or `sendfile`). Acquires `FdPermit` off the blocking pool via `open_reader_async`.
    pub async fn try_read_and_cache_tail_async(
        self: &Arc<Self>,
        pinned: &Arc<PinnedObject>,
        logical_offset: u64,
        len: u64,
        is_partial_range: bool,
    ) -> Result<Option<Bytes>, StorageError> {
        if !self.is_tail_cache_eligible(pinned, logical_offset, len) {
            return Ok(None);
        }
        let key = Self::tail_cache_key(pinned, logical_offset, len)?;
        let Some(reserved) = self.tail_cache.try_reserve_fill(len) else {
            return Ok(None);
        };

        let reader = self.open_reader_async(pinned).await?;

        let engine = Arc::clone(self);
        let pinned = Arc::clone(pinned);
        tokio::task::spawn_blocking(move || {
            let is_packed = matches!(pinned.meta.location, ObjectLocation::Packed { .. });
            engine.advise_read(
                &reader,
                is_packed,
                is_partial_range,
                key.phys_offset,
                key.len,
            );
            let batch = OwnedReadBatch {
                fd: OwnedReadFd::Cached {
                    file_key: key.file_key,
                    fd: Arc::clone(&reader.cached_fd),
                },
                location_pin: Some(pinned),
                slices: vec![OwnedReadSlice {
                    offset: key.phys_offset,
                    buf: OwnedReadBuf::ReservedSlice(reserved),
                }],
            };
            let mut bufs = engine.read_backend.read_batch(batch)?;
            let Some(OwnedReadBuf::ReservedSlice(filled)) = bufs.pop() else {
                return Err(StorageError::Metadata(
                    "read backend returned unexpected buffer variant".into(),
                ));
            };
            let bytes = engine.tail_cache.insert(key, filled);
            Ok(Some(bytes))
        })
        .await
        .map_err(db_error)?
    }

    /// Read a single inline slice through `ReadBackend` using owned `Vec<u8>` + `Arc<PinnedObject>`.
    pub fn read_slice_owned_with_reader(
        &self,
        pinned: &Arc<PinnedObject>,
        reader: &OpenedReader,
        logical_offset: u64,
        len: u64,
        is_partial_range: bool,
    ) -> Result<Bytes, StorageError> {
        if logical_offset
            .checked_add(len)
            .is_none_or(|end| end > reader.length)
        {
            return Err(StorageError::CorruptedObject);
        }
        let physical_offset = reader
            .base_offset
            .checked_add(logical_offset)
            .ok_or(StorageError::CorruptedObject)?;
        if physical_offset.checked_add(len).is_none() {
            return Err(StorageError::CorruptedObject);
        }
        if len == 0 {
            return Ok(Bytes::new());
        }
        let alloc_len = usize::try_from(len).map_err(db_error)?;
        let is_packed = matches!(pinned.meta.location, ObjectLocation::Packed { .. });
        self.advise_read(reader, is_packed, is_partial_range, physical_offset, len);
        let batch = OwnedReadBatch {
            fd: OwnedReadFd::Cached {
                file_key: FileKey::from(&pinned.meta.location),
                fd: Arc::clone(&reader.cached_fd),
            },
            location_pin: Some(Arc::clone(pinned)),
            slices: vec![OwnedReadSlice {
                offset: physical_offset,
                buf: OwnedReadBuf::Vec(vec![0_u8; alloc_len]),
            }],
        };
        let mut bufs = self.read_backend.read_batch(batch)?;
        let Some(OwnedReadBuf::Vec(data)) = bufs.pop() else {
            return Err(StorageError::Metadata(
                "read backend returned unexpected buffer variant".into(),
            ));
        };
        Ok(Bytes::from(data))
    }

    /// Deadlock-free batched chunk read through `ReadBackend::read_batch` (1 blocking `BufferPool::acquire`
    /// + up to 3 non-blocking `BufferPool::try_acquire` leases, capped at `min(4, remaining_chunks)`).
    pub fn read_streaming_batch(
        &self,
        pinned: &Arc<PinnedObject>,
        reader: &OpenedReader,
        physical_start: u64,
        physical_end: u64,
    ) -> Result<Vec<Bytes>, StorageError> {
        let reader_end = reader
            .base_offset
            .checked_add(reader.length)
            .ok_or(StorageError::CorruptedObject)?;
        if physical_start < reader.base_offset
            || physical_end > reader_end
            || physical_start > physical_end
        {
            return Err(StorageError::CorruptedObject);
        }
        if physical_start == physical_end {
            return Ok(Vec::new());
        }

        let chunk_size = self.config.stream_chunk_size as u64;
        let mut slices = Vec::with_capacity(MAX_STREAMING_BATCH_CHUNKS);

        let first_len = (physical_end - physical_start).min(chunk_size);
        let first_len_usize = usize::try_from(first_len).map_err(db_error)?;
        let mut first_lease = self.buffer_pool.acquire()?;
        first_lease.resize(first_len_usize, 0);
        slices.push(OwnedReadSlice {
            offset: physical_start,
            buf: OwnedReadBuf::BufferLease(first_lease),
        });
        let mut cursor = physical_start + first_len;

        while cursor < physical_end && slices.len() < MAX_STREAMING_BATCH_CHUNKS {
            let Some(mut lease) = self.buffer_pool.try_acquire()? else {
                break;
            };
            let next_len = (physical_end - cursor).min(chunk_size);
            let next_len_usize = usize::try_from(next_len).map_err(db_error)?;
            lease.resize(next_len_usize, 0);
            slices.push(OwnedReadSlice {
                offset: cursor,
                buf: OwnedReadBuf::BufferLease(lease),
            });
            cursor += next_len;
        }

        let batch = OwnedReadBatch {
            fd: OwnedReadFd::Cached {
                file_key: FileKey::from(&pinned.meta.location),
                fd: Arc::clone(&reader.cached_fd),
            },
            location_pin: Some(Arc::clone(pinned)),
            slices,
        };
        let bufs = self.read_backend.read_batch(batch)?;
        let mut chunks = Vec::with_capacity(bufs.len());
        for buf in bufs {
            let OwnedReadBuf::BufferLease(lease) = buf else {
                return Err(StorageError::Metadata(
                    "read backend returned unexpected buffer variant".into(),
                ));
            };
            chunks.push(Bytes::from_owner(lease));
        }
        Ok(chunks)
    }
}
