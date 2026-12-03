use soko_storage::{
    CompactOptions, NativePlatformIo, ObjectLocation, ObjectMeta, PlatformIo, SegmentState,
    StorageError, SyncMode,
    compaction::{is_segment_eligible, stream_copy_packed_record},
    meta::SegmentMeta,
    packed::*,
};
use std::{collections::BTreeMap, os::fd::AsFd};

fn meta(offset: u64, len: u64) -> ObjectMeta {
    ObjectMeta {
        generation: 7,
        location: ObjectLocation::Packed {
            segment_id: 1,
            offset,
            length: len,
        },
        size: len,
        etag: String::new(),
        last_modified: 0,
        content_type: String::new(),
        user_meta: BTreeMap::new(),
        derived_source: None,
    }
}
fn corrupted(r: Result<(), StorageError>) {
    assert!(matches!(r, Err(StorageError::CorruptedObject)));
}
#[test]
fn header_roundtrip_and_naming() {
    for payload in [b"hello".as_slice(), b"".as_slice()] {
        let (bytes, h) = encode_record_header(7, "bucket", "key", payload);
        assert_eq!(bytes.len(), 40);
        assert_eq!(&bytes[..4], b"SKP1");
        assert_eq!(&bytes[8..16], &7_u64.to_le_bytes());
        assert_eq!(&bytes[24..32], &(payload.len() as u64).to_le_bytes());
        assert_eq!(decode_record_header(&bytes).unwrap(), h);
    }
    assert_eq!(segment_file_name(1), "seg-00000001.dat");
    assert_eq!(parse_segment_file_name("seg-00000001.dat"), Some(1));
    for name in [
        "seg-1.dat",
        "seg-00000001.tmp",
        "other.dat",
        "seg-0000000a.dat",
    ] {
        assert_eq!(parse_segment_file_name(name), None);
    }
    assert!(use_packed_storage(1024, 0));
    assert!(!use_packed_storage(0, 0));
    assert!(!use_packed_storage(1, 1));
    assert_eq!(record_footprint(0).unwrap(), 40);
    assert!(record_footprint(u64::MAX).is_err());
    assert!(!should_rotate_segment(0, 100, 10));
    assert!(should_rotate_segment(1, 10, 10));
}
#[test]
fn invalid_headers_and_record_validation() {
    let io = NativePlatformIo;
    let file = tempfile::tempfile().unwrap();
    let payload = b"hello";
    let (header, _) = encode_record_header(7, "b", "k", payload);
    for index in [0, 4, 8, 36] {
        let mut bad = header;
        bad[index] ^= 1;
        assert!(matches!(
            decode_record_header(&bad),
            Err(StorageError::CorruptedObject)
        ));
    }
    let mut bad_flags = header;
    bad_flags[4] = 1;
    let crc = crc32c::crc32c(&bad_flags[..36]);
    bad_flags[36..].copy_from_slice(&crc.to_le_bytes());
    assert!(matches!(
        decode_record_header(&bad_flags),
        Err(StorageError::CorruptedObject)
    ));
    write_and_sync_packed_record(&io, file.as_fd(), 0, &header, payload, SyncMode::Relaxed)
        .unwrap();
    let good = meta(40, 5);
    verify_packed_record(&io, file.as_fd(), 45, "b", "k", &good).unwrap();
    corrupted(verify_packed_record(
        &io,
        file.as_fd(),
        45,
        "b",
        "wrong",
        &good,
    ));
    let mut wrong = good.clone();
    wrong.generation += 1;
    corrupted(verify_packed_record(
        &io,
        file.as_fd(),
        45,
        "b",
        "k",
        &wrong,
    ));
    wrong = good.clone();
    wrong.size += 1;
    corrupted(verify_packed_record(
        &io,
        file.as_fd(),
        45,
        "b",
        "k",
        &wrong,
    ));
    corrupted(verify_packed_record(&io, file.as_fd(), 44, "b", "k", &good));
    corrupted(verify_packed_record(
        &io,
        file.as_fd(),
        45,
        "b",
        "k",
        &meta(39, 5),
    ));
    corrupted(verify_packed_record(
        &io,
        file.as_fd(),
        u64::MAX,
        "b",
        "k",
        &meta(u64::MAX, 5),
    ));
    io.pwrite_all(file.as_fd(), b"X", 40).unwrap();
    corrupted(verify_packed_record(&io, file.as_fd(), 45, "b", "k", &good));
    rollback_uncommitted_tail(&io, file.as_fd(), 0, SyncMode::Relaxed).unwrap();
    assert_eq!(file.metadata().unwrap().len(), 0);
}
#[test]
fn eligibility_checks() {
    let mut seg = SegmentMeta {
        committed_len: 100,
        live_bytes: 75,
        state: SegmentState::Sealed,
    };
    let mut opts = CompactOptions::default();
    for ratio in [0.0, -0.1, 1.1, f64::NAN] {
        opts.min_dead_ratio = ratio;
        assert!(matches!(
            is_segment_eligible(&seg, &opts),
            Err(StorageError::InvalidArgument(_))
        ));
    }
    opts.min_dead_ratio = 0.5;
    assert!(!is_segment_eligible(&seg, &opts).unwrap());
    opts.force = true;
    assert!(is_segment_eligible(&seg, &opts).unwrap());
    seg.state = SegmentState::Retired;
    assert!(!is_segment_eligible(&seg, &opts).unwrap());
    seg.state = SegmentState::Active;
    opts.force = false;
    opts.min_dead_ratio = 0.2;
    assert!(!is_segment_eligible(&seg, &opts).unwrap());
    opts.seal_active = true;
    assert!(is_segment_eligible(&seg, &opts).unwrap());
    seg.live_bytes = 100;
    assert!(!is_segment_eligible(&seg, &opts).unwrap());
}
#[test]
fn streaming_copy_and_corruption() {
    let io = NativePlatformIo;
    for payload in [vec![], vec![42; 150_000]] {
        let src = tempfile::tempfile().unwrap();
        let dst = tempfile::tempfile().unwrap();
        let (h, _) = encode_record_header(7, "b", "k", &payload);
        write_and_sync_packed_record(&io, src.as_fd(), 0, &h, &payload, SyncMode::Relaxed).unwrap();
        let original = meta(40, payload.len() as u64);
        let offset = stream_copy_packed_record(
            &io,
            src.as_fd(),
            40 + payload.len() as u64,
            dst.as_fd(),
            10,
            "b",
            "k",
            &original,
        )
        .unwrap();
        assert_eq!(offset, 50);
        let mut copied = original.clone();
        copied.location = ObjectLocation::Packed {
            segment_id: 2,
            offset,
            length: payload.len() as u64,
        };
        verify_packed_record(
            &io,
            dst.as_fd(),
            offset + payload.len() as u64,
            "b",
            "k",
            &copied,
        )
        .unwrap();
        assert!(
            stream_copy_packed_record(
                &io,
                src.as_fd(),
                40 + payload.len() as u64,
                dst.as_fd(),
                u64::MAX,
                "b",
                "k",
                &original
            )
            .is_err()
        );
        if !payload.is_empty() {
            io.pwrite_all(src.as_fd(), b"X", 40).unwrap();
            assert!(matches!(
                stream_copy_packed_record(
                    &io,
                    src.as_fd(),
                    40 + payload.len() as u64,
                    dst.as_fd(),
                    0,
                    "b",
                    "k",
                    &original
                ),
                Err(StorageError::CorruptedObject)
            ));
        }
    }
}
