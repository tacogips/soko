use soko_storage::{
    BucketMeta, NativePlatformIo, ObjectLocation, ObjectMeta, PlatformIo, SegmentState,
    meta::{self, SegmentMeta},
};
use std::{
    collections::BTreeMap,
    fs::{self, File},
    os::fd::AsFd,
};

fn legacy<T: serde::Serialize, U: serde::de::DeserializeOwned>(value: &T, field: &str) -> U {
    let bytes = meta::encode(value).unwrap();
    let mut v: ciborium::value::Value = ciborium::from_reader(bytes.as_slice()).unwrap();
    let ciborium::value::Value::Map(ref mut entries) = v else {
        panic!("expected map")
    };
    entries.retain(|(key, _)| key.as_text() != Some(field));
    let mut encoded = Vec::new();
    ciborium::into_writer(&v, &mut encoded).unwrap();
    meta::decode(&encoded).unwrap()
}

#[test]
fn legacy_metadata_defaults_and_bucket_ids() {
    let bucket = BucketMeta {
        created_at: 1,
        public_read: false,
        bucket_id: [1; 16],
    };
    let decoded: BucketMeta = legacy(&bucket, "bucket_id");
    assert_eq!(decoded.bucket_id, [0; 16]);
    let segment = SegmentMeta {
        committed_len: 0,
        live_bytes: 0,
        state: SegmentState::Retired,
    };
    let decoded: SegmentMeta = legacy(&segment, "state");
    assert_eq!(decoded.state, SegmentState::Active);
    let object = ObjectMeta {
        generation: 1,
        location: ObjectLocation::Blob { blob_id: [1; 16] },
        size: 0,
        etag: String::new(),
        last_modified: 0,
        content_type: String::new(),
        user_meta: BTreeMap::new(),
        derived_source: None,
    };
    let decoded: ObjectMeta = legacy(&object, "derived_source");
    assert_eq!(decoded.derived_source, None);
    let a = meta::new_bucket_id().unwrap();
    let b = meta::new_bucket_id().unwrap();
    assert_ne!(a, [0; 16]);
    assert_ne!(a, b);
}

#[test]
fn platform_primitives_preserve_lengths_and_copy_is_independent() {
    let temp = tempfile::tempdir().unwrap();
    let dir = File::open(temp.path()).unwrap();
    let io = NativePlatformIo;
    let fd = io
        .openat_segment_rw(dir.as_fd(), "segment", true, false)
        .unwrap();
    io.preallocate(fd.as_fd(), 65_536).unwrap();
    assert_eq!(fs::metadata(temp.path().join("segment")).unwrap().len(), 0);
    io.pwrite_all(fd.as_fd(), b"abc", 2).unwrap();
    io.ftruncate_file(fd.as_fd(), 4).unwrap();
    assert_eq!(fs::read(temp.path().join("segment")).unwrap(), b"\0\0ab");
    fs::write(temp.path().join("source"), b"source content").unwrap();
    assert!(
        io.clone_file_into_tmp(dir.as_fd(), "source", dir.as_fd(), "copy")
            .unwrap()
    );
    assert_eq!(
        fs::read(temp.path().join("copy")).unwrap(),
        b"source content"
    );
    fs::write(temp.path().join("copy"), b"changed").unwrap();
    assert_eq!(
        fs::read(temp.path().join("source")).unwrap(),
        b"source content"
    );
    io.openat_read_nocache(dir.as_fd(), "source").unwrap();
}
