use std::{collections::BTreeMap, sync::Arc};

use soko_storage::{
    config::StorageError,
    fd::FdBudget,
    io_ops::{ReadDispatch, choose_read_dispatch},
    lease::{FileKey, LeaseTable},
    meta::{ObjectLocation, ObjectMeta, blob_id_hex, decode, encode},
};

#[test]
fn read_dispatch_obeys_threshold_and_empty_boundaries() {
    assert_eq!(choose_read_dispatch(262_144, 0), ReadDispatch::Empty);
    assert_eq!(
        choose_read_dispatch(262_144, 262_144),
        ReadDispatch::SingleBlock(262_144)
    );
    assert_eq!(
        choose_read_dispatch(262_144, 262_145),
        ReadDispatch::Streamed(262_145)
    );
    assert_eq!(choose_read_dispatch(0, 1), ReadDispatch::Streamed(1));
}

#[test]
fn fd_budget_clamps_cache_and_rejects_insufficient_limits() {
    let budget = FdBudget::calculate(400, 100, 10, 100).unwrap();
    assert_eq!(budget.fd_cache_size, 32);
    assert_eq!(budget.max_concurrent_reads, 10);
    assert!(matches!(
        FdBudget::calculate(367, 0, 10, 100),
        Err(StorageError::InsufficientFdLimit)
    ));
    assert!(matches!(
        FdBudget::calculate(1000, 0, 0, 100),
        Err(StorageError::InsufficientFdLimit)
    ));
}

#[test]
fn leased_location_cannot_be_reclaimed_until_all_readers_drop() {
    let id = [42; 16];
    let meta = Arc::new(ObjectMeta {
        derived_source: None,
        generation: 1,
        location: ObjectLocation::Blob { blob_id: id },
        size: 3,
        etag: "\"etag\"".into(),
        last_modified: 0,
        content_type: "application/octet-stream".into(),
        user_meta: BTreeMap::new(),
    });
    let leases = LeaseTable::default();
    let first = leases.pin(Arc::clone(&meta));
    let second = leases.pin(meta);
    let key = FileKey::Blob(id);
    leases.mark_pending(key);
    assert!(!leases.can_reclaim(key));
    drop(first);
    assert!(!leases.can_reclaim(key));
    drop(second);
    assert!(leases.can_reclaim(key));
}

#[test]
fn packed_location_roundtrips_and_blob_names_are_lowercase() {
    let location = ObjectLocation::Packed {
        segment_id: 7,
        offset: 8,
        length: 9,
    };
    let encoded = encode(&location).unwrap();
    assert_eq!(decode::<ObjectLocation>(&encoded).unwrap(), location);
    assert_eq!(blob_id_hex([0xab; 16]), "abababababababababababababababab");
}
