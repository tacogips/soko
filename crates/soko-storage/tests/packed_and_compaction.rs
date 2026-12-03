use soko_storage::{
    StorageConfig, StorageEngine, StorageError,
    meta::{self, ObjectLocation, ObjectMeta, SegmentMeta, SegmentState},
};
use std::collections::BTreeMap;

fn fixture(segment: Option<SegmentMeta>, offset: u64) -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    let engine = StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap();
    engine.create_bucket("bucket", false).unwrap();
    drop(engine);
    std::fs::write(dir.path().join("segments/seg-00000001.dat"), vec![7; 100]).unwrap();
    std::fs::write(dir.path().join("segments/seg-00000002.dat"), vec![8; 80]).unwrap();
    let db = redb::Database::open(dir.path().join("metadata.db")).unwrap();
    let txn = db.begin_write().unwrap();
    {
        let mut segments = txn.open_table(meta::SEGMENTS).unwrap();
        if let Some(segment) = segment {
            segments
                .insert(1, meta::encode(&segment).unwrap().as_slice())
                .unwrap();
        }
        segments
            .insert(
                2,
                meta::encode(&SegmentMeta {
                    committed_len: 40,
                    live_bytes: 0,
                    state: SegmentState::Active,
                })
                .unwrap()
                .as_slice(),
            )
            .unwrap();
        let mut objects = txn.open_table(meta::OBJECTS).unwrap();
        let object = ObjectMeta {
            generation: 1,
            location: ObjectLocation::Packed {
                segment_id: 1,
                offset,
                length: 10,
            },
            size: 10,
            etag: String::new(),
            last_modified: 0,
            content_type: String::new(),
            user_meta: BTreeMap::new(),
            derived_source: None,
        };
        objects
            .insert(("bucket", "key"), meta::encode(&object).unwrap().as_slice())
            .unwrap();
    }
    txn.commit().unwrap();
    drop(db);
    dir
}

#[test]
fn recovery_preflight_preserves_all_files_on_bad_reference() {
    for (segment, offset) in [
        (None, 40),
        (
            Some(SegmentMeta {
                committed_len: 50,
                live_bytes: 50,
                state: SegmentState::Retired,
            }),
            40,
        ),
        (
            Some(SegmentMeta {
                committed_len: 45,
                live_bytes: 45,
                state: SegmentState::Active,
            }),
            40,
        ),
    ] {
        let dir = fixture(segment, offset);
        assert!(matches!(
            StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())),
            Err(StorageError::CorruptedObject)
        ));
        assert_eq!(
            std::fs::metadata(dir.path().join("segments/seg-00000001.dat"))
                .unwrap()
                .len(),
            100
        );
        assert_eq!(
            std::fs::metadata(dir.path().join("segments/seg-00000002.dat"))
                .unwrap()
                .len(),
            80
        );
    }
}

#[test]
fn recovery_truncates_valid_tails_and_removes_orphans() {
    let dir = fixture(
        Some(SegmentMeta {
            committed_len: 50,
            live_bytes: 50,
            state: SegmentState::Active,
        }),
        40,
    );
    let orphan = dir.path().join("segments/seg-00000003.dat");
    std::fs::write(&orphan, b"orphan").unwrap();
    let _engine = StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap();
    assert_eq!(
        std::fs::metadata(dir.path().join("segments/seg-00000001.dat"))
            .unwrap()
            .len(),
        50
    );
    assert_eq!(
        std::fs::metadata(dir.path().join("segments/seg-00000002.dat"))
            .unwrap()
            .len(),
        40
    );
    assert!(!orphan.exists());
}

#[test]
fn delete_packed_object_dereferences_complete_record() {
    use redb::{ReadableDatabase, ReadableTableMetadata};
    let dir = fixture(
        Some(SegmentMeta {
            committed_len: 50,
            live_bytes: 50,
            state: SegmentState::Active,
        }),
        40,
    );
    let engine = StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap();
    assert!(engine.delete_object("bucket", "key", |_| Ok(())).unwrap());
    drop(engine);
    let db = redb::Database::open(dir.path().join("metadata.db")).unwrap();
    let read = db.begin_read().unwrap();
    let segments = read.open_table(meta::SEGMENTS).unwrap();
    let value = segments.get(1).unwrap().unwrap();
    let segment: SegmentMeta = meta::decode(value.value()).unwrap();
    assert_eq!(segment.live_bytes, 0);
    assert_eq!(read.open_table(meta::GC_QUEUE).unwrap().len().unwrap(), 0);
}

#[test]
fn offline_verify_is_non_mutating_and_checks_packed_crc() {
    let dir = fixture(
        Some(SegmentMeta {
            committed_len: 50,
            live_bytes: 50,
            state: SegmentState::Active,
        }),
        40,
    );
    let path = dir.path().join("segments/seg-00000001.dat");
    let (header, _) = soko_storage::packed::encode_record_header(1, "bucket", "key", b"0123456789");
    let mut bytes = header.to_vec();
    bytes.extend_from_slice(b"0123456789");
    std::fs::write(&path, &bytes).unwrap();
    std::fs::write(dir.path().join("segments/seg-00000002.dat"), [0; 40]).unwrap();
    let engine = StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap();
    assert!(matches!(
        StorageEngine::verify_offline(dir.path()),
        Err(StorageError::DatabaseLocked)
    ));
    drop(engine);
    assert_eq!(
        StorageEngine::verify_offline(dir.path())
            .unwrap()
            .checked_packed_objects,
        1
    );
    bytes.push(9);
    std::fs::write(&path, &bytes).unwrap();
    match StorageEngine::verify_offline(dir.path()) {
        Err(StorageError::RepairRequired(message)) => {
            assert!(message.contains("seg-00000001.dat"));
            assert!(message.contains("actual_len=51"));
            assert!(message.contains("committed_len=50"));
        }
        other => panic!("expected oversized tail diagnostic, got {other:?}"),
    }
    assert_eq!(std::fs::read(&path).unwrap(), bytes);
    bytes.pop();
    let last = bytes.pop().unwrap();
    std::fs::write(&path, &bytes).unwrap();
    assert!(matches!(
        StorageEngine::verify_offline(dir.path()),
        Err(StorageError::CorruptedObject)
    ));
    assert_eq!(std::fs::read(&path).unwrap(), bytes);
    bytes.push(last);
    bytes[40] ^= 1;
    std::fs::write(&path, &bytes).unwrap();
    assert!(matches!(
        StorageEngine::verify_offline(dir.path()),
        Err(StorageError::CorruptedObject)
    ));
    bytes[40] ^= 1;
    bytes[0] ^= 1;
    std::fs::write(&path, &bytes).unwrap();
    assert!(matches!(
        StorageEngine::verify_offline(dir.path()),
        Err(StorageError::CorruptedObject)
    ));
    assert_eq!(std::fs::read(&path).unwrap(), bytes);
}

#[test]
fn packed_writes_are_readable_after_restart_with_threshold_disabled() {
    let dir = tempfile::tempdir().unwrap();
    let config = StorageConfig::new(dir.path().to_path_buf());
    let engine = StorageEngine::open(config.clone()).unwrap();
    engine.create_bucket("bucket", false).unwrap();
    engine
        .put_packed(
            "bucket",
            "key",
            b"hello",
            "text/plain".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();
    engine
        .put_packed(
            "bucket",
            "empty",
            b"",
            "text/plain".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();
    engine
        .put_packed(
            "bucket",
            "key",
            b"world",
            "text/plain".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();
    let pinned = engine.get_pinned("bucket", "key").unwrap().unwrap();
    assert_eq!(
        &engine.read_slice_single_block(&pinned, 1, 3).unwrap()[..],
        b"orl"
    );
    drop(pinned);
    drop(engine);
    let engine = StorageEngine::open(config).unwrap();
    let pinned = engine.get_pinned("bucket", "key").unwrap().unwrap();
    assert_eq!(
        &engine.read_slice_single_block(&pinned, 0, 5).unwrap()[..],
        b"world"
    );
    let empty = engine.get_pinned("bucket", "empty").unwrap().unwrap();
    assert_eq!(
        engine.read_slice_single_block(&empty, 0, 0).unwrap().len(),
        0
    );
    drop(empty);
    drop(pinned);
    assert!(engine.delete_object("bucket", "key", |_| Ok(())).unwrap());
    assert_eq!(engine.verify_integrity().unwrap().checked_packed_objects, 1);
}

#[test]
fn packed_copy_survives_source_deletion() {
    let dir = tempfile::tempdir().unwrap();
    let mut config = StorageConfig::new(dir.path().to_path_buf());
    config.packed_threshold_bytes = 100;
    let engine = StorageEngine::open(config).unwrap();
    engine.create_bucket("bucket", false).unwrap();
    engine
        .put_packed(
            "bucket",
            "source",
            b"copy me",
            "text/plain".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();
    let source = engine.get_pinned("bucket", "source").unwrap().unwrap();
    engine
        .copy_object(
            &source,
            "bucket",
            "copy",
            "text/plain".into(),
            BTreeMap::new(),
            |_| Ok(()),
        )
        .unwrap();
    engine
        .delete_object("bucket", "source", |_| Ok(()))
        .unwrap();
    drop(source);
    let copy = engine.get_pinned("bucket", "copy").unwrap().unwrap();
    assert_eq!(
        &engine.read_slice_single_block(&copy, 0, 7).unwrap()[..],
        b"copy me"
    );
}

#[test]
fn derived_packed_publication_respects_destination_ownership_and_generation() {
    let dir = tempfile::tempdir().unwrap();
    let engine = StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap();
    engine.create_bucket("source", false).unwrap();
    engine.create_bucket("dest", false).unwrap();
    let mut source = soko_storage::DerivedSource {
        src_bucket: "source".into(),
        src_bucket_id: engine.head_bucket("source").unwrap().bucket_id,
        src_key: "key".into(),
        src_generation: 2,
    };
    engine
        .put_packed(
            "dest",
            "ordinary",
            b"ordinary",
            "".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();
    let publish = |key: &str, source: &soko_storage::DerivedSource| {
        engine.put_packed(
            "dest",
            key,
            b"derived",
            "".into(),
            BTreeMap::new(),
            Some(source.clone()),
            |_| Ok(()),
        )
    };
    assert!(matches!(
        publish("ordinary", &source),
        Err(StorageError::PreconditionFailed)
    ));
    publish("derived", &source).unwrap();
    source.src_generation = 1;
    assert!(matches!(
        publish("derived", &source),
        Err(StorageError::PreconditionFailed)
    ));
    source.src_generation = 3;
    publish("derived", &source).unwrap();
    engine.delete_bucket("source").unwrap();
    source.src_generation = 2;
    assert!(matches!(
        publish("derived", &source),
        Err(StorageError::PreconditionFailed)
    ));
    source.src_key = "other".into();
    assert!(matches!(
        publish("derived", &source),
        Err(StorageError::PreconditionFailed)
    ));
    source.src_key = "key".into();
    source.src_generation = 1;
    engine.create_bucket("source", false).unwrap();
    source.src_bucket_id = engine.head_bucket("source").unwrap().bucket_id;
    publish("derived", &source).unwrap();
}

#[test]
fn compaction_keeps_old_segment_until_reader_lease_drains() {
    let dir = tempfile::tempdir().unwrap();
    let engine = StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap();
    engine.create_bucket("bucket", false).unwrap();
    engine
        .put_packed(
            "bucket",
            "dead",
            b"old",
            "".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();
    engine
        .put_packed(
            "bucket",
            "live",
            b"live",
            "".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();
    let old = engine.get_pinned("bucket", "live").unwrap().unwrap();
    let old_path = dir.path().join("segments/seg-00000001.dat");
    engine.delete_object("bucket", "dead", |_| Ok(())).unwrap();
    let opts = soko_storage::CompactOptions {
        force: true,
        seal_active: true,
        ..Default::default()
    };
    let report = engine.run_compaction(&opts, None).unwrap();
    assert_eq!(report.objects_relocated, 1);
    assert!(old_path.exists());
    assert_eq!(
        &engine.read_slice_single_block(&old, 0, 4).unwrap()[..],
        b"live"
    );
    let current = engine.get_pinned("bucket", "live").unwrap().unwrap();
    assert_eq!(
        &engine.read_slice_single_block(&current, 0, 4).unwrap()[..],
        b"live"
    );
    drop(old);
    engine.run_gc().unwrap();
    assert!(!old_path.exists());
}

struct PauseCompaction {
    cold: std::sync::atomic::AtomicBool,
    fail_write: std::sync::atomic::AtomicBool,
    clone_calls: std::sync::atomic::AtomicUsize,
    ready: std::sync::mpsc::SyncSender<()>,
    resume: std::sync::Mutex<std::sync::mpsc::Receiver<()>>,
}
impl soko_storage::PlatformIo for PauseCompaction {
    fn clone_file_into_tmp(
        &self,
        src_dir: std::os::fd::BorrowedFd<'_>,
        src_name: &str,
        tmp_dir: std::os::fd::BorrowedFd<'_>,
        tmp_name: &str,
    ) -> std::io::Result<bool> {
        self.clone_calls
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        let src = soko_storage::NativePlatformIo.openat_read(src_dir, src_name)?;
        let dst = soko_storage::NativePlatformIo.openat_create_tmp(tmp_dir, tmp_name, false)?;
        std::io::copy(&mut std::fs::File::from(src), &mut std::fs::File::from(dst))?;
        Ok(true)
    }
    fn pwrite_all(
        &self,
        fd: std::os::fd::BorrowedFd<'_>,
        bytes: &[u8],
        offset: u64,
    ) -> std::io::Result<()> {
        if self
            .fail_write
            .swap(false, std::sync::atomic::Ordering::SeqCst)
        {
            soko_storage::NativePlatformIo.pwrite_all(fd, &bytes[..bytes.len().min(5)], offset)?;
            return Err(std::io::Error::other("injected write failure"));
        }
        soko_storage::NativePlatformIo.pwrite_all(fd, bytes, offset)
    }
    fn openat_segment_rw(
        &self,
        dir: std::os::fd::BorrowedFd<'_>,
        name: &str,
        create: bool,
        cold: bool,
    ) -> std::io::Result<std::os::fd::OwnedFd> {
        let fd = soko_storage::NativePlatformIo.openat_segment_rw(dir, name, create, cold)?;
        if cold {
            self.cold.store(true, std::sync::atomic::Ordering::SeqCst);
        }
        Ok(fd)
    }
    fn sync_file(
        &self,
        fd: std::os::fd::BorrowedFd<'_>,
        mode: soko_storage::SyncMode,
    ) -> std::io::Result<()> {
        soko_storage::NativePlatformIo.sync_file(fd, mode)?;
        if self.cold.swap(false, std::sync::atomic::Ordering::SeqCst) {
            self.ready.send(()).unwrap();
            self.resume.lock().unwrap().recv().unwrap();
        }
        Ok(())
    }
    fn sync_dir(
        &self,
        fd: std::os::fd::BorrowedFd<'_>,
        mode: soko_storage::SyncMode,
    ) -> std::io::Result<()> {
        soko_storage::NativePlatformIo.sync_dir(fd, mode)
    }
    fn pread(
        &self,
        fd: std::os::fd::BorrowedFd<'_>,
        buf: &mut [u8],
        offset: u64,
    ) -> std::io::Result<usize> {
        soko_storage::NativePlatformIo.pread(fd, buf, offset)
    }
    fn openat_read(
        &self,
        dir: std::os::fd::BorrowedFd<'_>,
        name: &str,
    ) -> std::io::Result<std::os::fd::OwnedFd> {
        soko_storage::NativePlatformIo.openat_read(dir, name)
    }
    fn openat_create_tmp(
        &self,
        dir: std::os::fd::BorrowedFd<'_>,
        name: &str,
        cold: bool,
    ) -> std::io::Result<std::os::fd::OwnedFd> {
        soko_storage::NativePlatformIo.openat_create_tmp(dir, name, cold)
    }
    fn renameat_into_shard(
        &self,
        tmp: std::os::fd::BorrowedFd<'_>,
        name: &str,
        shard: std::os::fd::BorrowedFd<'_>,
        blob: &str,
    ) -> std::io::Result<()> {
        soko_storage::NativePlatformIo.renameat_into_shard(tmp, name, shard, blob)
    }
    fn unlinkat_file(&self, dir: std::os::fd::BorrowedFd<'_>, name: &str) -> std::io::Result<()> {
        soko_storage::NativePlatformIo.unlinkat_file(dir, name)
    }
    fn post_sync_cold_hint(&self, fd: std::os::fd::BorrowedFd<'_>) -> std::io::Result<()> {
        soko_storage::NativePlatformIo.post_sync_cold_hint(fd)
    }
    fn copy_file_seam(
        &self,
        src: std::os::fd::BorrowedFd<'_>,
        dst: std::os::fd::BorrowedFd<'_>,
        len: u64,
    ) -> std::io::Result<u64> {
        soko_storage::NativePlatformIo.copy_file_seam(src, dst, len)
    }
}

#[test]
fn compaction_skips_concurrent_overwrite_and_accounts_dead_copy() {
    use redb::ReadableDatabase;
    use std::sync::{Arc, atomic::AtomicBool, mpsc};
    let dir = tempfile::tempdir().unwrap();
    let (ready_tx, ready_rx) = mpsc::sync_channel(1);
    let (resume_tx, resume_rx) = mpsc::channel();
    let io = Arc::new(PauseCompaction {
        cold: AtomicBool::new(false),
        fail_write: AtomicBool::new(false),
        clone_calls: std::sync::atomic::AtomicUsize::new(0),
        ready: ready_tx,
        resume: std::sync::Mutex::new(resume_rx),
    });
    let engine = Arc::new(
        StorageEngine::open_with_platform(StorageConfig::new(dir.path().to_path_buf()), io)
            .unwrap(),
    );
    engine.create_bucket("bucket", false).unwrap();
    engine
        .put_packed(
            "bucket",
            "dead",
            b"old",
            "".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();
    engine
        .put_packed(
            "bucket",
            "live",
            b"live",
            "".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();
    engine.delete_object("bucket", "dead", |_| Ok(())).unwrap();
    let worker = Arc::clone(&engine);
    let handle = std::thread::spawn(move || {
        worker
            .run_compaction(
                &soko_storage::CompactOptions {
                    force: true,
                    seal_active: true,
                    ..Default::default()
                },
                None,
            )
            .unwrap()
    });
    ready_rx
        .recv_timeout(std::time::Duration::from_secs(10))
        .unwrap();
    engine
        .put_packed(
            "bucket",
            "live",
            b"new",
            "".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();
    resume_tx.send(()).unwrap();
    let report = handle.join().unwrap();
    assert_eq!(report.objects_relocated, 0);
    let current = engine.get_pinned("bucket", "live").unwrap().unwrap();
    assert_eq!(
        &engine.read_slice_single_block(&current, 0, 3).unwrap()[..],
        b"new"
    );
    drop(current);
    drop(engine);
    let db = redb::Database::open(dir.path().join("metadata.db")).unwrap();
    let read = db.begin_read().unwrap();
    let segments = read.open_table(meta::SEGMENTS).unwrap();
    let replacement: SegmentMeta = meta::decode(segments.get(2).unwrap().unwrap().value()).unwrap();
    assert_eq!((replacement.committed_len, replacement.live_bytes), (44, 0));
    drop(segments);
    drop(read);
    drop(db);
    let engine = StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap();
    let report = engine
        .run_compaction(&soko_storage::CompactOptions::default(), None)
        .unwrap();
    assert_eq!(report.segments_compacted, 1);
    assert!(!dir.path().join("segments/seg-00000002.dat").exists());
    assert!(!dir.path().join("segments/seg-00000004.dat").exists());
    drop(engine);
    let db = redb::Database::open(dir.path().join("metadata.db")).unwrap();
    let read = db.begin_read().unwrap();
    let segments = read.open_table(meta::SEGMENTS).unwrap();
    assert!(segments.get(2).unwrap().is_none());
    assert!(segments.get(4).unwrap().is_none());
}

#[test]
fn packed_precommit_write_failure_truncates_tail() {
    use std::sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
        mpsc,
    };
    let dir = tempfile::tempdir().unwrap();
    let (ready, _) = mpsc::sync_channel(1);
    let (_, resume) = mpsc::channel();
    let io = Arc::new(PauseCompaction {
        cold: AtomicBool::new(false),
        fail_write: AtomicBool::new(false),
        clone_calls: std::sync::atomic::AtomicUsize::new(0),
        ready,
        resume: std::sync::Mutex::new(resume),
    });
    let engine =
        StorageEngine::open_with_platform(StorageConfig::new(dir.path().to_path_buf()), io.clone())
            .unwrap();
    engine.create_bucket("bucket", false).unwrap();
    engine
        .put_packed(
            "bucket",
            "old",
            b"good",
            "".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();
    let path = dir.path().join("segments/seg-00000001.dat");
    assert_eq!(std::fs::metadata(&path).unwrap().len(), 44);
    io.fail_write.store(true, Ordering::SeqCst);
    assert!(
        engine
            .put_packed(
                "bucket",
                "new",
                b"bad",
                "".into(),
                BTreeMap::new(),
                None,
                |_| Ok(())
            )
            .is_err()
    );
    assert_eq!(std::fs::metadata(&path).unwrap().len(), 44);
    engine
        .put_packed(
            "bucket",
            "new",
            b"good",
            "".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();
    let old = engine.get_pinned("bucket", "old").unwrap().unwrap();
    assert_eq!(
        &engine.read_slice_single_block(&old, 0, 4).unwrap()[..],
        b"good"
    );
}

struct UncertainOnce(std::sync::atomic::AtomicBool);
impl soko_storage::MultipartCommitHook for UncertainOnce {
    fn after_packed_commit_uncertain(&self) -> Result<(), StorageError> {
        if self.0.swap(false, std::sync::atomic::Ordering::SeqCst) {
            Err(StorageError::Metadata("injected uncertain commit".into()))
        } else {
            Ok(())
        }
    }
}

#[test]
fn uncertain_packed_commit_never_truncates_committed_data() {
    use std::sync::{Arc, atomic::AtomicBool};
    let dir = tempfile::tempdir().unwrap();
    let config = StorageConfig::new(dir.path().to_path_buf());
    let engine = StorageEngine::open_with_hooks(
        config.clone(),
        Arc::new(soko_storage::NativePlatformIo),
        Arc::new(UncertainOnce(AtomicBool::new(true))),
    )
    .unwrap();
    engine.create_bucket("bucket", false).unwrap();
    assert!(
        engine
            .put_packed(
                "bucket",
                "committed",
                b"saved",
                "".into(),
                BTreeMap::new(),
                None,
                |_| Ok(())
            )
            .is_err()
    );
    let path = dir.path().join("segments/seg-00000001.dat");
    assert_eq!(std::fs::metadata(path).unwrap().len(), 45);
    let pinned = engine.get_pinned("bucket", "committed").unwrap().unwrap();
    assert_eq!(
        &engine.read_slice_single_block(&pinned, 0, 5).unwrap()[..],
        b"saved"
    );
    drop(pinned);
    engine
        .put_packed(
            "bucket",
            "next",
            b"new",
            "".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();
    assert!(dir.path().join("segments/seg-00000002.dat").exists());
    engine
        .delete_object("bucket", "committed", |_| Ok(()))
        .unwrap();
    let report = engine
        .run_compaction(&soko_storage::CompactOptions::default(), None)
        .unwrap();
    assert_eq!(report.segments_retired, 1);
    assert!(!dir.path().join("segments/seg-00000001.dat").exists());
    drop(engine);
    let engine = StorageEngine::open(config).unwrap();
    let pinned = engine.get_pinned("bucket", "next").unwrap().unwrap();
    assert_eq!(
        &engine.read_slice_single_block(&pinned, 0, 3).unwrap()[..],
        b"new"
    );
}

#[test]
fn blob_copy_uses_fast_clone_and_preserves_etag() {
    use std::{
        io::Write,
        sync::{
            Arc,
            atomic::{AtomicBool, AtomicUsize, Ordering},
            mpsc,
        },
    };
    let dir = tempfile::tempdir().unwrap();
    let (ready, _) = mpsc::sync_channel(1);
    let (_, resume) = mpsc::channel();
    let io = Arc::new(PauseCompaction {
        cold: AtomicBool::new(false),
        fail_write: AtomicBool::new(false),
        clone_calls: AtomicUsize::new(0),
        ready,
        resume: std::sync::Mutex::new(resume),
    });
    let engine =
        StorageEngine::open_with_platform(StorageConfig::new(dir.path().to_path_buf()), io.clone())
            .unwrap();
    engine.create_bucket("bucket", false).unwrap();
    let mut writer = engine.begin_blob_write(Some(7)).unwrap();
    writer.write_all(b"payload").unwrap();
    let original = engine
        .publish_blob(
            "bucket",
            "source",
            writer.finish().unwrap(),
            "".into(),
            BTreeMap::new(),
            |_| Ok(()),
        )
        .unwrap();
    let source = engine.get_pinned("bucket", "source").unwrap().unwrap();
    let copy = engine
        .copy_object(
            &source,
            "bucket",
            "copy",
            "".into(),
            BTreeMap::new(),
            |_| Ok(()),
        )
        .unwrap();
    assert_eq!(io.clone_calls.load(Ordering::SeqCst), 1);
    assert_eq!(copy.etag, original.etag);
    let pinned = engine.get_pinned("bucket", "copy").unwrap().unwrap();
    assert_eq!(
        &engine.read_slice_single_block(&pinned, 0, 7).unwrap()[..],
        b"payload"
    );
}

#[test]
fn multipart_completion_dereferences_replaced_packed_record() {
    use redb::ReadableDatabase;
    let dir = tempfile::tempdir().unwrap();
    let engine = StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap();
    engine.create_bucket("bucket", false).unwrap();
    engine
        .put_packed(
            "bucket",
            "key",
            b"old",
            "".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();
    let upload = engine
        .create_multipart_upload("bucket", "key", "".into(), BTreeMap::new())
        .unwrap();
    let part = engine
        .upload_part("bucket", "key", &upload, 1, b"new")
        .unwrap();
    engine
        .complete_multipart_upload(
            "bucket",
            "key",
            &upload,
            &[soko_storage::MultipartPartInput {
                part_number: 1,
                etag: part.etag,
            }],
        )
        .unwrap();
    let pinned = engine.get_pinned("bucket", "key").unwrap().unwrap();
    assert_eq!(
        &engine.read_slice_single_block(&pinned, 0, 3).unwrap()[..],
        b"new"
    );
    drop(pinned);
    drop(engine);
    let db = redb::Database::open(dir.path().join("metadata.db")).unwrap();
    let read = db.begin_read().unwrap();
    let table = read.open_table(meta::SEGMENTS).unwrap();
    let segment: SegmentMeta = meta::decode(table.get(1).unwrap().unwrap().value()).unwrap();
    assert_eq!(segment.live_bytes, 0);
}

#[test]
fn compaction_processes_multiple_eligible_segments() {
    let dir = tempfile::tempdir().unwrap();
    let mut config = StorageConfig::new(dir.path().to_path_buf());
    config.segment_max_bytes = 45;
    let engine = StorageEngine::open(config).unwrap();
    engine.create_bucket("bucket", false).unwrap();
    for key in ["one", "two", "three"] {
        engine
            .put_packed(
                "bucket",
                key,
                b"abc",
                "".into(),
                BTreeMap::new(),
                None,
                |_| Ok(()),
            )
            .unwrap();
    }
    for key in ["one", "two"] {
        engine.delete_object("bucket", key, |_| Ok(())).unwrap();
    }
    let report = engine
        .run_compaction(&soko_storage::CompactOptions::default(), None)
        .unwrap();
    assert_eq!(report.segments_compacted, 2);
    assert!(!dir.path().join("segments/seg-00000004.dat").exists());
    let pinned = engine.get_pinned("bucket", "three").unwrap().unwrap();
    assert_eq!(
        &engine.read_slice_single_block(&pinned, 0, 3).unwrap()[..],
        b"abc"
    );
}

#[test]
fn multipart_etag_copy_uses_streaming_fallback() {
    use std::sync::{
        Arc,
        atomic::{AtomicBool, AtomicUsize, Ordering},
        mpsc,
    };
    let dir = tempfile::tempdir().unwrap();
    let (ready, _) = mpsc::sync_channel(1);
    let (_, resume) = mpsc::channel();
    let io = Arc::new(PauseCompaction {
        cold: AtomicBool::new(false),
        fail_write: AtomicBool::new(false),
        clone_calls: AtomicUsize::new(0),
        ready,
        resume: std::sync::Mutex::new(resume),
    });
    let engine =
        StorageEngine::open_with_platform(StorageConfig::new(dir.path().to_path_buf()), io.clone())
            .unwrap();
    engine.create_bucket("bucket", false).unwrap();
    let upload = engine
        .create_multipart_upload("bucket", "source", "".into(), BTreeMap::new())
        .unwrap();
    let part = engine
        .upload_part("bucket", "source", &upload, 1, b"data")
        .unwrap();
    engine
        .complete_multipart_upload(
            "bucket",
            "source",
            &upload,
            &[soko_storage::MultipartPartInput {
                part_number: 1,
                etag: part.etag,
            }],
        )
        .unwrap();
    let source = engine.get_pinned("bucket", "source").unwrap().unwrap();
    engine
        .copy_object(
            &source,
            "bucket",
            "copy",
            "".into(),
            BTreeMap::new(),
            |_| Ok(()),
        )
        .unwrap();
    assert_eq!(io.clone_calls.load(Ordering::SeqCst), 0);
    let copy = engine.get_pinned("bucket", "copy").unwrap().unwrap();
    assert_eq!(
        &engine.read_slice_single_block(&copy, 0, 4).unwrap()[..],
        b"data"
    );
}
