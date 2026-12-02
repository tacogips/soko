use crate::{
    config::{GcReport, StorageError, VerifyReport},
    engine::{StorageEngine, db_error},
    meta::{self, GarbageEntry, ObjectLocation},
};
use redb::{ReadableDatabase, ReadableTable};
use std::os::fd::AsFd;

impl StorageEngine {
    pub fn run_gc(&self) -> Result<GcReport, StorageError> {
        let _guard = self.publication.lock().map_err(db_error)?;
        self.ensure_index_consistent()?;
        let read = self.db.begin_read().map_err(db_error)?;
        let objects = read.open_table(meta::OBJECTS).map_err(db_error)?;
        let mut live = std::collections::HashSet::new();
        for row in objects.iter().map_err(db_error)? {
            let (_, value) = row.map_err(db_error)?;
            let object: meta::ObjectMeta = meta::decode(value.value())?;
            if let ObjectLocation::Blob { blob_id } = object.location {
                live.insert(blob_id);
            }
        }
        drop(objects);
        let staged = self.staging.lock().map_err(db_error)?;
        let queue = read.open_table(meta::GC_QUEUE).map_err(db_error)?;
        let mut ready = Vec::new();
        let mut report = GcReport::default();
        for row in queue.iter().map_err(db_error)? {
            let (key, value) = row.map_err(db_error)?;
            let entry: GarbageEntry = meta::decode(value.value())?;
            let deletion = match entry {
                GarbageEntry::Temporary(name) => {
                    self.io.unlinkat_file(self.dirs.tmp.as_fd(), &name)
                }
                GarbageEntry::Location(ObjectLocation::Blob { blob_id }) => {
                    let location = ObjectLocation::Blob { blob_id };
                    if live.contains(&blob_id) || staged.contains(&blob_id) {
                        continue;
                    }
                    let key = (&location).into();
                    self.leases.mark_pending(key);
                    if !self.leases.can_reclaim(key) {
                        continue;
                    }
                    self.io.unlinkat_file(
                        self.dirs.shards[usize::from(blob_id[0])].as_fd(),
                        &hex::encode(blob_id),
                    )
                }
                GarbageEntry::Location(ObjectLocation::Packed { .. }) => continue,
            };
            match deletion {
                Ok(()) => report.removed_files += 1,
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                Err(error) => return Err(error.into()),
            }
            ready.push(key.value());
        }
        for shard in 0..=255_u8 {
            for entry in std::fs::read_dir(
                self.config
                    .data_dir
                    .join("objects")
                    .join(format!("{shard:02x}")),
            )? {
                let entry = entry?;
                if !entry.file_type()?.is_file() {
                    continue;
                }
                let name = entry.file_name().to_string_lossy().into_owned();
                let Ok(bytes) = hex::decode(&name) else {
                    continue;
                };
                let Ok(blob_id) = <[u8; 16]>::try_from(bytes.as_slice()) else {
                    continue;
                };
                if blob_id[0] != shard || live.contains(&blob_id) || staged.contains(&blob_id) {
                    continue;
                }
                let key = crate::lease::FileKey::Blob(blob_id);
                self.leases.mark_pending(key);
                if !self.leases.can_reclaim(key) {
                    continue;
                }
                match self
                    .io
                    .unlinkat_file(self.dirs.shards[usize::from(shard)].as_fd(), &name)
                {
                    Ok(()) => report.removed_files += 1,
                    Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                    Err(error) => return Err(error.into()),
                }
            }
        }
        drop(staged);
        drop(queue);
        drop(read);
        let txn = self.db.begin_write().map_err(db_error)?;
        {
            let mut queue = txn.open_table(meta::GC_QUEUE).map_err(db_error)?;
            for key in ready {
                queue.remove(key).map_err(db_error)?;
            }
        }
        txn.commit().map_err(db_error)?;
        Ok(report)
    }
    pub fn verify_integrity(&self) -> Result<VerifyReport, StorageError> {
        let _guard = self.publication.lock().map_err(db_error)?;
        self.ensure_index_consistent()?;
        let mut report = VerifyReport::default();
        for value in &self.index {
            let ObjectLocation::Blob { blob_id } = value.value().location else {
                return Err(StorageError::UnsupportedPhase1("packed verification"));
            };
            let fd = self
                .io
                .openat_read(
                    self.dirs.shards[usize::from(blob_id[0])].as_fd(),
                    &hex::encode(blob_id),
                )
                .map_err(|_| StorageError::CorruptedObject)?;
            let file = std::fs::File::from(fd);
            if file.metadata()?.len() != value.value().size {
                return Err(StorageError::CorruptedObject);
            }
            report.checked_objects += 1;
        }
        Ok(report)
    }
}
