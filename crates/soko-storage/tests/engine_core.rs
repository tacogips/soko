use soko_storage::{
    config::{StorageConfig, StorageError},
    engine::StorageEngine,
    meta::{ObjectLocation, blob_id_hex},
};
use std::{collections::BTreeMap, io::Write};

fn put(engine: &StorageEngine, key: &str, body: &[u8]) {
    let mut writer = engine.begin_blob_write(Some(body.len() as u64)).unwrap();
    writer.write_all(body).unwrap();
    let staged = writer.finish().unwrap();
    engine
        .publish_blob(
            "bucket",
            key,
            staged,
            "text/plain".into(),
            BTreeMap::new(),
            |_| Ok(()),
        )
        .unwrap();
}

#[test]
fn packed_threshold_is_accepted_at_startup() {
    let dir = tempfile::tempdir().unwrap();
    let mut config = StorageConfig::new(dir.path().to_path_buf());
    config.packed_threshold_bytes = 1;
    assert_eq!(
        StorageEngine::open(config)
            .unwrap()
            .packed_threshold_bytes(),
        1
    );
}

#[test]
fn buckets_refuse_duplicates_and_nonempty_deletion() {
    let dir = tempfile::tempdir().unwrap();
    let engine = StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap();
    assert!(matches!(
        engine.head_bucket("bucket"),
        Err(StorageError::NoSuchBucket)
    ));
    engine.create_bucket("bucket", false).unwrap();
    assert!(matches!(
        engine.create_bucket("bucket", false),
        Err(StorageError::BucketAlreadyExists)
    ));
    put(&engine, "key", b"value");
    assert!(matches!(
        engine.delete_bucket("bucket"),
        Err(StorageError::BucketNotEmpty)
    ));
    engine.delete_object("bucket", "key", |_| Ok(())).unwrap();
    let id = engine
        .create_multipart_upload("bucket", "in-flight", "text/plain".into(), BTreeMap::new())
        .unwrap();
    assert!(matches!(
        engine.delete_bucket("bucket"),
        Err(StorageError::BucketNotEmpty)
    ));
    engine
        .abort_multipart_upload("bucket", "in-flight", &id)
        .unwrap();
    engine.delete_bucket("bucket").unwrap();
    assert!(matches!(
        engine.delete_bucket("bucket"),
        Err(StorageError::NoSuchBucket)
    ));
    assert!(matches!(
        engine.head_bucket("bucket"),
        Err(StorageError::NoSuchBucket)
    ));
}

#[test]
fn overwrite_preserves_pinned_original_until_reader_drops() {
    let dir = tempfile::tempdir().unwrap();
    let engine = StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap();
    engine.create_bucket("bucket", false).unwrap();
    put(&engine, "key", b"old");
    let old = engine.get_pinned("bucket", "key").unwrap().unwrap();
    let ObjectLocation::Blob { blob_id } = &old.meta.location else {
        panic!("expected blob")
    };
    let name = blob_id_hex(*blob_id);
    let old_blob_path = dir.path().join("objects").join(&name[..2]).join(&name);
    put(&engine, "key", b"new");
    let new = engine.get_pinned("bucket", "key").unwrap().unwrap();
    assert!(new.meta.generation > old.meta.generation);
    assert_eq!(engine.run_gc().unwrap().removed_files, 0);
    assert!(old_blob_path.exists());
    assert_eq!(
        &engine.read_slice_single_block(&old, 0, 3).unwrap()[..],
        b"old"
    );
    assert_eq!(
        &engine.read_slice_single_block(&new, 0, 3).unwrap()[..],
        b"new"
    );
    drop(old);
    assert_eq!(engine.run_gc().unwrap().removed_files, 1);
    assert!(!old_blob_path.exists());
}

struct RollbackOnce(std::sync::atomic::AtomicBool);
impl soko_storage::MultipartCommitHook for RollbackOnce {
    fn simulate_packed_commit_rollback(&self) -> bool {
        self.0.swap(false, std::sync::atomic::Ordering::SeqCst)
    }
}

#[test]
fn uncertain_rollback_reconciles_existing_and_new_segments() {
    use std::sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    };
    for existing in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let config = StorageConfig::new(dir.path().to_path_buf());
        let hook = Arc::new(RollbackOnce(AtomicBool::new(false)));
        let engine = StorageEngine::open_with_hooks(
            config.clone(),
            Arc::new(soko_storage::NativePlatformIo),
            hook.clone(),
        )
        .unwrap();
        engine.create_bucket("bucket", false).unwrap();
        let write = |key| {
            engine.put_packed(
                "bucket",
                key,
                b"data",
                "".into(),
                BTreeMap::new(),
                None,
                |_| Ok(()),
            )
        };
        if existing {
            write("old").unwrap();
        }
        let path = dir.path().join("segments/seg-00000001.dat");
        let original = if existing {
            Some(std::fs::read(&path).unwrap())
        } else {
            None
        };
        hook.0.store(true, Ordering::SeqCst);
        assert!(write("failed").is_err());
        if let Some(original) = original {
            assert_eq!(std::fs::read(&path).unwrap(), original);
        } else {
            assert!(!path.exists());
        }
        write("next").unwrap();
        drop(engine);
        StorageEngine::verify_offline(dir.path()).unwrap();
        let engine = StorageEngine::open(config).unwrap();
        assert!(engine.get_pinned("bucket", "next").unwrap().is_some());
    }
}

#[test]
fn empty_segment_compaction_waits_for_pinned_reader_without_replacement() {
    let dir = tempfile::tempdir().unwrap();
    let engine = StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap();
    engine.create_bucket("bucket", false).unwrap();
    engine
        .put_packed(
            "bucket",
            "key",
            b"data",
            "".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();
    let pinned = engine.get_pinned("bucket", "key").unwrap().unwrap();
    engine.delete_object("bucket", "key", |_| Ok(())).unwrap();
    let report = engine
        .run_compaction(
            &soko_storage::CompactOptions {
                force: true,
                seal_active: true,
                ..Default::default()
            },
            None,
        )
        .unwrap();
    assert_eq!((report.segments_retired, report.bytes_reclaimed), (1, 44));
    let path = dir.path().join("segments/seg-00000001.dat");
    assert!(path.exists());
    assert!(!dir.path().join("segments/seg-00000002.dat").exists());
    assert_eq!(
        &engine.read_slice_single_block(&pinned, 0, 4).unwrap()[..],
        b"data"
    );
    drop(pinned);
    engine.run_gc().unwrap();
    assert!(!path.exists());
    drop(engine);
    use redb::{ReadableDatabase, ReadableTableMetadata};
    let db = redb::Database::open(dir.path().join("metadata.db")).unwrap();
    let read = db.begin_read().unwrap();
    assert_eq!(
        read.open_table(soko_storage::meta::SEGMENTS)
            .unwrap()
            .len()
            .unwrap(),
        0
    );
}

#[test]
fn stale_derived_blob_refresh_keeps_source_identity() {
    let dir = tempfile::tempdir().unwrap();
    let engine = StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap();
    engine.create_bucket("source", false).unwrap();
    engine.create_bucket("bucket", false).unwrap();
    let mut source = soko_storage::DerivedSource {
        src_bucket: "source".into(),
        src_key: "key".into(),
        src_bucket_id: engine.head_bucket("source").unwrap().bucket_id,
        src_generation: 3,
    };
    let publish = |source: &soko_storage::DerivedSource| {
        let mut writer = engine.begin_blob_write(Some(4)).unwrap();
        writer.write_all(b"data").unwrap();
        engine.publish_blob_with_derived(
            "bucket",
            "derived",
            writer.finish().unwrap(),
            "".into(),
            BTreeMap::new(),
            Some(source.clone()),
            |_| Ok(()),
        )
    };
    publish(&source).unwrap();
    engine.delete_bucket("source").unwrap();
    source.src_key = "other".into();
    assert!(matches!(
        publish(&source),
        Err(StorageError::PreconditionFailed)
    ));
    source.src_key = "key".into();
    source.src_generation = 2;
    assert!(matches!(
        publish(&source),
        Err(StorageError::PreconditionFailed)
    ));
    engine.create_bucket("source", false).unwrap();
    source.src_bucket_id = engine.head_bucket("source").unwrap().bucket_id;
    publish(&source).unwrap();
}

struct TruncateFault(std::sync::atomic::AtomicBool);
impl soko_storage::PlatformIo for TruncateFault {
    fn ftruncate_file(&self, fd: std::os::fd::BorrowedFd<'_>, len: u64) -> std::io::Result<()> {
        if self.0.swap(false, std::sync::atomic::Ordering::SeqCst) {
            return Err(std::io::Error::other("injected truncate failure"));
        }
        soko_storage::NativePlatformIo.ftruncate_file(fd, len)
    }
    fn sync_file(
        &self,
        fd: std::os::fd::BorrowedFd<'_>,
        mode: soko_storage::SyncMode,
    ) -> std::io::Result<()> {
        soko_storage::NativePlatformIo.sync_file(fd, mode)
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

struct FailBeforeCommit(std::sync::atomic::AtomicBool);
impl soko_storage::MultipartCommitHook for FailBeforeCommit {
    fn before_packed_commit(&self) -> Result<(), StorageError> {
        if self.0.swap(false, std::sync::atomic::Ordering::SeqCst) {
            Err(StorageError::Metadata("injected precommit failure".into()))
        } else {
            Ok(())
        }
    }
}

#[test]
fn failed_precommit_truncation_fences_and_seals_old_segment() {
    use std::sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    };
    let dir = tempfile::tempdir().unwrap();
    let io = Arc::new(TruncateFault(AtomicBool::new(false)));
    let hook = Arc::new(FailBeforeCommit(AtomicBool::new(false)));
    let engine = StorageEngine::open_with_hooks(
        StorageConfig::new(dir.path().to_path_buf()),
        io.clone(),
        hook.clone(),
    )
    .unwrap();
    engine.create_bucket("bucket", false).unwrap();
    let write = |key| {
        engine.put_packed(
            "bucket",
            key,
            b"data",
            "".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
    };
    write("old").unwrap();
    io.0.store(true, Ordering::SeqCst);
    hook.0.store(true, Ordering::SeqCst);
    assert!(write("failed").is_err());
    write("next").unwrap();
    engine.delete_object("bucket", "old", |_| Ok(())).unwrap();
    let report = engine
        .run_compaction(&soko_storage::CompactOptions::default(), None)
        .unwrap();
    assert_eq!(report.segments_retired, 1);
    assert!(!dir.path().join("segments/seg-00000001.dat").exists());
    drop(engine);
    StorageEngine::verify_offline(dir.path()).unwrap();
}
