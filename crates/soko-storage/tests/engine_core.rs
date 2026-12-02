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
fn packed_writes_are_rejected_at_startup() {
    let dir = tempfile::tempdir().unwrap();
    let mut config = StorageConfig::new(dir.path().to_path_buf());
    config.packed_threshold_bytes = 1;
    assert!(matches!(
        StorageEngine::open(config),
        Err(StorageError::UnsupportedPhase1(_))
    ));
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
