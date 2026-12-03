use soko_storage::{
    config::{ListObjectsOptions, StorageConfig, StorageError},
    engine::StorageEngine,
    meta::{ObjectLocation, blob_id_hex},
};
use std::{collections::BTreeMap, io::Write};

fn put(engine: &StorageEngine, key: &str, bytes: &[u8]) {
    let mut writer = engine.begin_blob_write(Some(bytes.len() as u64)).unwrap();
    writer.write_all(bytes).unwrap();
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
fn listing_honors_prefix_delimiter_start_after_and_continuation() {
    let dir = tempfile::tempdir().unwrap();
    let engine = StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap();
    engine.create_bucket("bucket", false).unwrap();
    for key in ["a/one", "a/two", "a/nested/three", "b/other"] {
        put(&engine, key, b"x");
    }
    let opts = ListObjectsOptions {
        prefix: "a/".into(),
        delimiter: Some("/".into()),
        ..Default::default()
    };
    let page = engine.list_objects_v2("bucket", &opts).unwrap();
    assert_eq!(page.common_prefixes, vec!["a/nested/"]);
    assert_eq!(
        page.objects
            .iter()
            .map(|(key, _)| key.as_str())
            .collect::<Vec<_>>(),
        vec!["a/one", "a/two"]
    );
    let opts = ListObjectsOptions {
        prefix: "a/".into(),
        start_after: Some("a/one".into()),
        max_keys: Some(1),
        ..Default::default()
    };
    let page = engine.list_objects_v2("bucket", &opts).unwrap();
    assert_eq!(page.objects.len(), 1);
    assert_eq!(page.objects[0].0, "a/two");
    let opts = ListObjectsOptions {
        prefix: "a/".into(),
        max_keys: Some(1),
        ..Default::default()
    };
    let first = engine.list_objects_v2("bucket", &opts).unwrap();
    let token = first
        .next_continuation_token
        .expect("one-key page has a continuation");
    let next = engine
        .list_objects_v2(
            "bucket",
            &ListObjectsOptions {
                continuation_token: Some(token),
                ..opts
            },
        )
        .unwrap();
    assert_ne!(first.objects[0].0, next.objects[0].0);
}

#[test]
fn filtered_listing_hides_prefixes_before_pagination() {
    let dir = tempfile::tempdir().unwrap();
    let engine = StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap();
    engine.create_bucket("bucket", false).unwrap();
    put(&engine, "a/hidden", b"xx");
    put(&engine, "b/visible", b"x");
    put(&engine, "c/visible", b"x");
    let opts = ListObjectsOptions {
        delimiter: Some("/".into()),
        max_keys: Some(1),
        ..Default::default()
    };
    let page = engine
        .list_objects_v2_filtered("bucket", &opts, |object, lookup| {
            assert!(lookup("bucket")?.is_some());
            Ok(object.size == 1)
        })
        .unwrap();
    assert_eq!(page.common_prefixes, vec!["b/"]);
    assert_eq!(page.next_continuation_token.as_deref(), Some("b/"));
}

#[test]
fn copied_object_survives_source_delete_and_verify_detects_missing_blob() {
    let dir = tempfile::tempdir().unwrap();
    let engine = StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap();
    engine.create_bucket("bucket", false).unwrap();
    put(&engine, "source", b"payload");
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
    engine.run_gc().unwrap();
    let copied = engine.get_pinned("bucket", "copy").unwrap().unwrap();
    assert_eq!(
        &engine.read_slice_single_block(&copied, 0, 7).unwrap()[..],
        b"payload"
    );
    let ObjectLocation::Blob { blob_id } = copied.meta.location else {
        panic!("phase 1 copy must use blob");
    };
    let blob_name = blob_id_hex(blob_id);
    std::fs::remove_file(
        dir.path()
            .join("objects")
            .join(&blob_name[..2])
            .join(blob_name),
    )
    .unwrap();
    assert!(matches!(
        engine.verify_integrity(),
        Err(StorageError::CorruptedObject)
    ));
}
