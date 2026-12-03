//! Packed segment record framing and validation.
use crate::{ObjectLocation, ObjectMeta, PlatformIo, StorageError, SyncMode};
use sha2::{Digest, Sha256};
use std::{collections::HashSet, os::fd::BorrowedFd};

pub const PACKED_MAGIC: [u8; 4] = *b"SKP1";
pub const PACKED_HEADER_LEN: u64 = 40;

pub fn segment_file_name(segment_id: u32) -> String {
    format!("seg-{segment_id:08}.dat")
}
pub fn parse_segment_file_name(name: &str) -> Option<u32> {
    let digits = name.strip_prefix("seg-")?.strip_suffix(".dat")?;
    if digits.len() != 8 || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    digits.parse().ok()
}
pub fn use_packed_storage(threshold: u64, object_size: u64) -> bool {
    threshold > 0 && object_size < threshold
}
pub fn record_footprint(payload_len: u64) -> Result<u64, StorageError> {
    PACKED_HEADER_LEN
        .checked_add(payload_len)
        .ok_or(StorageError::CorruptedObject)
}
pub fn compute_key_hash(bucket: &str, key: &str) -> u64 {
    let mut hash = Sha256::new();
    hash.update(bucket.as_bytes());
    hash.update([0]);
    hash.update(key.as_bytes());
    let digest = hash.finalize();
    let mut first = [0; 8];
    first.copy_from_slice(&digest[..8]);
    u64::from_le_bytes(first)
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PackedRecordHeader {
    pub flags: u32,
    pub generation: u64,
    pub key_hash: u64,
    pub length: u64,
    pub payload_crc32c: u32,
    pub header_crc32c: u32,
}
pub fn encode_record_header(
    generation: u64,
    bucket: &str,
    key: &str,
    payload: &[u8],
) -> ([u8; 40], PackedRecordHeader) {
    let bytes = encode_record_header_with_crc(
        generation,
        compute_key_hash(bucket, key),
        payload.len() as u64,
        crc32c::crc32c(payload),
    );
    let header = PackedRecordHeader {
        flags: 0,
        generation,
        key_hash: compute_key_hash(bucket, key),
        length: payload.len() as u64,
        payload_crc32c: crc32c::crc32c(payload),
        header_crc32c: u32::from_le_bytes(bytes[36..40].try_into().expect("fixed header slice")),
    };
    (bytes, header)
}
pub fn encode_record_header_with_crc(
    generation: u64,
    key_hash: u64,
    length: u64,
    payload_crc32c: u32,
) -> [u8; 40] {
    let mut b = [0; 40];
    b[..4].copy_from_slice(&PACKED_MAGIC);
    b[8..16].copy_from_slice(&generation.to_le_bytes());
    b[16..24].copy_from_slice(&key_hash.to_le_bytes());
    b[24..32].copy_from_slice(&length.to_le_bytes());
    b[32..36].copy_from_slice(&payload_crc32c.to_le_bytes());
    let crc = crc32c::crc32c(&b[..36]);
    b[36..40].copy_from_slice(&crc.to_le_bytes());
    b
}
pub fn decode_record_header(b: &[u8; 40]) -> Result<PackedRecordHeader, StorageError> {
    let u32_at = |n| u32::from_le_bytes(b[n..n + 4].try_into().expect("fixed header slice"));
    let u64_at = |n| u64::from_le_bytes(b[n..n + 8].try_into().expect("fixed header slice"));
    let h = PackedRecordHeader {
        flags: u32_at(4),
        generation: u64_at(8),
        key_hash: u64_at(16),
        length: u64_at(24),
        payload_crc32c: u32_at(32),
        header_crc32c: u32_at(36),
    };
    if b[..4] != PACKED_MAGIC || h.flags != 0 || h.header_crc32c != crc32c::crc32c(&b[..36]) {
        return Err(StorageError::CorruptedObject);
    }
    Ok(h)
}
pub(crate) fn pread_exact(
    io: &dyn PlatformIo,
    fd: BorrowedFd<'_>,
    mut buf: &mut [u8],
    mut offset: u64,
) -> Result<(), StorageError> {
    while !buf.is_empty() {
        match io.pread(fd, buf, offset) {
            Ok(0) => return Err(StorageError::CorruptedObject),
            Ok(n) => {
                offset = offset
                    .checked_add(n as u64)
                    .ok_or(StorageError::CorruptedObject)?;
                buf = &mut buf[n..];
            }
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
            Err(e) => return Err(e.into()),
        }
    }
    Ok(())
}
pub(crate) fn read_checked_header(
    io: &dyn PlatformIo,
    fd: BorrowedFd<'_>,
    committed: u64,
    bucket: &str,
    key: &str,
    meta: &ObjectMeta,
) -> Result<(PackedRecordHeader, u64), StorageError> {
    let ObjectLocation::Packed { offset, length, .. } = meta.location else {
        return Err(StorageError::CorruptedObject);
    };
    if offset < PACKED_HEADER_LEN
        || length != meta.size
        || offset
            .checked_add(length)
            .filter(|end| *end <= committed)
            .is_none()
    {
        return Err(StorageError::CorruptedObject);
    }
    let mut bytes = [0; 40];
    pread_exact(io, fd, &mut bytes, offset - PACKED_HEADER_LEN)?;
    let h = decode_record_header(&bytes)?;
    if h.generation != meta.generation
        || h.key_hash != compute_key_hash(bucket, key)
        || h.length != length
    {
        return Err(StorageError::CorruptedObject);
    }
    Ok((h, offset))
}
pub fn verify_packed_record(
    io: &dyn PlatformIo,
    fd: BorrowedFd<'_>,
    committed: u64,
    bucket: &str,
    key: &str,
    meta: &ObjectMeta,
) -> Result<(), StorageError> {
    let (h, offset) = read_checked_header(io, fd, committed, bucket, key, meta)?;
    let mut buf = [0; 65536];
    let mut done = 0;
    let mut crc = 0;
    while done < h.length {
        let n = (h.length - done).min(buf.len() as u64) as usize;
        pread_exact(
            io,
            fd,
            &mut buf[..n],
            offset
                .checked_add(done)
                .ok_or(StorageError::CorruptedObject)?,
        )?;
        crc = crc32c::crc32c_append(crc, &buf[..n]);
        done += n as u64;
    }
    if crc != h.payload_crc32c {
        return Err(StorageError::CorruptedObject);
    }
    Ok(())
}
#[derive(Debug, Default)]
pub struct ActiveSegmentState {
    pub active_segment_id: Option<u32>,
    pub fenced_segments: HashSet<u32>,
    pub in_flight_compaction_segments: HashSet<u32>,
}
pub fn should_rotate_segment(
    committed_len: u64,
    record_bytes: u64,
    segment_max_bytes: u64,
) -> bool {
    committed_len > 0 && committed_len.saturating_add(record_bytes) > segment_max_bytes
}
pub fn write_and_sync_packed_record(
    io: &dyn PlatformIo,
    fd: BorrowedFd<'_>,
    start: u64,
    header: &[u8; 40],
    payload: &[u8],
    mode: SyncMode,
) -> Result<(), StorageError> {
    let offset = start
        .checked_add(PACKED_HEADER_LEN)
        .ok_or(StorageError::CorruptedObject)?;
    offset
        .checked_add(payload.len() as u64)
        .ok_or(StorageError::CorruptedObject)?;
    for (bytes, write_offset) in [(header.as_slice(), start), (payload, offset)] {
        loop {
            match io.pwrite_all(fd, bytes, write_offset) {
                Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
                result => {
                    result?;
                    break;
                }
            }
        }
    }
    io.sync_file(fd, mode)?;
    Ok(())
}
pub fn rollback_uncommitted_tail(
    io: &dyn PlatformIo,
    fd: BorrowedFd<'_>,
    len: u64,
    mode: SyncMode,
) -> Result<(), StorageError> {
    io.ftruncate_file(fd, len)?;
    io.sync_file(fd, mode)?;
    Ok(())
}

impl crate::engine::StorageEngine {
    #[allow(clippy::too_many_arguments)]
    pub fn put_packed<F>(
        &self,
        bucket: &str,
        key: &str,
        payload: &[u8],
        content_type: String,
        user_meta: std::collections::BTreeMap<String, String>,
        derived_source: Option<crate::DerivedSource>,
        precondition: F,
    ) -> Result<ObjectMeta, StorageError>
    where
        F: FnOnce(Option<&ObjectMeta>) -> Result<(), StorageError>,
    {
        self.put_packed_inner(
            bucket,
            key,
            payload,
            content_type,
            user_meta,
            derived_source,
            None,
            precondition,
        )
    }
    #[allow(clippy::too_many_arguments)]
    pub fn put_packed_for_destination_instance<F>(
        &self,
        bucket: &str,
        key: &str,
        payload: &[u8],
        content_type: String,
        user_meta: std::collections::BTreeMap<String, String>,
        derived_source: crate::DerivedSource,
        expected_dst_bucket_id: [u8; 16],
        precondition: F,
    ) -> Result<ObjectMeta, StorageError>
    where
        F: FnOnce(Option<&ObjectMeta>) -> Result<(), StorageError>,
    {
        self.put_packed_inner(
            bucket,
            key,
            payload,
            content_type,
            user_meta,
            Some(derived_source),
            Some(expected_dst_bucket_id),
            precondition,
        )
    }
    #[allow(clippy::too_many_arguments)]
    fn put_packed_inner<F>(
        &self,
        bucket: &str,
        key: &str,
        payload: &[u8],
        content_type: String,
        user_meta: std::collections::BTreeMap<String, String>,
        derived_source: Option<crate::DerivedSource>,
        expected_dst_bucket_id: Option<[u8; 16]>,
        precondition: F,
    ) -> Result<ObjectMeta, StorageError>
    where
        F: FnOnce(Option<&ObjectMeta>) -> Result<(), StorageError>,
    {
        use md5::{Digest, Md5};
        use redb::{ReadableDatabase, ReadableTable};
        use std::{
            os::fd::AsFd,
            sync::{Arc, atomic::Ordering},
        };
        let _publication = self.publication.lock().map_err(crate::engine::db_error)?;
        self.ensure_index_consistent()?;
        self.head_bucket(bucket)?;
        let previous = self
            .index
            .get(&(bucket.to_owned(), key.to_owned()))
            .map(|v| Arc::clone(v.value()));
        precondition(previous.as_deref())?;
        let mut state = self
            .active_segment
            .lock()
            .map_err(crate::engine::db_error)?;
        let read = self.db.begin_read().map_err(crate::engine::db_error)?;
        let segments = read
            .open_table(crate::meta::SEGMENTS)
            .map_err(crate::engine::db_error)?;
        let mut active = None;
        let mut to_seal = Vec::new();
        let mut max_id = state
            .fenced_segments
            .iter()
            .chain(&state.in_flight_compaction_segments)
            .copied()
            .max()
            .unwrap_or(0);
        for row in segments.iter().map_err(crate::engine::db_error)? {
            let (id, value) = row.map_err(crate::engine::db_error)?;
            max_id = max_id.max(id.value());
            let segment: crate::meta::SegmentMeta = crate::meta::decode(value.value())?;
            if segment.state == crate::SegmentState::Active {
                if active.is_none() && !state.fenced_segments.contains(&id.value()) {
                    active = Some((id.value(), segment));
                } else {
                    to_seal.push((id.value(), segment));
                }
            }
        }
        drop(segments);
        drop(read);
        let footprint = record_footprint(payload.len() as u64)?;
        let rotate = active.as_ref().is_none_or(|(_, segment)| {
            should_rotate_segment(
                segment.committed_len,
                footprint,
                self.config.segment_max_bytes,
            )
        });
        if rotate && let Some(old) = active.take() {
            to_seal.push(old);
        }
        let (id, mut segment, created) = if let Some((id, segment)) = active {
            (id, segment, false)
        } else {
            let id = max_id.checked_add(1).ok_or(StorageError::CorruptedObject)?;
            (
                id,
                crate::meta::SegmentMeta {
                    committed_len: 0,
                    live_bytes: 0,
                    state: crate::SegmentState::Active,
                },
                true,
            )
        };
        let name = segment_file_name(id);
        let fd = self
            .io
            .openat_segment_rw(self.dirs.segments.as_fd(), &name, created, false)?;
        if created
            && let Err(error) = self
                .io
                .sync_dir(self.dirs.segments.as_fd(), self.config.sync_mode)
        {
            state.fenced_segments.insert(id);
            let _ = self.io.unlinkat_file(self.dirs.segments.as_fd(), &name);
            return Err(error.into());
        }
        let start = segment.committed_len;
        let txn = match self.db.begin_write() {
            Ok(txn) => txn,
            Err(error) => {
                if created {
                    state.fenced_segments.insert(id);
                    let _ = self.io.unlinkat_file(self.dirs.segments.as_fd(), &name);
                }
                return Err(crate::engine::db_error(error));
            }
        };
        if let Err(error) = self.check_derived_destination(
            &txn,
            bucket,
            previous.as_deref(),
            derived_source.as_ref(),
            expected_dst_bucket_id,
        ) {
            if created {
                state.fenced_segments.insert(id);
                let _ = self.io.unlinkat_file(self.dirs.segments.as_fd(), &name);
            }
            return Err(error);
        }
        let build = (|| -> Result<ObjectMeta, StorageError> {
            let generation = {
                let mut seq = txn
                    .open_table(crate::meta::META_SEQ)
                    .map_err(crate::engine::db_error)?;
                let generation = seq
                    .get("generation")
                    .map_err(crate::engine::db_error)?
                    .map_or(0, |v| v.value())
                    .checked_add(1)
                    .ok_or(StorageError::CorruptedObject)?;
                seq.insert("generation", generation)
                    .map_err(crate::engine::db_error)?;
                generation
            };
            let (header, _) = encode_record_header(generation, bucket, key, payload);
            write_and_sync_packed_record(
                self.io.as_ref(),
                fd.as_fd(),
                start,
                &header,
                payload,
                self.config.sync_mode,
            )?;
            segment.committed_len = start
                .checked_add(footprint)
                .ok_or(StorageError::CorruptedObject)?;
            segment.live_bytes = segment
                .live_bytes
                .checked_add(footprint)
                .ok_or(StorageError::CorruptedObject)?;
            let object = ObjectMeta {
                generation,
                location: ObjectLocation::Packed {
                    segment_id: id,
                    offset: start + PACKED_HEADER_LEN,
                    length: payload.len() as u64,
                },
                size: payload.len() as u64,
                etag: format!("\"{}\"", hex::encode(Md5::digest(payload))),
                last_modified: crate::engine::now(),
                content_type,
                user_meta,
                derived_source,
            };
            {
                let mut table = txn
                    .open_table(crate::meta::SEGMENTS)
                    .map_err(crate::engine::db_error)?;
                for (old_id, mut old) in to_seal.clone() {
                    old.state = crate::SegmentState::Sealed;
                    table
                        .insert(old_id, crate::meta::encode(&old)?.as_slice())
                        .map_err(crate::engine::db_error)?;
                }
                table
                    .insert(id, crate::meta::encode(&segment)?.as_slice())
                    .map_err(crate::engine::db_error)?;
            }
            if let Some(old) = &previous {
                crate::operations::dereference_location_in_txn(&txn, &old.location)?;
            }
            txn.open_table(crate::meta::OBJECTS)
                .map_err(crate::engine::db_error)?
                .insert((bucket, key), crate::meta::encode(&object)?.as_slice())
                .map_err(crate::engine::db_error)?;
            self.hook.before_packed_commit()?;
            Ok(object)
        })();
        let object = match build {
            Ok(value) => value,
            Err(error) => {
                if rollback_uncommitted_tail(
                    self.io.as_ref(),
                    fd.as_fd(),
                    start,
                    self.config.sync_mode,
                )
                .is_err()
                {
                    state.fenced_segments.insert(id);
                }
                if created {
                    state.fenced_segments.insert(id);
                    let _ = self.io.unlinkat_file(self.dirs.segments.as_fd(), &name);
                }
                return Err(error);
            }
        };
        let commit_result = if self.hook.simulate_packed_commit_rollback() {
            drop(txn);
            Err(StorageError::Metadata(
                "injected uncertain commit rollback".into(),
            ))
        } else {
            txn.commit().map_err(crate::engine::db_error)
        };
        let commit_result = commit_result.and_then(|()| self.hook.after_packed_commit_uncertain());
        if let Err(error) = commit_result {
            state.fenced_segments.insert(id);
            self.index_dirty.store(true, Ordering::Release);
            let _ = self.ensure_index_consistent();
            let authoritative = (|| -> Result<Option<crate::meta::SegmentMeta>, StorageError> {
                let read = self.db.begin_read().map_err(crate::engine::db_error)?;
                let table = read
                    .open_table(crate::meta::SEGMENTS)
                    .map_err(crate::engine::db_error)?;
                table
                    .get(id)
                    .map_err(crate::engine::db_error)?
                    .map(|value| crate::meta::decode(value.value()))
                    .transpose()
            })();
            match authoritative {
                Ok(None) if created => {
                    let _ = self.io.unlinkat_file(self.dirs.segments.as_fd(), &name);
                }
                Ok(Some(committed)) if !created && committed.committed_len == start => {
                    let _ = rollback_uncommitted_tail(
                        self.io.as_ref(),
                        fd.as_fd(),
                        start,
                        self.config.sync_mode,
                    );
                }
                _ => {}
            }
            return Err(error);
        }
        state.active_segment_id = Some(id);
        self.index.insert(
            (bucket.to_owned(), key.to_owned()),
            Arc::new(object.clone()),
        );
        if let Some(old) = previous
            && matches!(old.location, ObjectLocation::Blob { .. })
        {
            self.leases.mark_pending((&old.location).into());
        }
        Ok(object)
    }
}
