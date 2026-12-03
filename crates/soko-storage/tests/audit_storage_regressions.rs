use std::{collections::BTreeMap, io::Write};

use soko_storage::{BucketReadSnapshot, DerivedSource, StorageConfig, StorageEngine, StorageError};

#[test]
fn bucket_snapshot_returns_missing_and_instance_bound_object() {
    let dir = tempfile::tempdir().unwrap();
    let engine = StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap();
    assert!(matches!(
        engine.get_pinned_with_bucket("bucket", "key").unwrap(),
        BucketReadSnapshot::MissingBucket
    ));
    engine.create_bucket("bucket", true).unwrap();
    engine
        .put_packed(
            "bucket",
            "key",
            b"data",
            String::new(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();
    match engine.get_pinned_with_bucket("bucket", "key").unwrap() {
        BucketReadSnapshot::Present { bucket, object } => {
            assert!(bucket.public_read);
            assert_ne!(bucket.bucket_id, [0; 16]);
            assert_eq!(object.unwrap().meta.size, 4);
        }
        BucketReadSnapshot::MissingBucket => panic!("existing bucket missing"),
    }
}

#[test]
fn vacant_derivatives_reject_stale_and_zero_bucket_instances() {
    let dir = tempfile::tempdir().unwrap();
    let engine = StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap();
    engine.create_bucket("source", false).unwrap();
    engine.create_bucket("destination", false).unwrap();
    let old_src = engine.head_bucket("source").unwrap().bucket_id;
    let old_dst = engine.head_bucket("destination").unwrap().bucket_id;
    engine.delete_bucket("source").unwrap();
    engine.create_bucket("source", false).unwrap();
    engine.delete_bucket("destination").unwrap();
    engine.create_bucket("destination", false).unwrap();
    let src = engine.head_bucket("source").unwrap().bucket_id;
    let dst = engine.head_bucket("destination").unwrap().bucket_id;
    for (source_id, destination_id) in [
        (old_src, dst),
        ([0; 16], dst),
        (src, old_dst),
        (src, [0; 16]),
    ] {
        let source = DerivedSource {
            src_bucket: "source".into(),
            src_bucket_id: source_id,
            src_key: "key".into(),
            src_generation: 1,
        };
        assert!(matches!(
            engine.put_packed_for_destination_instance(
                "destination",
                "packed",
                b"data",
                String::new(),
                BTreeMap::new(),
                source.clone(),
                destination_id,
                |_| Ok(())
            ),
            Err(StorageError::PreconditionFailed)
        ));
        let mut writer = engine.begin_blob_write(Some(4)).unwrap();
        writer.write_all(b"data").unwrap();
        let staged = writer.finish().unwrap();
        let path = dir
            .path()
            .join("objects")
            .join(format!("{:02x}", staged.blob_id[0]))
            .join(hex::encode(staged.blob_id));
        assert!(path.exists());
        assert!(matches!(
            engine.publish_blob_for_destination_instance(
                "destination",
                "blob",
                staged,
                String::new(),
                BTreeMap::new(),
                source,
                destination_id,
                |_| Ok(())
            ),
            Err(StorageError::PreconditionFailed)
        ));
        assert!(!path.exists());
        assert!(
            engine
                .get_pinned("destination", "packed")
                .unwrap()
                .is_none()
        );
        assert!(engine.get_pinned("destination", "blob").unwrap().is_none());
    }
}

#[test]
fn snapshots_do_not_mix_recreated_bucket_instances() {
    use std::sync::{
        Arc, Barrier,
        atomic::{AtomicBool, Ordering},
        mpsc,
    };
    struct WriterDone(Arc<AtomicBool>);
    impl Drop for WriterDone {
        fn drop(&mut self) {
            self.0.store(true, Ordering::Release);
        }
    }
    let dir = tempfile::tempdir().unwrap();
    let engine =
        Arc::new(StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap());
    let ready = Arc::new(Barrier::new(2));
    let writer_done = Arc::new(AtomicBool::new(false));
    let (observed_tx, observed_rx) = mpsc::channel();
    let worker = Arc::clone(&engine);
    let sync = Arc::clone(&ready);
    let done = Arc::clone(&writer_done);
    let thread = std::thread::spawn(move || {
        let _done = WriterDone(done);
        sync.wait();
        for iteration in 0..40 {
            let public = iteration % 2 == 0;
            worker.create_bucket("changing", public).unwrap();
            let data: &[u8] = if public { b"p" } else { b"xx" };
            worker
                .put_packed(
                    "changing",
                    "key",
                    data,
                    String::new(),
                    BTreeMap::new(),
                    None,
                    |_| Ok(()),
                )
                .unwrap();
            if iteration < 2 {
                assert_eq!(observed_rx.recv().unwrap(), public);
            }
            worker.delete_object("changing", "key", |_| Ok(())).unwrap();
            worker.delete_bucket("changing").unwrap();
        }
    });
    ready.wait();
    let (mut observed_public, mut observed_private) = (0, 0);
    while !writer_done.load(Ordering::Acquire) {
        match engine.get_pinned_with_bucket("changing", "key") {
            Ok(BucketReadSnapshot::Present {
                bucket,
                object: Some(object),
            }) => {
                assert_eq!(bucket.public_read, object.meta.size == 1);
                let count = if bucket.public_read {
                    &mut observed_public
                } else {
                    &mut observed_private
                };
                *count += 1;
                if *count == 1 {
                    observed_tx.send(bucket.public_read).unwrap();
                }
            }
            Ok(_) | Err(StorageError::BucketInstanceChanged) => {}
            Err(error) => panic!("unexpected snapshot error: {error}"),
        }
    }
    thread.join().unwrap();
    assert!(observed_public > 0 && observed_private > 0);
}

#[derive(Default)]
struct AuditIo {
    interrupt_write: std::sync::atomic::AtomicBool,
    interrupt_read: std::sync::atomic::AtomicBool,
    interrupt_copy: std::sync::atomic::AtomicBool,
    fail_segment_open: std::sync::atomic::AtomicBool,
    cold_write: std::sync::atomic::AtomicBool,
    copy_calls: std::sync::atomic::AtomicUsize,
    allocation_size: std::sync::atomic::AtomicU64,
    pause: std::sync::Mutex<
        Option<(
            std::sync::mpsc::SyncSender<()>,
            std::sync::mpsc::Receiver<()>,
        )>,
    >,
}
impl soko_storage::PlatformIo for AuditIo {
    fn preallocate(&self, _: std::os::fd::BorrowedFd<'_>, len: u64) -> std::io::Result<()> {
        self.allocation_size
            .store(len, std::sync::atomic::Ordering::SeqCst);
        Ok(())
    }
    fn openat_segment_rw(
        &self,
        dir: std::os::fd::BorrowedFd<'_>,
        name: &str,
        create: bool,
        cold: bool,
    ) -> std::io::Result<std::os::fd::OwnedFd> {
        let result = soko_storage::NativePlatformIo.openat_segment_rw(dir, name, create, cold);
        if cold {
            self.cold_write
                .store(true, std::sync::atomic::Ordering::SeqCst);
        }
        result
    }
    fn pwrite_all(
        &self,
        fd: std::os::fd::BorrowedFd<'_>,
        buf: &[u8],
        offset: u64,
    ) -> std::io::Result<()> {
        if self
            .interrupt_write
            .swap(false, std::sync::atomic::Ordering::SeqCst)
        {
            return Err(std::io::ErrorKind::Interrupted.into());
        }
        soko_storage::NativePlatformIo.pwrite_all(fd, buf, offset)
    }
    fn sync_file(
        &self,
        fd: std::os::fd::BorrowedFd<'_>,
        mode: soko_storage::SyncMode,
    ) -> std::io::Result<()> {
        soko_storage::NativePlatformIo.sync_file(fd, mode)?;
        if self
            .cold_write
            .swap(false, std::sync::atomic::Ordering::SeqCst)
            && let Some((ready, resume)) = self.pause.lock().unwrap().take()
        {
            ready.send(()).unwrap();
            resume.recv().unwrap();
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
        if self
            .interrupt_read
            .swap(false, std::sync::atomic::Ordering::SeqCst)
        {
            return Err(std::io::ErrorKind::Interrupted.into());
        }
        soko_storage::NativePlatformIo.pread(fd, buf, offset)
    }
    fn openat_read(
        &self,
        dir: std::os::fd::BorrowedFd<'_>,
        name: &str,
    ) -> std::io::Result<std::os::fd::OwnedFd> {
        if name.starts_with("seg-")
            && self
                .fail_segment_open
                .load(std::sync::atomic::Ordering::SeqCst)
        {
            return Err(std::io::Error::from_raw_os_error(5));
        }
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
    fn post_sync_cold_hint(&self, _: std::os::fd::BorrowedFd<'_>) -> std::io::Result<()> {
        Err(std::io::Error::other("injected advisory failure"))
    }
    fn copy_file_seam(
        &self,
        src: std::os::fd::BorrowedFd<'_>,
        dst: std::os::fd::BorrowedFd<'_>,
        len: u64,
    ) -> std::io::Result<u64> {
        self.copy_calls
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        if self
            .interrupt_copy
            .swap(false, std::sync::atomic::Ordering::SeqCst)
        {
            return Err(std::io::ErrorKind::Interrupted.into());
        }
        soko_storage::NativePlatformIo.copy_file_seam(src, dst, len)
    }
}

#[test]
fn multipart_assembly_copies_and_preallocates_with_advisory_failure() {
    use std::sync::{Arc, atomic::Ordering};
    let dir = tempfile::tempdir().unwrap();
    let io = Arc::new(AuditIo::default());
    let mut config = StorageConfig::new(dir.path().to_path_buf());
    config.cold_write_threshold = 1;
    let engine = StorageEngine::open_with_platform(config, io.clone()).unwrap();
    engine.create_bucket("bucket", false).unwrap();
    let upload = engine
        .create_multipart_upload("bucket", "key", String::new(), BTreeMap::new())
        .unwrap();
    let part = engine
        .upload_part("bucket", "key", &upload, 1, b"contents")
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
    assert_eq!(io.allocation_size.load(Ordering::SeqCst), 8);
    assert_eq!(io.copy_calls.load(Ordering::SeqCst), 1);
    let pinned = engine.get_pinned("bucket", "key").unwrap().unwrap();
    assert_eq!(
        &engine.read_slice_single_block(&pinned, 0, 8).unwrap()[..],
        b"contents"
    );
}

#[test]
fn compaction_preserves_source_open_io_error() {
    use std::sync::{Arc, atomic::Ordering};
    let dir = tempfile::tempdir().unwrap();
    let io = Arc::new(AuditIo::default());
    let engine =
        StorageEngine::open_with_platform(StorageConfig::new(dir.path().to_path_buf()), io.clone())
            .unwrap();
    engine.create_bucket("bucket", false).unwrap();
    engine
        .put_packed(
            "bucket",
            "dead",
            b"dead",
            String::new(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();
    engine.delete_object("bucket", "dead", |_| Ok(())).unwrap();
    engine
        .put_packed(
            "bucket",
            "key",
            b"live",
            String::new(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();
    io.fail_segment_open.store(true, Ordering::SeqCst);
    let opts = soko_storage::CompactOptions {
        force: true,
        seal_active: true,
        ..Default::default()
    };
    assert!(
        matches!(engine.run_compaction(&opts, None), Err(StorageError::Io(error)) if error.raw_os_error() == Some(5))
    );
}

#[test]
fn compaction_unlinks_replacement_when_all_candidates_deleted() {
    use std::sync::{Arc, mpsc};
    let dir = tempfile::tempdir().unwrap();
    let io = Arc::new(AuditIo::default());
    let (ready_tx, ready_rx) = mpsc::sync_channel(1);
    let (resume_tx, resume_rx) = mpsc::channel();
    *io.pause.lock().unwrap() = Some((ready_tx, resume_rx));
    let engine = Arc::new(
        StorageEngine::open_with_platform(StorageConfig::new(dir.path().to_path_buf()), io)
            .unwrap(),
    );
    engine.create_bucket("bucket", false).unwrap();
    engine
        .put_packed(
            "bucket",
            "dead",
            b"dead",
            String::new(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();
    engine.delete_object("bucket", "dead", |_| Ok(())).unwrap();
    engine
        .put_packed(
            "bucket",
            "key",
            b"live",
            String::new(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();
    let old = engine.get_pinned("bucket", "key").unwrap().unwrap();
    let worker = Arc::clone(&engine);
    let task = std::thread::spawn(move || {
        worker.run_compaction(
            &soko_storage::CompactOptions {
                force: true,
                seal_active: true,
                ..Default::default()
            },
            None,
        )
    });
    ready_rx
        .recv_timeout(std::time::Duration::from_secs(10))
        .unwrap();
    engine.delete_object("bucket", "key", |_| Ok(())).unwrap();
    resume_tx.send(()).unwrap();
    let report = task.join().unwrap().unwrap();
    assert_eq!(report.objects_relocated, 0);
    assert_eq!(report.bytes_reclaimed, 88);
    assert!(!dir.path().join("segments/seg-00000002.dat").exists());
    assert!(dir.path().join("segments/seg-00000001.dat").exists());
    drop(old);
}

#[test]
fn interrupted_packed_io_and_multipart_copy_are_retried() {
    use std::sync::{Arc, atomic::Ordering};
    let dir = tempfile::tempdir().unwrap();
    let io = Arc::new(AuditIo::default());
    let engine =
        StorageEngine::open_with_platform(StorageConfig::new(dir.path().to_path_buf()), io.clone())
            .unwrap();
    engine.create_bucket("bucket", false).unwrap();
    io.interrupt_write.store(true, Ordering::SeqCst);
    engine
        .put_packed(
            "bucket",
            "packed",
            b"data",
            String::new(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();
    assert!(!io.interrupt_write.load(Ordering::SeqCst));
    let pinned = engine.get_pinned("bucket", "packed").unwrap().unwrap();
    io.interrupt_read.store(true, Ordering::SeqCst);
    assert_eq!(
        &engine.read_slice_single_block(&pinned, 0, 4).unwrap()[..],
        b"data"
    );
    assert!(!io.interrupt_read.load(Ordering::SeqCst));
    let upload = engine
        .create_multipart_upload("bucket", "upload", String::new(), BTreeMap::new())
        .unwrap();
    let part = engine
        .upload_part("bucket", "upload", &upload, 1, b"contents")
        .unwrap();
    io.interrupt_copy.store(true, Ordering::SeqCst);
    engine
        .complete_multipart_upload(
            "bucket",
            "upload",
            &upload,
            &[soko_storage::MultipartPartInput {
                part_number: 1,
                etag: part.etag,
            }],
        )
        .unwrap();
    assert!(!io.interrupt_copy.load(Ordering::SeqCst));
    assert_eq!(io.copy_calls.load(Ordering::SeqCst), 2);
    let pinned = engine.get_pinned("bucket", "upload").unwrap().unwrap();
    assert_eq!(
        &engine.read_slice_single_block(&pinned, 0, 8).unwrap()[..],
        b"contents"
    );
}

#[test]
fn filtered_prefix_listing_isolated_and_paginates_after_grouping() {
    use soko_storage::config::ListObjectsOptions;
    let dir = tempfile::tempdir().unwrap();
    let engine = StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap();
    for bucket in ["aaa", "bucket", "zzz"] {
        engine.create_bucket(bucket, false).unwrap();
    }
    for (bucket, key, payload) in [
        ("aaa", "p/other", &b"x"[..]),
        ("bucket", "outside", &b"x"[..]),
        ("bucket", "p/a-hidden/item", &b"xx"[..]),
        ("bucket", "p/b-group/item", &b"x"[..]),
        ("bucket", "p/c-object", &b"x"[..]),
        ("bucket", "p/d-object", &b"x"[..]),
        ("zzz", "p/other", &b"x"[..]),
    ] {
        engine
            .put_packed(
                bucket,
                key,
                payload,
                String::new(),
                BTreeMap::new(),
                None,
                |_| Ok(()),
            )
            .unwrap();
    }
    let opts = ListObjectsOptions {
        prefix: "p/".into(),
        delimiter: Some("/".into()),
        max_keys: Some(1),
        ..Default::default()
    };
    let mut seen = 0;
    let first = engine
        .list_objects_v2_filtered("bucket", &opts, |object, lookup| {
            seen += 1;
            assert!(lookup("bucket")?.is_some());
            Ok(object.size == 1)
        })
        .unwrap();
    assert_eq!(seen, 4);
    assert_eq!(first.common_prefixes, vec!["p/b-group/"]);
    assert_eq!(first.next_continuation_token.as_deref(), Some("p/b-group/"));
    let second = engine
        .list_objects_v2_filtered(
            "bucket",
            &ListObjectsOptions {
                continuation_token: first.next_continuation_token,
                start_after: Some("p/d-object".into()),
                ..opts.clone()
            },
            |object, _| Ok(object.size == 1),
        )
        .unwrap();
    assert_eq!(second.objects[0].0, "p/c-object");
    assert_eq!(
        second.next_continuation_token.as_deref(),
        Some("p/c-object")
    );
    let after = engine
        .list_objects_v2_filtered(
            "bucket",
            &ListObjectsOptions {
                start_after: Some("p/c-object".into()),
                ..opts
            },
            |object, _| Ok(object.size == 1),
        )
        .unwrap();
    assert_eq!(after.objects[0].0, "p/d-object");
    assert!(after.next_continuation_token.is_none());
}
