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
        let mut live_segments = std::collections::HashSet::new();
        for row in objects.iter().map_err(db_error)? {
            let (_, value) = row.map_err(db_error)?;
            let object: meta::ObjectMeta = meta::decode(value.value())?;
            match object.location {
                ObjectLocation::Blob { blob_id } => {
                    live.insert(blob_id);
                }
                ObjectLocation::Packed { segment_id, .. } => {
                    live_segments.insert(segment_id);
                }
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
            let mut reclaimed = None;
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
                    self.fd_provider.invalidate(&key);
                    reclaimed = Some(key);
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
            if let Some(key) = reclaimed {
                self.leases.clear_reclaimed(key);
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
                self.fd_provider.invalidate(&key);
                match self
                    .io
                    .unlinkat_file(self.dirs.shards[usize::from(shard)].as_fd(), &name)
                {
                    Ok(()) => report.removed_files += 1,
                    Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                    Err(error) => return Err(error.into()),
                }
                self.leases.clear_reclaimed(key);
            }
        }
        let segments = read.open_table(meta::SEGMENTS).map_err(db_error)?;
        let state = self.active_segment.lock().map_err(db_error)?;
        let mut retired = Vec::new();
        for row in segments.iter().map_err(db_error)? {
            let (id, value) = row.map_err(db_error)?;
            let segment: meta::SegmentMeta = meta::decode(value.value())?;
            let id = id.value();
            if segment.state != meta::SegmentState::Retired
                || live_segments.contains(&id)
                || state.in_flight_compaction_segments.contains(&id)
            {
                continue;
            }
            let key = crate::lease::FileKey::Segment(id);
            self.leases.mark_pending(key);
            if !self.leases.can_reclaim(key) {
                continue;
            }
            self.fd_provider.invalidate(&key);
            match self.io.unlinkat_file(
                self.dirs.segments.as_fd(),
                &crate::packed::segment_file_name(id),
            ) {
                Ok(()) => report.removed_files += 1,
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                Err(error) => return Err(error.into()),
            }
            self.leases.clear_reclaimed(key);
            retired.push(id);
        }
        drop(state);
        drop(segments);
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
        {
            let mut segments = txn.open_table(meta::SEGMENTS).map_err(db_error)?;
            for id in retired {
                segments.remove(id).map_err(db_error)?;
            }
        }
        txn.commit().map_err(db_error)?;
        Ok(report)
    }
    pub fn verify_integrity(&self) -> Result<VerifyReport, StorageError> {
        let _guard = self.publication.lock().map_err(db_error)?;
        self.ensure_index_consistent()?;
        let read = self.db.begin_read().map_err(db_error)?;
        verify_snapshot(&read, &self.config.data_dir, self.io.as_ref())
    }
    pub fn verify_offline(data_dir: &std::path::Path) -> Result<VerifyReport, StorageError> {
        let db =
            redb::ReadOnlyDatabase::open(data_dir.join("metadata.db")).map_err(
                |error| match error {
                    redb::DatabaseError::DatabaseAlreadyOpen => StorageError::DatabaseLocked,
                    redb::DatabaseError::RepairAborted => {
                        StorageError::RepairRequired("metadata database requires repair".into())
                    }
                    other => db_error(other),
                },
            )?;
        let read = db.begin_read().map_err(db_error)?;
        verify_snapshot(&read, data_dir, &crate::platform::NativePlatformIo)
    }
}

fn verify_snapshot(
    read: &redb::ReadTransaction,
    data_dir: &std::path::Path,
    io: &dyn crate::platform::PlatformIo,
) -> Result<VerifyReport, StorageError> {
    let segments = read.open_table(meta::SEGMENTS).map_err(db_error)?;
    let objects = read.open_table(meta::OBJECTS).map_err(db_error)?;
    let mut report = VerifyReport::default();
    let segment_dir = std::fs::File::open(data_dir.join("segments"))?;
    let mut segment_rows = std::collections::HashMap::new();
    for row in segments.iter().map_err(db_error)? {
        let (id, value) = row.map_err(db_error)?;
        let segment: meta::SegmentMeta = meta::decode(value.value())?;
        if segment.state != meta::SegmentState::Retired {
            let name = crate::packed::segment_file_name(id.value());
            let fd = io
                .openat_read(segment_dir.as_fd(), &name)
                .map_err(|_| StorageError::CorruptedObject)?;
            let actual_len = std::fs::File::from(fd).metadata()?.len();
            if actual_len < segment.committed_len {
                return Err(StorageError::CorruptedObject);
            }
            if actual_len > segment.committed_len {
                return Err(StorageError::RepairRequired(format!(
                    "segment {name} has uncommitted tail: actual_len={actual_len} committed_len={}",
                    segment.committed_len
                )));
            }
            report.checked_segments += 1;
        }
        segment_rows.insert(id.value(), segment);
    }
    for row in objects.iter().map_err(db_error)? {
        let (key, value) = row.map_err(db_error)?;
        let (bucket, name) = key.value();
        let object: meta::ObjectMeta = meta::decode(value.value())?;
        match object.location {
            ObjectLocation::Blob { blob_id } => {
                let shard = std::fs::File::open(
                    data_dir.join("objects").join(format!("{:02x}", blob_id[0])),
                )?;
                let fd = io
                    .openat_read(shard.as_fd(), &hex::encode(blob_id))
                    .map_err(|_| StorageError::CorruptedObject)?;
                if std::fs::File::from(fd).metadata()?.len() != object.size {
                    return Err(StorageError::CorruptedObject);
                }
            }
            ObjectLocation::Packed { segment_id, .. } => {
                let segment = segment_rows
                    .get(&segment_id)
                    .filter(|row| row.state != meta::SegmentState::Retired)
                    .ok_or(StorageError::CorruptedObject)?;
                let fd = io
                    .openat_read(
                        segment_dir.as_fd(),
                        &crate::packed::segment_file_name(segment_id),
                    )
                    .map_err(|_| StorageError::CorruptedObject)?;
                crate::packed::verify_packed_record(
                    io,
                    fd.as_fd(),
                    segment.committed_len,
                    bucket,
                    name,
                    &object,
                )?;
                report.checked_packed_objects += 1;
            }
        }
        report.checked_objects += 1;
    }
    Ok(report)
}
