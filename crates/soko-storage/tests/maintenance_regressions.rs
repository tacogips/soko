use soko_storage::{
    config::{StorageConfig, StorageError},
    engine::StorageEngine,
    fd::BufferPool,
    meta::{self, SegmentMeta},
};
use std::{collections::BTreeMap, io::Write, sync::mpsc, thread, time::Duration};

#[test]
fn buffer_pool_holds_capacity_until_owner_drops() {
    let pool = BufferPool::new(1, 64);
    let mut first = pool.acquire().unwrap();
    first.extend_from_slice(b"stale data");
    let other = pool.clone();
    let (tx, rx) = mpsc::channel();
    let thread = thread::spawn(move || {
        tx.send(()).unwrap();
        let second = other.acquire().unwrap();
        assert!(second.is_empty());
        assert!(second.capacity() >= 64);
        tx.send(()).unwrap();
    });
    rx.recv_timeout(Duration::from_secs(5)).unwrap();
    assert!(rx.recv_timeout(Duration::from_millis(100)).is_err());
    drop(first);
    rx.recv_timeout(Duration::from_secs(5)).unwrap();
    thread.join().unwrap();
}

#[test]
fn gc_cannot_remove_renamed_blob_awaiting_publication() {
    let temp = tempfile::tempdir().unwrap();
    let engine = StorageEngine::open(StorageConfig::new(temp.path().to_path_buf())).unwrap();
    engine.create_bucket("bucket", false).unwrap();
    let mut writer = engine.begin_blob_write(Some(7)).unwrap();
    writer.write_all(b"payload").unwrap();
    let staged = writer.finish().unwrap();
    engine.run_gc().unwrap();
    engine
        .publish_blob(
            "bucket",
            "key",
            staged,
            "text/plain".into(),
            BTreeMap::new(),
            |_| Ok(()),
        )
        .unwrap();
    let pinned = engine.get_pinned("bucket", "key").unwrap().unwrap();
    assert_eq!(
        &engine.read_slice_single_block(&pinned, 0, 7).unwrap()[..],
        b"payload"
    );
}

fn make_segment(committed_len: u64, bytes: &[u8]) -> tempfile::TempDir {
    let temp = tempfile::tempdir().unwrap();
    let engine = StorageEngine::open(StorageConfig::new(temp.path().to_path_buf())).unwrap();
    drop(engine);
    std::fs::write(temp.path().join("segments/seg-00000001.dat"), bytes).unwrap();
    let db = redb::Database::open(temp.path().join("metadata.db")).unwrap();
    let txn = db.begin_write().unwrap();
    {
        let mut table = txn.open_table(meta::SEGMENTS).unwrap();
        let bytes = meta::encode(&SegmentMeta {
            state: soko_storage::SegmentState::Active,
            committed_len,
            live_bytes: 0,
        })
        .unwrap();
        table.insert(1, bytes.as_slice()).unwrap();
    }
    txn.commit().unwrap();
    drop(db);
    temp
}

#[test]
fn startup_truncates_uncommitted_segment_tail() {
    let temp = make_segment(3, b"abcdef");
    let _engine = StorageEngine::open(StorageConfig::new(temp.path().to_path_buf())).unwrap();
    assert_eq!(
        std::fs::read(temp.path().join("segments/seg-00000001.dat")).unwrap(),
        b"abc"
    );
}

#[test]
fn startup_rejects_segment_shorter_than_committed_length() {
    let temp = make_segment(4, b"abc");
    assert!(matches!(
        StorageEngine::open(StorageConfig::new(temp.path().to_path_buf())),
        Err(StorageError::CorruptedObject)
    ));
}
