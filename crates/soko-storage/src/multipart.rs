use crate::{
    config::StorageError,
    engine::{StorageEngine, db_error},
    meta::{self, MultipartMeta, MultipartState, PartMeta},
};
use md5::{Digest, Md5};
use redb::{ReadableDatabase, ReadableTable};
use std::{
    collections::BTreeMap,
    io::{Read, Write},
    os::fd::AsFd,
    sync::{Arc, Mutex},
};

impl StorageEngine {
    fn upload_lock(&self, id: &str) -> Arc<Mutex<()>> {
        Arc::clone(
            self.upload_locks
                .entry(id.to_owned())
                .or_insert_with(|| Arc::new(Mutex::new(())))
                .value(),
        )
    }
    fn load_upload(
        &self,
        bucket: &str,
        key: &str,
        id: &str,
    ) -> Result<MultipartMeta, StorageError> {
        let txn = self.db.begin_read().map_err(db_error)?;
        let table = txn.open_table(meta::MULTIPART).map_err(db_error)?;
        let record = table
            .get(id)
            .map_err(db_error)?
            .ok_or(StorageError::NoSuchUpload)?;
        let upload: MultipartMeta = meta::decode(record.value())?;
        if upload.bucket != bucket || upload.key != key {
            return Err(StorageError::NoSuchUpload);
        }
        Ok(upload)
    }
    pub fn create_multipart_upload(
        &self,
        bucket: &str,
        key: &str,
        content_type: String,
        user_meta: BTreeMap<String, String>,
    ) -> Result<String, StorageError> {
        let _guard = self.publication.lock().map_err(db_error)?;
        self.head_bucket(bucket)?;
        let mut random = [0_u8; 16];
        getrandom::fill(&mut random).map_err(db_error)?;
        let id = hex::encode(random);
        let upload = MultipartMeta {
            bucket: bucket.to_owned(),
            key: key.to_owned(),
            state: MultipartState::Active,
            content_type,
            user_meta,
            parts: BTreeMap::new(),
            completed_object: None,
        };
        let txn = self.db.begin_write().map_err(db_error)?;
        {
            let mut table = txn.open_table(meta::MULTIPART).map_err(db_error)?;
            table
                .insert(id.as_str(), meta::encode(&upload)?.as_slice())
                .map_err(db_error)?;
        }
        txn.commit().map_err(db_error)?;
        Ok(id)
    }
    pub fn upload_part(
        &self,
        bucket: &str,
        key: &str,
        id: &str,
        part_number: u16,
        data: &[u8],
    ) -> Result<PartMeta, StorageError> {
        self.upload_part_reader(bucket, key, id, part_number, &mut &*data)
    }
    pub fn upload_part_reader<R: Read>(
        &self,
        bucket: &str,
        key: &str,
        id: &str,
        part_number: u16,
        reader: &mut R,
    ) -> Result<PartMeta, StorageError> {
        let lock = self.upload_lock(id);
        let _guard = lock.lock().map_err(db_error)?;
        let mut upload = self.load_upload(bucket, key, id)?;
        if !matches!(upload.state, MultipartState::Active) {
            return Err(StorageError::NoSuchUpload);
        }
        if !(1..=10_000).contains(&part_number) {
            return Err(StorageError::InvalidPart);
        }
        let mut random = [0_u8; 16];
        getrandom::fill(&mut random).map_err(db_error)?;
        let name = format!("mp-{}-{}-{}.part", id, part_number, hex::encode(random));
        let fd = self
            .io
            .openat_create_tmp(self.dirs.tmp.as_fd(), &name, false)?;
        let mut file = std::fs::File::from(fd);
        let result = (|| -> Result<PartMeta, StorageError> {
            let mut digest = Md5::new();
            let mut size = 0_u64;
            let mut buf = [0_u8; 65_536];
            loop {
                let n = reader.read(&mut buf)?;
                if n == 0 {
                    break;
                }
                file.write_all(&buf[..n])?;
                digest.update(&buf[..n]);
                size = size
                    .checked_add(n as u64)
                    .ok_or_else(|| StorageError::Metadata("part too large".into()))?;
            }
            file.flush()?;
            self.io.sync_file(file.as_fd(), self.config.sync_mode)?;
            self.io
                .sync_dir(self.dirs.tmp.as_fd(), self.config.sync_mode)?;
            let raw_md5: [u8; 16] = digest.finalize().into();
            Ok(PartMeta {
                part_number,
                etag: format!("\"{}\"", hex::encode(raw_md5)),
                size,
                tmp_name: name.clone(),
                raw_md5,
            })
        })();
        let part = match result {
            Ok(part) => part,
            Err(error) => {
                let _ = self.io.unlinkat_file(self.dirs.tmp.as_fd(), &name);
                return Err(error);
            }
        };
        let previous = upload.parts.insert(part_number, part.clone());
        let txn = self.db.begin_write().map_err(db_error)?;
        {
            let mut table = txn.open_table(meta::MULTIPART).map_err(db_error)?;
            table
                .insert(id, meta::encode(&upload)?.as_slice())
                .map_err(db_error)?;
            if let Some(old) = previous {
                queue_temporary(&txn, &old.tmp_name)?;
            }
        }
        txn.commit().map_err(db_error)?;
        Ok(part)
    }
    pub fn abort_multipart_upload(
        &self,
        bucket: &str,
        key: &str,
        id: &str,
    ) -> Result<(), StorageError> {
        let lock = self.upload_lock(id);
        let _guard = lock.lock().map_err(db_error)?;
        let mut upload = self.load_upload(bucket, key, id)?;
        if !matches!(
            upload.state,
            MultipartState::Active | MultipartState::Completing
        ) {
            return Err(StorageError::NoSuchUpload);
        }
        upload.state = MultipartState::Aborted;
        let txn = self.db.begin_write().map_err(db_error)?;
        {
            let mut table = txn.open_table(meta::MULTIPART).map_err(db_error)?;
            table
                .insert(id, meta::encode(&upload)?.as_slice())
                .map_err(db_error)?;
            for part in upload.parts.values() {
                queue_temporary(&txn, &part.tmp_name)?;
            }
        }
        txn.commit().map_err(db_error)
    }
}

fn queue_temporary(txn: &redb::WriteTransaction, name: &str) -> Result<(), StorageError> {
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
            meta::encode(&meta::GarbageEntry::Temporary(name.to_owned()))?.as_slice(),
        )
        .map_err(db_error)?;
    Ok(())
}

impl StorageEngine {
    pub fn complete_multipart_upload(
        &self,
        bucket: &str,
        key: &str,
        id: &str,
        parts: &[crate::config::MultipartPartInput],
    ) -> Result<meta::ObjectMeta, StorageError> {
        let lock = self.upload_lock(id);
        let _guard = lock.lock().map_err(db_error)?;
        let mut upload = self.load_upload(bucket, key, id)?;
        if matches!(upload.state, MultipartState::Completed { .. }) {
            let completed = upload
                .completed_object
                .ok_or(StorageError::CorruptedObject)?;
            let _publication = self.publication.lock().map_err(db_error)?;
            self.ensure_index_consistent()?;
            let txn = self.db.begin_read().map_err(db_error)?;
            let objects = txn.open_table(meta::OBJECTS).map_err(db_error)?;
            if let Some(value) = objects.get((bucket, key)).map_err(db_error)? {
                let current: meta::ObjectMeta = meta::decode(value.value())?;
                if current.generation == completed.generation {
                    let old = self
                        .index
                        .insert((bucket.to_owned(), key.to_owned()), Arc::new(current));
                    if let Some(old) = old
                        && old.generation != completed.generation
                    {
                        self.leases.mark_pending((&old.location).into());
                    }
                }
            }
            return Ok(completed);
        }
        if matches!(upload.state, MultipartState::Completing) {
            upload.state = MultipartState::Active;
            self.save_upload(id, &upload)?;
        }
        if !matches!(upload.state, MultipartState::Active) {
            return Err(StorageError::NoSuchUpload);
        }
        if parts.is_empty() {
            return Err(StorageError::InvalidPart);
        }
        let mut previous = 0;
        let mut md5 = Md5::new();
        for (index, input) in parts.iter().enumerate() {
            if input.part_number <= previous || input.part_number > 10_000 {
                return Err(StorageError::InvalidPartOrder);
            }
            let part = upload
                .parts
                .get(&input.part_number)
                .ok_or(StorageError::InvalidPart)?;
            if part.etag != input.etag {
                return Err(StorageError::InvalidPart);
            }
            if index + 1 < parts.len() && part.size < 5_242_880 {
                return Err(StorageError::EntityTooSmall);
            }
            md5.update(part.raw_md5);
            previous = input.part_number;
        }
        let etag = format!("\"{}-{}\"", hex::encode(md5.finalize()), parts.len());
        upload.state = MultipartState::Completing;
        self.save_upload(id, &upload)?;
        let mut assembled_id = None;
        let mut commit_attempted = false;
        let attempt = (|| -> Result<meta::ObjectMeta, StorageError> {
            let mut writer = self.begin_blob_write(None)?;
            for input in parts {
                let part = upload
                    .parts
                    .get(&input.part_number)
                    .ok_or(StorageError::InvalidPart)?;
                let fd = self.io.openat_read(self.dirs.tmp.as_fd(), &part.tmp_name)?;
                let mut file = std::fs::File::from(fd);
                let copied = std::io::copy(&mut file, &mut writer)?;
                if copied != part.size {
                    return Err(StorageError::CorruptedObject);
                }
            }
            let staged = writer.finish()?;
            assembled_id = Some(staged.blob_id);
            self.hook.before_final_commit(id)?;
            let _publication = self.publication.lock().map_err(db_error)?;
            self.ensure_index_consistent()?;
            let old = self
                .index
                .get(&(bucket.to_owned(), key.to_owned()))
                .map(|v| Arc::clone(v.value()));
            let txn = self.db.begin_write().map_err(db_error)?;
            let object;
            {
                let mut seq = txn.open_table(meta::META_SEQ).map_err(db_error)?;
                let generation = seq
                    .get("generation")
                    .map_err(db_error)?
                    .map_or(0, |v| v.value())
                    .checked_add(1)
                    .ok_or_else(|| StorageError::Metadata("generation overflow".into()))?;
                seq.insert("generation", generation).map_err(db_error)?;
                drop(seq);
                object = meta::ObjectMeta {
                    generation,
                    location: meta::ObjectLocation::Blob {
                        blob_id: staged.blob_id,
                    },
                    size: staged.size,
                    etag: etag.clone(),
                    last_modified: crate::engine::now(),
                    content_type: upload.content_type.clone(),
                    user_meta: upload.user_meta.clone(),
                };
                let mut objects = txn.open_table(meta::OBJECTS).map_err(db_error)?;
                objects
                    .insert((bucket, key), meta::encode(&object)?.as_slice())
                    .map_err(db_error)?;
                let mut completed_upload = upload.clone();
                completed_upload.state = MultipartState::Completed { etag: etag.clone() };
                completed_upload.completed_object = Some(object.clone());
                let mut table = txn.open_table(meta::MULTIPART).map_err(db_error)?;
                table
                    .insert(id, meta::encode(&completed_upload)?.as_slice())
                    .map_err(db_error)?;
                for part in upload.parts.values() {
                    queue_temporary(&txn, &part.tmp_name)?;
                }
                if let Some(previous) = &old {
                    queue_location(&txn, &previous.location)?;
                }
            }
            // A commit failure has an uncertain outcome; reconciliation decides whether unlink is safe.
            commit_attempted = true;
            let commit_result = txn.commit().map_err(db_error);
            if let Err(error) = commit_result {
                self.index_dirty
                    .store(true, std::sync::atomic::Ordering::Release);
                return self.reconcile_completion(bucket, key, id, assembled_id, error);
            }
            if let Err(error) = self.hook.after_final_commit_uncertain(id) {
                self.index_dirty
                    .store(true, std::sync::atomic::Ordering::Release);
                return self.reconcile_completion(bucket, key, id, assembled_id, error);
            }
            self.index.insert(
                (bucket.to_owned(), key.to_owned()),
                Arc::new(object.clone()),
            );
            if let Some(old) = old {
                self.leases.mark_pending((&old.location).into());
            }
            assembled_id = None;
            Ok(object)
        })();
        match attempt {
            Ok(value) => Ok(value),
            Err(error) => {
                // A failed reconciliation must leave the assembled blob untouched.
                if commit_attempted {
                    return Err(error);
                }
                if let Some(blob) = assembled_id {
                    let _ = self.io.unlinkat_file(
                        self.dirs.shards[usize::from(blob[0])].as_fd(),
                        &hex::encode(blob),
                    );
                }
                self.hook.on_rollback_write(id)?;
                upload.state = MultipartState::Active;
                self.save_upload(id, &upload)?;
                Err(error)
            }
        }
    }
    fn save_upload(&self, id: &str, upload: &MultipartMeta) -> Result<(), StorageError> {
        let txn = self.db.begin_write().map_err(db_error)?;
        {
            let mut table = txn.open_table(meta::MULTIPART).map_err(db_error)?;
            table
                .insert(id, meta::encode(upload)?.as_slice())
                .map_err(db_error)?;
        }
        txn.commit().map_err(db_error)
    }
    fn reconcile_completion(
        &self,
        bucket: &str,
        key: &str,
        id: &str,
        blob: Option<[u8; 16]>,
        original: StorageError,
    ) -> Result<meta::ObjectMeta, StorageError> {
        self.hook.on_reconcile_read(id)?;
        let mut persisted = self.load_upload(bucket, key, id)?;
        if matches!(persisted.state, MultipartState::Completed { .. }) {
            let object = persisted
                .completed_object
                .ok_or(StorageError::CorruptedObject)?;
            if let Some(old) = self.index.insert(
                (bucket.to_owned(), key.to_owned()),
                Arc::new(object.clone()),
            ) && old.generation != object.generation
            {
                self.leases.mark_pending((&old.location).into());
            }
            self.index_dirty
                .store(false, std::sync::atomic::Ordering::Release);
            return Ok(object);
        }
        if matches!(persisted.state, MultipartState::Completing) {
            self.index_dirty
                .store(false, std::sync::atomic::Ordering::Release);
            self.hook.on_rollback_write(id)?;
            persisted.state = MultipartState::Active;
            self.save_upload(id, &persisted)?;
            if let Some(blob) = blob {
                let _ = self.io.unlinkat_file(
                    self.dirs.shards[usize::from(blob[0])].as_fd(),
                    &hex::encode(blob),
                );
            }
        }
        Err(original)
    }
}
fn queue_location(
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
