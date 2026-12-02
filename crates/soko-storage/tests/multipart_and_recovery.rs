use std::{
    collections::BTreeMap,
    io::{self, Write},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};

use soko_storage::{
    config::{MultipartPartInput, StorageConfig, StorageError},
    engine::{MultipartCommitHook, StorageEngine},
    platform::NativePlatformIo,
};

#[derive(Default)]
struct FaultHook {
    before_commit: AtomicBool,
    after_commit: AtomicBool,
    rollback: AtomicBool,
    reconcile: AtomicBool,
}

impl MultipartCommitHook for FaultHook {
    fn before_final_commit(&self, _upload_id: &str) -> Result<(), StorageError> {
        if self.before_commit.load(Ordering::SeqCst) {
            return Err(io::Error::other("injected precommit failure").into());
        }
        Ok(())
    }

    fn after_final_commit_uncertain(&self, _upload_id: &str) -> Result<(), StorageError> {
        if self.after_commit.swap(false, Ordering::SeqCst) {
            return Err(io::Error::other("injected uncertain commit").into());
        }
        Ok(())
    }
    fn on_rollback_write(&self, _upload_id: &str) -> Result<(), StorageError> {
        if self.rollback.load(Ordering::SeqCst) {
            return Err(io::Error::other("injected rollback failure").into());
        }
        Ok(())
    }
    fn on_reconcile_read(&self, _upload_id: &str) -> Result<(), StorageError> {
        if self.reconcile.load(Ordering::SeqCst) {
            return Err(io::Error::other("injected read failure").into());
        }
        Ok(())
    }
}

fn setup(hook: Arc<FaultHook>) -> (tempfile::TempDir, StorageEngine) {
    let dir = tempfile::tempdir().unwrap();
    let engine = StorageEngine::open_with_hooks(
        StorageConfig::new(dir.path().to_path_buf()),
        Arc::new(NativePlatformIo),
        hook,
    )
    .unwrap();
    engine.create_bucket("owner", false).unwrap();
    engine.create_bucket("other", false).unwrap();
    (dir, engine)
}

fn upload(engine: &StorageEngine) -> (String, MultipartPartInput) {
    let id = engine
        .create_multipart_upload("owner", "key", "text/plain".into(), BTreeMap::new())
        .unwrap();
    let part = engine
        .upload_part("owner", "key", &id, 1, b"original bytes")
        .unwrap();
    (
        id,
        MultipartPartInput {
            part_number: 1,
            etag: part.etag,
        },
    )
}

#[test]
fn wrong_bucket_or_key_cannot_mutate_or_complete_upload() {
    let (_dir, engine) = setup(Arc::new(FaultHook::default()));
    let (id, part) = upload(&engine);
    for (bucket, key) in [("other", "key"), ("owner", "wrong")] {
        assert!(matches!(
            engine.upload_part(bucket, key, &id, 1, b"changed"),
            Err(StorageError::NoSuchUpload)
        ));
        assert!(matches!(
            engine.complete_multipart_upload(bucket, key, &id, std::slice::from_ref(&part)),
            Err(StorageError::NoSuchUpload)
        ));
        assert!(matches!(
            engine.abort_multipart_upload(bucket, key, &id),
            Err(StorageError::NoSuchUpload)
        ));
    }
    engine
        .complete_multipart_upload("owner", "key", &id, &[part])
        .unwrap();
    let pinned = engine.get_pinned("owner", "key").unwrap().unwrap();
    assert_eq!(
        &engine.read_slice_single_block(&pinned, 0, 14).unwrap()[..],
        b"original bytes"
    );
}

fn blob_count(dir: &std::path::Path) -> usize {
    std::fs::read_dir(dir.join("objects"))
        .unwrap()
        .map(|shard| {
            std::fs::read_dir(shard.unwrap().path())
                .unwrap()
                .filter(|file| file.as_ref().unwrap().file_type().unwrap().is_file())
                .count()
        })
        .sum()
}

#[test]
fn precommit_failure_preserves_parts_for_retry() {
    for abort in [false, true] {
        let hook = Arc::new(FaultHook::default());
        let (dir, engine) = setup(Arc::clone(&hook));
        let mut writer = engine.begin_blob_write(Some(11)).unwrap();
        writer.write_all(b"prior value").unwrap();
        engine
            .publish_blob(
                "owner",
                "key",
                writer.finish().unwrap(),
                "text/plain".into(),
                BTreeMap::new(),
                |_| Ok(()),
            )
            .unwrap();
        assert_eq!(blob_count(dir.path()), 1);
        let (id, part) = upload(&engine);
        hook.before_commit.store(true, Ordering::SeqCst);
        assert!(
            engine
                .complete_multipart_upload("owner", "key", &id, std::slice::from_ref(&part))
                .is_err()
        );
        let pinned = engine.get_pinned("owner", "key").unwrap().unwrap();
        assert_eq!(
            &engine.read_slice_single_block(&pinned, 0, 11).unwrap()[..],
            b"prior value"
        );
        assert_eq!(blob_count(dir.path()), 1);
        engine
            .upload_part("owner", "key", &id, 2, b"additional")
            .unwrap();
        hook.before_commit.store(false, Ordering::SeqCst);
        if abort {
            engine.abort_multipart_upload("owner", "key", &id).unwrap();
            assert!(matches!(
                engine.complete_multipart_upload("owner", "key", &id, &[part]),
                Err(StorageError::NoSuchUpload)
            ));
            let pinned = engine.get_pinned("owner", "key").unwrap().unwrap();
            assert_eq!(
                &engine.read_slice_single_block(&pinned, 0, 11).unwrap()[..],
                b"prior value"
            );
        } else {
            engine
                .complete_multipart_upload("owner", "key", &id, &[part])
                .unwrap();
            let pinned = engine.get_pinned("owner", "key").unwrap().unwrap();
            assert_eq!(
                &engine.read_slice_single_block(&pinned, 0, 14).unwrap()[..],
                b"original bytes"
            );
        }
    }
}

#[test]
fn uncertain_commit_keeps_committed_blob_and_retry_is_idempotent() {
    let hook = Arc::new(FaultHook::default());
    let (_dir, engine) = setup(Arc::clone(&hook));
    let (id, part) = upload(&engine);
    hook.after_commit.store(true, Ordering::SeqCst);
    let reconciled = engine
        .complete_multipart_upload("owner", "key", &id, std::slice::from_ref(&part))
        .unwrap();
    assert!(!hook.after_commit.load(Ordering::SeqCst));
    let pinned = engine.get_pinned("owner", "key").unwrap().unwrap();
    assert_eq!(pinned.meta.etag, reconciled.etag);
    assert_eq!(
        &engine.read_slice_single_block(&pinned, 0, 14).unwrap()[..],
        b"original bytes"
    );
    let retried = engine
        .complete_multipart_upload("owner", "key", &id, &[part])
        .unwrap();
    assert_eq!(retried.etag, reconciled.etag);
}

#[test]
fn failed_rollback_can_be_retried_or_aborted() {
    for abort in [false, true] {
        let hook = Arc::new(FaultHook::default());
        let (_dir, engine) = setup(Arc::clone(&hook));
        let (id, part) = upload(&engine);
        hook.before_commit.store(true, Ordering::SeqCst);
        hook.rollback.store(true, Ordering::SeqCst);
        assert!(
            engine
                .complete_multipart_upload("owner", "key", &id, std::slice::from_ref(&part))
                .is_err()
        );
        hook.before_commit.store(false, Ordering::SeqCst);
        hook.rollback.store(false, Ordering::SeqCst);
        if abort {
            engine.abort_multipart_upload("owner", "key", &id).unwrap();
            assert!(
                engine
                    .complete_multipart_upload("owner", "key", &id, &[part])
                    .is_err()
            );
        } else {
            engine
                .complete_multipart_upload("owner", "key", &id, &[part])
                .unwrap();
            let pinned = engine.get_pinned("owner", "key").unwrap().unwrap();
            assert_eq!(
                &engine.read_slice_single_block(&pinned, 0, 14).unwrap()[..],
                b"original bytes"
            );
        }
    }
}

#[test]
fn failed_uncertain_reconciliation_never_unlinks_the_committed_blob() {
    let hook = Arc::new(FaultHook::default());
    let (_dir, engine) = setup(Arc::clone(&hook));
    let (id, part) = upload(&engine);
    hook.after_commit.store(true, Ordering::SeqCst);
    hook.reconcile.store(true, Ordering::SeqCst);
    assert!(
        engine
            .complete_multipart_upload("owner", "key", &id, std::slice::from_ref(&part))
            .is_err()
    );
    hook.reconcile.store(false, Ordering::SeqCst);
    engine
        .complete_multipart_upload("owner", "key", &id, &[part])
        .unwrap();
    let pinned = engine.get_pinned("owner", "key").unwrap().unwrap();
    assert_eq!(
        &engine.read_slice_single_block(&pinned, 0, 14).unwrap()[..],
        b"original bytes"
    );
}

#[test]
fn failed_reconciliation_repairs_index_without_completion_retry() {
    for overwrite in [false, true] {
        let hook = Arc::new(FaultHook::default());
        let (_dir, engine) = setup(Arc::clone(&hook));
        if overwrite {
            let mut writer = engine.begin_blob_write(Some(5)).unwrap();
            writer.write_all(b"prior").unwrap();
            engine
                .publish_blob(
                    "owner",
                    "key",
                    writer.finish().unwrap(),
                    "text/plain".into(),
                    BTreeMap::new(),
                    |_| Ok(()),
                )
                .unwrap();
        }
        let (id, part) = upload(&engine);
        hook.after_commit.store(true, Ordering::SeqCst);
        hook.reconcile.store(true, Ordering::SeqCst);
        assert!(
            engine
                .complete_multipart_upload("owner", "key", &id, &[part])
                .is_err()
        );
        hook.reconcile.store(false, Ordering::SeqCst);
        // Exercise GC and integrity before any read or retry repairs the index.
        let report = engine.run_gc().unwrap();
        if overwrite {
            assert_eq!(report.removed_files, 2);
        }
        assert_eq!(engine.verify_integrity().unwrap().checked_objects, 1);
        let pinned = engine.get_pinned("owner", "key").unwrap().unwrap();
        assert_eq!(
            &engine.read_slice_single_block(&pinned, 0, 14).unwrap()[..],
            b"original bytes"
        );
        assert!(matches!(
            engine.abort_multipart_upload("owner", "key", &id),
            Err(StorageError::NoSuchUpload)
        ));
        let mut writer = engine.begin_blob_write(Some(1)).unwrap();
        writer.write_all(b"x").unwrap();
        assert!(matches!(
            engine.publish_blob(
                "owner",
                "key",
                writer.finish().unwrap(),
                "text/plain".into(),
                BTreeMap::new(),
                |existing| if existing.is_some() {
                    Err(StorageError::PreconditionFailed)
                } else {
                    Ok(())
                }
            ),
            Err(StorageError::PreconditionFailed)
        ));
        assert!(engine.delete_object("owner", "key", |_| Ok(())).unwrap());
        assert!(engine.get_pinned("owner", "key").unwrap().is_none());
    }
}

#[test]
fn transaction_write_failure_rolls_back_and_cleans_assembly() {
    let hook = Arc::new(FaultHook::default());
    let (dir, engine) = setup(Arc::clone(&hook));
    let (id, part) = upload(&engine);
    drop(engine);
    let db = redb::Database::open(dir.path().join("metadata.db")).unwrap();
    let txn = db.begin_write().unwrap();
    {
        let mut seq = txn.open_table(soko_storage::meta::META_SEQ).unwrap();
        seq.insert("gc", u64::MAX).unwrap();
    }
    txn.commit().unwrap();
    drop(db);
    let engine = StorageEngine::open_with_hooks(
        StorageConfig::new(dir.path().to_path_buf()),
        Arc::new(NativePlatformIo),
        hook,
    )
    .unwrap();
    assert_eq!(blob_count(dir.path()), 0);
    assert!(
        engine
            .complete_multipart_upload("owner", "key", &id, &[part])
            .is_err()
    );
    assert_eq!(blob_count(dir.path()), 0);
    engine
        .upload_part("owner", "key", &id, 2, b"active")
        .unwrap();
}

#[test]
fn each_index_consumer_repairs_after_unreadable_reconciliation() {
    for first in ["get", "verify", "delete", "publish"] {
        let hook = Arc::new(FaultHook::default());
        let (_dir, engine) = setup(Arc::clone(&hook));
        let (id, part) = upload(&engine);
        hook.after_commit.store(true, Ordering::SeqCst);
        hook.reconcile.store(true, Ordering::SeqCst);
        assert!(
            engine
                .complete_multipart_upload("owner", "key", &id, &[part])
                .is_err()
        );
        hook.reconcile.store(false, Ordering::SeqCst);
        match first {
            "get" => {
                let pinned = engine.get_pinned("owner", "key").unwrap().unwrap();
                assert_eq!(
                    &engine.read_slice_single_block(&pinned, 0, 14).unwrap()[..],
                    b"original bytes"
                );
            }
            "verify" => assert_eq!(engine.verify_integrity().unwrap().checked_objects, 1),
            "delete" => assert!(engine.delete_object("owner", "key", |_| Ok(())).unwrap()),
            "publish" => {
                let mut writer = engine.begin_blob_write(Some(1)).unwrap();
                writer.write_all(b"x").unwrap();
                assert!(matches!(
                    engine.publish_blob(
                        "owner",
                        "key",
                        writer.finish().unwrap(),
                        "text/plain".into(),
                        BTreeMap::new(),
                        |existing| if existing.is_some() {
                            Err(StorageError::PreconditionFailed)
                        } else {
                            Ok(())
                        }
                    ),
                    Err(StorageError::PreconditionFailed)
                ));
            }
            _ => unreachable!(),
        }
    }
}
