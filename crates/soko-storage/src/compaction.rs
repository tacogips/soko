//! Selection and bounded record copying for segment compaction.
use crate::{
    CompactOptions, ObjectMeta, PlatformIo, SegmentState, StorageError,
    meta::SegmentMeta,
    packed::{self, PACKED_HEADER_LEN},
};
use std::os::fd::BorrowedFd;

#[derive(Debug, Clone)]
pub struct CandidateEntry {
    pub bucket: String,
    pub key: String,
    pub meta: ObjectMeta,
}
#[derive(Debug, Clone)]
pub struct CopiedEntry {
    pub bucket: String,
    pub key: String,
    pub old_meta: ObjectMeta,
    pub new_offset: u64,
}
pub fn dead_bytes(seg: &SegmentMeta) -> u64 {
    seg.committed_len.saturating_sub(seg.live_bytes)
}
pub fn is_segment_eligible(seg: &SegmentMeta, opts: &CompactOptions) -> Result<bool, StorageError> {
    if !(opts.min_dead_ratio > 0.0 && opts.min_dead_ratio <= 1.0) {
        return Err(StorageError::InvalidArgument(
            "min_dead_ratio must be in (0, 1]".into(),
        ));
    }
    let dead = dead_bytes(seg);
    if seg.state == SegmentState::Retired
        || seg.committed_len == 0
        || dead == 0
        || (seg.state == SegmentState::Active && !(opts.seal_active || opts.force))
    {
        return Ok(false);
    }
    Ok(opts.force || (dead as f64) / (seg.committed_len as f64) >= opts.min_dead_ratio)
}
fn pwrite_retry(
    io: &dyn PlatformIo,
    fd: BorrowedFd<'_>,
    data: &[u8],
    offset: u64,
) -> std::io::Result<()> {
    loop {
        match io.pwrite_all(fd, data, offset) {
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
            result => return result,
        }
    }
}
#[allow(clippy::too_many_arguments)]
pub fn stream_copy_packed_record(
    io: &dyn PlatformIo,
    src: BorrowedFd<'_>,
    committed: u64,
    dst: BorrowedFd<'_>,
    cursor: u64,
    bucket: &str,
    key: &str,
    meta: &ObjectMeta,
) -> Result<u64, StorageError> {
    let (header, offset) = packed::read_checked_header(io, src, committed, bucket, key, meta)?;
    let new_offset = cursor
        .checked_add(PACKED_HEADER_LEN)
        .ok_or(StorageError::CorruptedObject)?;
    new_offset
        .checked_add(header.length)
        .ok_or(StorageError::CorruptedObject)?;
    let bytes = packed::encode_record_header_with_crc(
        header.generation,
        header.key_hash,
        header.length,
        header.payload_crc32c,
    );
    pwrite_retry(io, dst, &bytes, cursor)?;
    let mut buf = [0; 65536];
    let mut done = 0;
    let mut crc = 0;
    while done < header.length {
        let n = (header.length - done).min(buf.len() as u64) as usize;
        packed::pread_exact(
            io,
            src,
            &mut buf[..n],
            offset
                .checked_add(done)
                .ok_or(StorageError::CorruptedObject)?,
        )?;
        crc = crc32c::crc32c_append(crc, &buf[..n]);
        pwrite_retry(
            io,
            dst,
            &buf[..n],
            new_offset
                .checked_add(done)
                .ok_or(StorageError::CorruptedObject)?,
        )?;
        done += n as u64;
    }
    if crc != header.payload_crc32c {
        return Err(StorageError::CorruptedObject);
    }
    Ok(new_offset)
}

impl crate::engine::StorageEngine {
    pub fn run_compaction(
        &self,
        opts: &CompactOptions,
        _permit: Option<crate::WriteMaintenancePermit>,
    ) -> Result<crate::CompactReport, StorageError> {
        use redb::{ReadableDatabase, ReadableTable};
        if !opts.min_dead_ratio.is_finite()
            || !(0.0 < opts.min_dead_ratio && opts.min_dead_ratio <= 1.0)
        {
            return Err(StorageError::InvalidArgument(
                "min_dead_ratio must be in (0, 1]".into(),
            ));
        }
        let read = self.db.begin_read().map_err(crate::engine::db_error)?;
        let segments = read
            .open_table(crate::meta::SEGMENTS)
            .map_err(crate::engine::db_error)?;
        let mut candidates = Vec::new();
        for row in segments.iter().map_err(crate::engine::db_error)? {
            let (id, value) = row.map_err(crate::engine::db_error)?;
            if is_segment_eligible(&crate::meta::decode(value.value())?, opts)? {
                candidates.push(id.value());
            }
        }
        drop(segments);
        drop(read);
        let mut total = crate::CompactReport::default();
        for id in candidates {
            let report = self.run_compaction_one(opts, id)?;
            total.segments_compacted += report.segments_compacted;
            total.objects_relocated += report.objects_relocated;
            total.bytes_reclaimed += report.bytes_reclaimed;
            total.segments_retired += report.segments_retired;
        }
        Ok(total)
    }
    fn run_compaction_one(
        &self,
        opts: &CompactOptions,
        candidate_id: u32,
    ) -> Result<crate::CompactReport, StorageError> {
        use crate::{engine::db_error, lease::FileKey, meta};
        use redb::{ReadableDatabase, ReadableTable};
        use std::{
            os::fd::AsFd,
            sync::{Arc, atomic::Ordering},
        };
        if !opts.min_dead_ratio.is_finite()
            || !(0.0 < opts.min_dead_ratio && opts.min_dead_ratio <= 1.0)
        {
            return Err(StorageError::InvalidArgument(
                "min_dead_ratio must be in (0, 1]".into(),
            ));
        }
        let publication = self.publication.lock().map_err(db_error)?;
        self.ensure_index_consistent()?;
        let mut state = self.active_segment.lock().map_err(db_error)?;
        let read = self.db.begin_read().map_err(db_error)?;
        let segments = read.open_table(meta::SEGMENTS).map_err(db_error)?;
        let mut selected = None;
        let mut max_id = state
            .fenced_segments
            .iter()
            .chain(&state.in_flight_compaction_segments)
            .copied()
            .max()
            .unwrap_or(0);
        for row in segments.iter().map_err(db_error)? {
            let (id, value) = row.map_err(db_error)?;
            let segment: meta::SegmentMeta = meta::decode(value.value())?;
            max_id = max_id.max(id.value());
            if id.value() == candidate_id
                && selected.is_none()
                && !state.in_flight_compaction_segments.contains(&id.value())
                && is_segment_eligible(&segment, opts)?
            {
                selected = Some((id.value(), segment));
            }
        }
        let Some((source_id, mut source_meta)) = selected else {
            return Ok(crate::CompactReport::default());
        };
        let objects = read.open_table(meta::OBJECTS).map_err(db_error)?;
        let mut candidates = Vec::new();
        for row in objects.iter().map_err(db_error)? {
            let (key, value) = row.map_err(db_error)?;
            let object: ObjectMeta = meta::decode(value.value())?;
            if matches!(object.location, crate::ObjectLocation::Packed { segment_id, .. } if segment_id == source_id)
            {
                let (bucket, key) = key.value();
                candidates.push(CandidateEntry {
                    bucket: bucket.into(),
                    key: key.into(),
                    meta: object,
                });
            }
        }
        drop(objects);
        drop(segments);
        drop(read);
        if candidates.is_empty() {
            source_meta.state = crate::SegmentState::Retired;
            source_meta.live_bytes = 0;
            let txn = self.db.begin_write().map_err(db_error)?;
            txn.open_table(meta::SEGMENTS)
                .map_err(db_error)?
                .insert(source_id, meta::encode(&source_meta)?.as_slice())
                .map_err(db_error)?;
            if let Err(error) = txn.commit() {
                self.index_dirty.store(true, Ordering::Release);
                let _ = self.ensure_index_consistent();
                return Err(db_error(error));
            }
            self.leases.mark_pending(FileKey::Segment(source_id));
            drop(state);
            drop(publication);
            self.run_gc()?;
            return Ok(crate::CompactReport {
                segments_compacted: 1,
                objects_relocated: 0,
                bytes_reclaimed: source_meta.committed_len,
                segments_retired: 1,
            });
        }
        let replacement_id = max_id.checked_add(1).ok_or(StorageError::CorruptedObject)?;
        if source_meta.state == crate::SegmentState::Active {
            source_meta.state = crate::SegmentState::Sealed;
            let txn = self.db.begin_write().map_err(db_error)?;
            txn.open_table(meta::SEGMENTS)
                .map_err(db_error)?
                .insert(source_id, meta::encode(&source_meta)?.as_slice())
                .map_err(db_error)?;
            txn.commit().map_err(db_error)?;
        }
        state.in_flight_compaction_segments.insert(source_id);
        state.in_flight_compaction_segments.insert(replacement_id);
        drop(state);
        drop(publication);
        let replacement_name = packed::segment_file_name(replacement_id);
        let mut uncertain = false;
        let mut created = false;
        let result = (|| -> Result<crate::CompactReport, StorageError> {
            let src = self
                .io
                .openat_read_nocache(
                    self.dirs.segments.as_fd(),
                    &packed::segment_file_name(source_id),
                )
                .map_err(|error| {
                    if error.kind() == std::io::ErrorKind::NotFound {
                        StorageError::CorruptedObject
                    } else {
                        StorageError::Io(error)
                    }
                })?;
            let dst = self.io.openat_segment_rw(
                self.dirs.segments.as_fd(),
                &replacement_name,
                true,
                true,
            )?;
            created = true;
            self.io
                .sync_dir(self.dirs.segments.as_fd(), self.config.sync_mode)?;
            let mut copied = Vec::new();
            let mut cursor = 0_u64;
            for entry in candidates {
                let new_offset = stream_copy_packed_record(
                    self.io.as_ref(),
                    src.as_fd(),
                    source_meta.committed_len,
                    dst.as_fd(),
                    cursor,
                    &entry.bucket,
                    &entry.key,
                    &entry.meta,
                )?;
                cursor = new_offset
                    .checked_add(entry.meta.size)
                    .ok_or(StorageError::CorruptedObject)?;
                copied.push(CopiedEntry {
                    bucket: entry.bucket,
                    key: entry.key,
                    old_meta: entry.meta,
                    new_offset,
                });
            }
            if let Err(error) = self.io.post_sync_cold_hint(src.as_fd()) {
                tracing::trace!(%error, "source cold hint failed");
            }
            self.io.sync_file(dst.as_fd(), self.config.sync_mode)?;
            if let Err(error) = self.io.post_sync_cold_hint(dst.as_fd()) {
                tracing::trace!(%error, "replacement cold hint failed");
            }
            self.io
                .sync_dir(self.dirs.segments.as_fd(), self.config.sync_mode)?;
            drop(src);
            drop(dst);
            let publication = self.publication.lock().map_err(db_error)?;
            self.ensure_index_consistent()?;
            let txn = self.db.begin_write().map_err(db_error)?;
            let mut relocated = Vec::new();
            let mut live_bytes = 0_u64;
            {
                let mut objects = txn.open_table(meta::OBJECTS).map_err(db_error)?;
                for entry in copied {
                    let current = objects
                        .get((entry.bucket.as_str(), entry.key.as_str()))
                        .map_err(db_error)?
                        .map(|v| meta::decode::<ObjectMeta>(v.value()))
                        .transpose()?;
                    if current.as_ref().is_none_or(|value| {
                        value.generation != entry.old_meta.generation
                            || value.location != entry.old_meta.location
                    }) {
                        continue;
                    }
                    let mut object = current.ok_or(StorageError::CorruptedObject)?;
                    object.location = crate::ObjectLocation::Packed {
                        segment_id: replacement_id,
                        offset: entry.new_offset,
                        length: object.size,
                    };
                    live_bytes = live_bytes
                        .checked_add(packed::record_footprint(object.size)?)
                        .ok_or(StorageError::CorruptedObject)?;
                    objects
                        .insert(
                            (entry.bucket.as_str(), entry.key.as_str()),
                            meta::encode(&object)?.as_slice(),
                        )
                        .map_err(db_error)?;
                    relocated.push((entry.bucket, entry.key, object));
                }
            }
            {
                let mut segments = txn.open_table(meta::SEGMENTS).map_err(db_error)?;
                let mut source: meta::SegmentMeta = {
                    let value = segments
                        .get(source_id)
                        .map_err(db_error)?
                        .ok_or(StorageError::CorruptedObject)?;
                    meta::decode(value.value())?
                };
                source.state = crate::SegmentState::Retired;
                source.live_bytes = 0;
                segments
                    .insert(source_id, meta::encode(&source)?.as_slice())
                    .map_err(db_error)?;
                if live_bytes != 0 {
                    let replacement = meta::SegmentMeta {
                        committed_len: cursor,
                        live_bytes,
                        state: crate::SegmentState::Sealed,
                    };
                    segments
                        .insert(replacement_id, meta::encode(&replacement)?.as_slice())
                        .map_err(db_error)?;
                }
            }
            uncertain = true;
            if let Err(error) = txn.commit() {
                self.index_dirty.store(true, Ordering::Release);
                let _ = self.ensure_index_consistent();
                return Err(db_error(error));
            }
            uncertain = false;
            for (bucket, key, object) in &relocated {
                self.index
                    .insert((bucket.clone(), key.clone()), Arc::new(object.clone()));
            }
            self.leases.mark_pending(FileKey::Segment(source_id));
            drop(publication);
            if live_bytes == 0 {
                self.io
                    .unlinkat_file(self.dirs.segments.as_fd(), &replacement_name)?;
                created = false;
            }
            Ok(crate::CompactReport {
                segments_compacted: 1,
                objects_relocated: relocated.len() as u64,
                bytes_reclaimed: source_meta
                    .committed_len
                    .saturating_sub(if live_bytes == 0 { 0 } else { cursor }),
                segments_retired: 1,
            })
        })();
        {
            let mut state = self.active_segment.lock().map_err(db_error)?;
            state.in_flight_compaction_segments.remove(&source_id);
            state.in_flight_compaction_segments.remove(&replacement_id);
            if result.is_err() {
                state.fenced_segments.insert(replacement_id);
            }
        }
        if result.is_err() && !uncertain && created {
            let _ = self
                .io
                .unlinkat_file(self.dirs.segments.as_fd(), &replacement_name);
        }
        if result.is_ok() {
            self.run_gc()?;
        }
        result
    }
}
