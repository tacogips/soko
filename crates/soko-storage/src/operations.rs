use crate::{
    config::StorageError,
    engine::{StorageEngine, db_error},
    meta::{self, MultipartState, ObjectMeta},
};
use redb::{ReadableDatabase, ReadableTable};
use std::sync::Arc;

impl StorageEngine {
    pub fn delete_bucket(&self, bucket: &str) -> Result<(), StorageError> {
        let _guard = self.publication.lock().map_err(db_error)?;
        let txn = self.db.begin_write().map_err(db_error)?;
        {
            let mut buckets = txn.open_table(meta::BUCKETS).map_err(db_error)?;
            if buckets.get(bucket).map_err(db_error)?.is_none() {
                return Err(StorageError::NoSuchBucket);
            }
            let objects = txn.open_table(meta::OBJECTS).map_err(db_error)?;
            if let Some(row) = objects.range((bucket, "")..).map_err(db_error)?.next() {
                let (key, _) = row.map_err(db_error)?;
                if key.value().0 == bucket {
                    return Err(StorageError::BucketNotEmpty);
                }
            }
            let uploads = txn.open_table(meta::MULTIPART).map_err(db_error)?;
            for row in uploads.iter().map_err(db_error)? {
                let (_, value) = row.map_err(db_error)?;
                let upload: meta::MultipartMeta = meta::decode(value.value())?;
                if upload.bucket == bucket
                    && matches!(
                        upload.state,
                        MultipartState::Active | MultipartState::Completing
                    )
                {
                    return Err(StorageError::BucketNotEmpty);
                }
            }
            buckets.remove(bucket).map_err(db_error)?;
        }
        txn.commit().map_err(db_error)?;
        self.buckets.remove(bucket);
        Ok(())
    }
    pub fn delete_object<F>(
        &self,
        bucket: &str,
        key: &str,
        precondition: F,
    ) -> Result<bool, StorageError>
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
        let Some(old) = previous else {
            return Ok(false);
        };
        let txn = self.db.begin_write().map_err(db_error)?;
        {
            let mut objects = txn.open_table(meta::OBJECTS).map_err(db_error)?;
            objects.remove((bucket, key)).map_err(db_error)?;
            dereference_location_in_txn(&txn, &old.location)?;
        }
        if let Err(error) = txn.commit() {
            self.index_dirty
                .store(true, std::sync::atomic::Ordering::Release);
            let _ = self.ensure_index_consistent();
            return Err(db_error(error));
        }
        self.index.remove(&(bucket.to_owned(), key.to_owned()));
        if matches!(old.location, meta::ObjectLocation::Blob { .. }) {
            self.leases.mark_pending((&old.location).into());
        }
        Ok(true)
    }
}
pub(crate) fn dereference_location_in_txn(
    txn: &redb::WriteTransaction,
    location: &meta::ObjectLocation,
) -> Result<(), StorageError> {
    match location {
        meta::ObjectLocation::Blob { .. } => queue_location(txn, location),
        meta::ObjectLocation::Packed {
            segment_id, length, ..
        } => {
            let mut segments = txn.open_table(meta::SEGMENTS).map_err(db_error)?;
            let mut segment: meta::SegmentMeta = {
                let value = segments
                    .get(*segment_id)
                    .map_err(db_error)?
                    .ok_or(StorageError::CorruptedObject)?;
                meta::decode(value.value())?
            };
            segment.live_bytes = segment
                .live_bytes
                .checked_sub(crate::packed::record_footprint(*length)?)
                .ok_or(StorageError::CorruptedObject)?;
            segments
                .insert(*segment_id, meta::encode(&segment)?.as_slice())
                .map_err(db_error)?;
            Ok(())
        }
    }
}
pub(crate) fn queue_location(
    txn: &redb::WriteTransaction,
    location: &meta::ObjectLocation,
) -> Result<(), StorageError> {
    let mut seq = txn.open_table(meta::META_SEQ).map_err(db_error)?;
    let next = seq
        .get("gc")
        .map_err(db_error)?
        .map_or(0, |v| v.value())
        .checked_add(1)
        .ok_or_else(|| StorageError::Metadata("gc sequence overflow".into()))?;
    seq.insert("gc", next).map_err(db_error)?;
    let mut queue = txn.open_table(meta::GC_QUEUE).map_err(db_error)?;
    queue
        .insert(
            next,
            meta::encode(&meta::GarbageEntry::Location(location.clone()))?.as_slice(),
        )
        .map_err(db_error)?;
    Ok(())
}

impl StorageEngine {
    pub fn list_objects_v2(
        &self,
        bucket: &str,
        opts: &crate::config::ListObjectsOptions,
    ) -> Result<crate::config::ListObjectsPage, StorageError> {
        self.list_objects_v2_filtered(bucket, opts, |_, _| Ok(true))
    }
    pub fn list_objects_v2_filtered<F>(
        &self,
        bucket: &str,
        opts: &crate::config::ListObjectsOptions,
        mut is_visible: F,
    ) -> Result<crate::config::ListObjectsPage, StorageError>
    where
        F: FnMut(
            &ObjectMeta,
            &dyn Fn(&str) -> Result<Option<meta::BucketMeta>, StorageError>,
        ) -> Result<bool, StorageError>,
    {
        use std::collections::BTreeMap;
        let txn = self.db.begin_read().map_err(db_error)?;
        let buckets = txn.open_table(meta::BUCKETS).map_err(db_error)?;
        let lookup = |name: &str| -> Result<Option<meta::BucketMeta>, StorageError> {
            buckets
                .get(name)
                .map_err(db_error)?
                .map(|value| meta::decode(value.value()))
                .transpose()
        };
        if lookup(bucket)?.is_none() {
            return Err(StorageError::NoSuchBucket);
        }
        let table = txn.open_table(meta::OBJECTS).map_err(db_error)?;
        let mut entries = BTreeMap::new();
        for row in table
            .range((bucket, opts.prefix.as_str())..)
            .map_err(db_error)?
        {
            let (key, value) = row.map_err(db_error)?;
            let (entry_bucket, name) = key.value();
            if entry_bucket != bucket || !name.starts_with(&opts.prefix) {
                break;
            }
            let object: ObjectMeta = meta::decode(value.value())?;
            if !is_visible(&object, &lookup)? {
                continue;
            }
            if let Some(delimiter) = opts.delimiter.as_deref().filter(|v| !v.is_empty()) {
                let rest = &name[opts.prefix.len()..];
                if let Some(pos) = rest.find(delimiter) {
                    let prefix = format!("{}{}{}", opts.prefix, &rest[..pos], delimiter);
                    entries.entry(prefix).or_insert(None);
                    continue;
                }
            }
            entries.insert(name.to_owned(), Some(object));
        }
        let after = opts
            .continuation_token
            .as_ref()
            .or(opts.start_after.as_ref());
        let limit = opts.max_keys.unwrap_or(1000).min(1000);
        let mut page = crate::config::ListObjectsPage::default();
        let mut count = 0;
        let mut last = None;
        for (name, value) in entries {
            if after.is_some_and(|marker| name <= *marker) {
                continue;
            }
            if count == limit {
                page.next_continuation_token = last;
                break;
            }
            last = Some(name.clone());
            count += 1;
            if let Some(value) = value {
                page.objects.push((name, value));
            } else {
                page.common_prefixes.push(name);
            }
        }
        Ok(page)
    }
    pub fn copy_object<F>(
        &self,
        src: &crate::lease::PinnedObject,
        bucket: &str,
        key: &str,
        content_type: String,
        user_meta: std::collections::BTreeMap<String, String>,
        precondition: F,
    ) -> Result<ObjectMeta, StorageError>
    where
        F: FnOnce(Option<&ObjectMeta>) -> Result<(), StorageError>,
    {
        self.copy_object_with_permit(
            src,
            bucket,
            key,
            content_type,
            user_meta,
            precondition,
            None,
        )
    }
    #[allow(clippy::too_many_arguments)]
    pub fn copy_object_with_permit<F>(
        &self,
        src: &crate::lease::PinnedObject,
        bucket: &str,
        key: &str,
        content_type: String,
        user_meta: std::collections::BTreeMap<String, String>,
        precondition: F,
        _permit: Option<crate::WriteMaintenancePermit>,
    ) -> Result<ObjectMeta, StorageError>
    where
        F: FnOnce(Option<&ObjectMeta>) -> Result<(), StorageError>,
    {
        use std::{io::Write, os::fd::AsFd};
        if let meta::ObjectLocation::Blob { blob_id } = src.meta.location
            && !crate::packed::use_packed_storage(self.config.packed_threshold_bytes, src.meta.size)
        {
            let etag = src.meta.etag.trim_matches('"');
            if etag.len() == 32
                && let Ok(raw) = hex::decode(etag)
                && let Ok(raw_md5) = <[u8; 16]>::try_from(raw.as_slice())
            {
                let mut new_id = [0; 16];
                getrandom::fill(&mut new_id).map_err(db_error)?;
                let tmp_name = format!("{}.part", hex::encode(new_id));
                self.staging.lock().map_err(db_error)?.insert(new_id);
                let cloned = self.io.clone_file_into_tmp(
                    self.dirs.shards[usize::from(blob_id[0])].as_fd(),
                    &hex::encode(blob_id),
                    self.dirs.tmp.as_fd(),
                    &tmp_name,
                );
                match cloned {
                    Ok(true) => {
                        let result = (|| -> Result<crate::io_ops::StagedBlob, StorageError> {
                            let fd = self.io.openat_read(self.dirs.tmp.as_fd(), &tmp_name)?;
                            self.io.sync_file(fd.as_fd(), self.config.sync_mode)?;
                            drop(fd);
                            let shard = self.dirs.shards[usize::from(new_id[0])].as_fd();
                            self.io.renameat_into_shard(
                                self.dirs.tmp.as_fd(),
                                &tmp_name,
                                shard,
                                &hex::encode(new_id),
                            )?;
                            if let Err(error) = self.io.sync_dir(shard, self.config.sync_mode) {
                                let _ = self.io.unlinkat_file(shard, &hex::encode(new_id));
                                return Err(error.into());
                            }
                            Ok(crate::io_ops::StagedBlob::from_clone(
                                new_id,
                                src.meta.size,
                                src.meta.etag.clone(),
                                raw_md5,
                                Arc::clone(&self.staging),
                            ))
                        })();
                        match result {
                            Ok(staged) => {
                                return self.publish_blob(
                                    bucket,
                                    key,
                                    staged,
                                    content_type,
                                    user_meta,
                                    precondition,
                                );
                            }
                            Err(error) => {
                                let _ = self.io.unlinkat_file(self.dirs.tmp.as_fd(), &tmp_name);
                                self.staging.lock().map_err(db_error)?.remove(&new_id);
                                return Err(error);
                            }
                        }
                    }
                    Ok(false) => {
                        self.staging.lock().map_err(db_error)?.remove(&new_id);
                    }
                    Err(error) => {
                        self.staging.lock().map_err(db_error)?.remove(&new_id);
                        return Err(if error.kind() == std::io::ErrorKind::NotFound {
                            StorageError::CorruptedObject
                        } else {
                            error.into()
                        });
                    }
                }
            }
        }
        let (dir, name, base) = match src.meta.location {
            meta::ObjectLocation::Blob { blob_id } => (
                self.dirs.shards[usize::from(blob_id[0])].as_fd(),
                hex::encode(blob_id),
                0,
            ),
            meta::ObjectLocation::Packed {
                segment_id,
                offset,
                length,
            } if length == src.meta.size => (
                self.dirs.segments.as_fd(),
                crate::packed::segment_file_name(segment_id),
                offset,
            ),
            _ => return Err(StorageError::CorruptedObject),
        };
        let source = self.io.openat_read(dir, &name).map_err(|error| {
            if error.kind() == std::io::ErrorKind::NotFound {
                StorageError::CorruptedObject
            } else {
                error.into()
            }
        })?;
        let packed =
            crate::packed::use_packed_storage(self.config.packed_threshold_bytes, src.meta.size);
        let mut writer = if packed {
            None
        } else {
            Some(self.begin_blob_write(Some(src.meta.size))?)
        };
        let mut payload = Vec::new();
        let mut buffer = [0_u8; 65536];
        let mut offset = 0;
        while offset < src.meta.size {
            let len = (src.meta.size - offset).min(buffer.len() as u64) as usize;
            crate::packed::pread_exact(
                self.io.as_ref(),
                source.as_fd(),
                &mut buffer[..len],
                base.checked_add(offset)
                    .ok_or(StorageError::CorruptedObject)?,
            )?;
            if let Some(writer) = writer.as_mut() {
                writer.write_all(&buffer[..len])?;
            } else {
                payload.extend_from_slice(&buffer[..len]);
            }
            offset += len as u64;
        }
        drop(source);
        if packed {
            return self.put_packed(
                bucket,
                key,
                &payload,
                content_type,
                user_meta,
                None,
                precondition,
            );
        }
        self.publish_blob(
            bucket,
            key,
            writer.ok_or(StorageError::CorruptedObject)?.finish()?,
            content_type,
            user_meta,
            precondition,
        )
    }
}
