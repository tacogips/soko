use redb::ReadableTable;
use soko_storage::{
    config::{MultipartPartInput, StorageConfig, StorageError},
    engine::StorageEngine,
    meta::{self, MultipartMeta, MultipartState},
};
use std::collections::BTreeMap;

fn interrupted_upload() -> (tempfile::TempDir, String, MultipartPartInput) {
    let temp = tempfile::tempdir().unwrap();
    let config = StorageConfig::new(temp.path().to_path_buf());
    let engine = StorageEngine::open(config).unwrap();
    engine.create_bucket("bucket", false).unwrap();
    let id = engine
        .create_multipart_upload("bucket", "key", "text/plain".into(), BTreeMap::new())
        .unwrap();
    let part = engine
        .upload_part("bucket", "key", &id, 1, b"durable part")
        .unwrap();
    let input = MultipartPartInput {
        part_number: 1,
        etag: part.etag,
    };
    drop(engine);
    let db = redb::Database::open(temp.path().join("metadata.db")).unwrap();
    let txn = db.begin_write().unwrap();
    {
        let mut table = txn.open_table(meta::MULTIPART).unwrap();
        let mut upload: MultipartMeta = {
            let entry = table.get(id.as_str()).unwrap().unwrap();
            meta::decode(entry.value()).unwrap()
        };
        upload.state = MultipartState::Completing;
        let bytes = meta::encode(&upload).unwrap();
        table.insert(id.as_str(), bytes.as_slice()).unwrap();
    }
    txn.commit().unwrap();
    drop(db);
    (temp, id, input)
}

#[test]
fn restart_recovers_completing_before_sweep_and_retry_succeeds() {
    let (temp, id, part) = interrupted_upload();
    let engine = StorageEngine::open(StorageConfig::new(temp.path().to_path_buf())).unwrap();
    engine
        .complete_multipart_upload("bucket", "key", &id, &[part])
        .unwrap();
    let pinned = engine.get_pinned("bucket", "key").unwrap().unwrap();
    assert_eq!(
        &engine.read_slice_single_block(&pinned, 0, 12).unwrap()[..],
        b"durable part"
    );
}

#[test]
fn restart_recovers_completing_and_allows_abort() {
    let (temp, id, part) = interrupted_upload();
    let engine = StorageEngine::open(StorageConfig::new(temp.path().to_path_buf())).unwrap();
    engine.abort_multipart_upload("bucket", "key", &id).unwrap();
    assert!(matches!(
        engine.complete_multipart_upload("bucket", "key", &id, &[part]),
        Err(StorageError::NoSuchUpload)
    ));
    assert!(engine.run_gc().unwrap().removed_files >= 1);
}

#[test]
fn crash_after_rename_preserves_recorded_parts_and_gc_reclaims_orphan() {
    let (temp, id, part) = interrupted_upload();
    let orphan = temp
        .path()
        .join("objects/00/00000000000000000000000000000000");
    std::fs::write(&orphan, b"uncommitted assembly").unwrap();
    let engine = StorageEngine::open(StorageConfig::new(temp.path().to_path_buf())).unwrap();
    engine
        .complete_multipart_upload("bucket", "key", &id, &[part])
        .unwrap();
    engine.run_gc().unwrap();
    assert!(!orphan.exists());
    let pinned = engine.get_pinned("bucket", "key").unwrap().unwrap();
    assert_eq!(
        &engine.read_slice_single_block(&pinned, 0, 12).unwrap()[..],
        b"durable part"
    );
}

#[test]
fn completed_upload_remains_idempotent_after_restart() {
    let temp = tempfile::tempdir().unwrap();
    let engine = StorageEngine::open(StorageConfig::new(temp.path().to_path_buf())).unwrap();
    engine.create_bucket("bucket", false).unwrap();
    let id = engine
        .create_multipart_upload("bucket", "key", "text/plain".into(), BTreeMap::new())
        .unwrap();
    let part = engine
        .upload_part("bucket", "key", &id, 1, b"durable part")
        .unwrap();
    let input = MultipartPartInput {
        part_number: 1,
        etag: part.etag,
    };
    let before = engine
        .complete_multipart_upload("bucket", "key", &id, std::slice::from_ref(&input))
        .unwrap();
    drop(engine);
    let engine = StorageEngine::open(StorageConfig::new(temp.path().to_path_buf())).unwrap();
    let after = engine
        .complete_multipart_upload("bucket", "key", &id, &[input])
        .unwrap();
    assert_eq!(before.etag, after.etag);
    let pinned = engine.get_pinned("bucket", "key").unwrap().unwrap();
    assert_eq!(
        &engine.read_slice_single_block(&pinned, 0, 12).unwrap()[..],
        b"durable part"
    );
}
