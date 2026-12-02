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
            for row in objects.iter().map_err(db_error)? {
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
        txn.commit().map_err(db_error)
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
            queue_location(&txn, &old.location)?;
        }
        if let Err(error) = txn.commit() {
            self.index_dirty
                .store(true, std::sync::atomic::Ordering::Release);
            let _ = self.ensure_index_consistent();
            return Err(db_error(error));
        }
        self.index.remove(&(bucket.to_owned(), key.to_owned()));
        self.leases.mark_pending((&old.location).into());
        Ok(true)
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
        use std::collections::BTreeMap;
        self.head_bucket(bucket)?;
        let txn = self.db.begin_read().map_err(db_error)?;
        let table = txn.open_table(meta::OBJECTS).map_err(db_error)?;
        let mut entries = BTreeMap::new();
        for row in table.iter().map_err(db_error)? {
            let (key, value) = row.map_err(db_error)?;
            let (entry_bucket, name) = key.value();
            if entry_bucket != bucket || !name.starts_with(&opts.prefix) {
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
            entries.insert(name.to_owned(), Some(meta::decode(value.value())?));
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
        use std::io::Write;
        let mut writer = self.begin_blob_write(Some(src.meta.size))?;
        let mut offset = 0;
        while offset < src.meta.size {
            let len = (src.meta.size - offset).min(65_536);
            let bytes = self.read_slice_single_block(src, offset, len)?;
            writer.write_all(&bytes)?;
            offset += len;
        }
        self.publish_blob(
            bucket,
            key,
            writer.finish()?,
            content_type,
            user_meta,
            precondition,
        )
    }
}
