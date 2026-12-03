use std::{
    fs::{self, File},
    os::fd::AsFd,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    thread,
    time::Duration,
};

use bytes::Bytes;
use soko_storage::{
    EffectiveReadHint, FileKey, NativePlatformIo, PlatformIo, ReadHintPolicy, classify_read_hint,
    fd::{BufferPool, FdProvider},
    platform::{PREFETCH_MAX_BYTES, RANDOM_PREFETCH_MIN_BYTES, SEQUENTIAL_HINT_MIN_BYTES},
    tail_cache::{ReservedSlice, TailCacheReservation},
};
use tempfile::tempdir;

#[test]
fn classify_read_hint_covers_all_policies_and_boundaries() {
    assert_eq!(
        classify_read_hint(ReadHintPolicy::Off, false, false, 0, 1_048_576),
        EffectiveReadHint::None
    );
    assert_eq!(
        classify_read_hint(ReadHintPolicy::Sequential, false, false, 128, 1_024),
        EffectiveReadHint::Sequential {
            offset: 128,
            len: 1_024,
        }
    );
    assert_eq!(
        classify_read_hint(ReadHintPolicy::Random, false, false, 64, 10_000_000),
        EffectiveReadHint::Random {
            offset: 64,
            len: 10_000_000,
            prefetch_len: PREFETCH_MAX_BYTES,
        }
    );
    assert_eq!(
        classify_read_hint(ReadHintPolicy::Random, false, false, 64, 2_048),
        EffectiveReadHint::Random {
            offset: 64,
            len: 2_048,
            prefetch_len: 2_048,
        }
    );

    // Auto on packed or partial range < 4 KiB -> Random with prefetch_len = 0
    assert_eq!(
        classify_read_hint(
            ReadHintPolicy::Auto,
            true,
            false,
            512,
            RANDOM_PREFETCH_MIN_BYTES - 1
        ),
        EffectiveReadHint::Random {
            offset: 512,
            len: RANDOM_PREFETCH_MIN_BYTES - 1,
            prefetch_len: 0,
        }
    );
    assert_eq!(
        classify_read_hint(ReadHintPolicy::Auto, false, true, 512, 512),
        EffectiveReadHint::Random {
            offset: 512,
            len: 512,
            prefetch_len: 0,
        }
    );

    // Auto on packed or partial range >= 4 KiB -> Random with capped prefetch_len
    assert_eq!(
        classify_read_hint(
            ReadHintPolicy::Auto,
            true,
            false,
            1_024,
            RANDOM_PREFETCH_MIN_BYTES
        ),
        EffectiveReadHint::Random {
            offset: 1_024,
            len: RANDOM_PREFETCH_MIN_BYTES,
            prefetch_len: RANDOM_PREFETCH_MIN_BYTES,
        }
    );
    assert_eq!(
        classify_read_hint(
            ReadHintPolicy::Auto,
            false,
            true,
            1_024,
            PREFETCH_MAX_BYTES + 4_096
        ),
        EffectiveReadHint::Random {
            offset: 1_024,
            len: PREFETCH_MAX_BYTES + 4_096,
            prefetch_len: PREFETCH_MAX_BYTES,
        }
    );

    // Auto on full blob < 256 KiB -> None; >= 256 KiB -> Sequential
    assert_eq!(
        classify_read_hint(
            ReadHintPolicy::Auto,
            false,
            false,
            0,
            SEQUENTIAL_HINT_MIN_BYTES - 1
        ),
        EffectiveReadHint::None
    );
    assert_eq!(
        classify_read_hint(
            ReadHintPolicy::Auto,
            false,
            false,
            0,
            SEQUENTIAL_HINT_MIN_BYTES
        ),
        EffectiveReadHint::Sequential {
            offset: 0,
            len: SEQUENTIAL_HINT_MIN_BYTES,
        }
    );

    // Zero length always yields None
    for policy in [
        ReadHintPolicy::Auto,
        ReadHintPolicy::Sequential,
        ReadHintPolicy::Random,
        ReadHintPolicy::Off,
    ] {
        assert_eq!(
            classify_read_hint(policy, true, true, 128, 0),
            EffectiveReadHint::None
        );
    }
}

#[test]
fn native_platform_advise_read_handles_valid_and_overflow_hints() {
    let dir = tempdir().expect("tempdir");
    let path = dir.path().join("sample.bin");
    fs::write(&path, vec![0x5a_u8; 131_072]).expect("write sample");
    let file = File::open(&path).expect("open sample");

    let io = NativePlatformIo;
    io.advise_read(file.as_fd(), EffectiveReadHint::None, true);
    io.advise_read(
        file.as_fd(),
        EffectiveReadHint::Sequential {
            offset: 0,
            len: 131_072,
        },
        true,
    );
    io.advise_read(
        file.as_fd(),
        EffectiveReadHint::Sequential {
            offset: 0,
            len: 131_072,
        },
        false,
    );
    io.advise_read(
        file.as_fd(),
        EffectiveReadHint::Random {
            offset: 4_096,
            len: 8_192,
            prefetch_len: 8_192,
        },
        true,
    );
    io.advise_read(
        file.as_fd(),
        EffectiveReadHint::Random {
            offset: u64::MAX,
            len: u64::MAX,
            prefetch_len: PREFETCH_MAX_BYTES,
        },
        true,
    );
    io.advise_read(
        file.as_fd(),
        EffectiveReadHint::Sequential {
            offset: u64::MAX,
            len: u64::MAX,
        },
        false,
    );
}

#[test]
fn native_platform_openat_read_with_noatime_reads_bytes() {
    let dir = tempdir().expect("tempdir");
    let expected = b"hello noatime read path";
    fs::write(dir.path().join("blob.bin"), expected).expect("write blob");
    let dir_file = File::open(dir.path()).expect("open dir");
    let io = NativePlatformIo;

    for use_noatime in [false, true] {
        let fd = io
            .openat_read_with_noatime(dir_file.as_fd(), "blob.bin", use_noatime)
            .expect("openat_read_with_noatime");
        let mut buf = vec![0_u8; expected.len()];
        let n = io.pread(fd.as_fd(), &mut buf, 0).expect("pread");
        assert_eq!(n, expected.len());
        assert_eq!(&buf, expected);
    }
}

#[test]
fn cached_fd_hint_mode_deduplicates_transitions() {
    let dir = tempdir().expect("tempdir");
    fs::write(dir.path().join("blob.bin"), b"payload").expect("write blob");
    let dir_file = File::open(dir.path()).expect("open dir");
    let provider = FdProvider::with_cache(4, 2);
    let permit = provider.try_acquire_permit().expect("permit");
    let cached = provider
        .open_with_permit_noatime(
            FileKey::Blob([1_u8; 16]),
            permit,
            &NativePlatformIo,
            dir_file.as_fd(),
            "blob.bin",
            true,
        )
        .expect("open_with_permit_noatime");

    assert!(cached.try_update_hint_mode(1));
    assert!(!cached.try_update_hint_mode(1));
    assert!(cached.try_update_hint_mode(2));
    assert!(!cached.try_update_hint_mode(2));
    assert!(cached.try_update_hint_mode(1));
}

#[test]
fn buffer_pool_try_acquire_and_detach_and_replenish() {
    let pool = BufferPool::new(1, 64);
    let mut lease = pool
        .try_acquire()
        .expect("try_acquire")
        .expect("initial lease");
    assert!(pool.try_acquire().expect("second try_acquire").is_none());

    lease.extend_from_slice(b"retained bytes");
    let pool_clone = pool.clone();
    let waiter = thread::spawn(move || {
        let fresh = pool_clone.acquire().expect("woken acquire");
        assert!(fresh.is_empty());
        assert!(fresh.capacity() >= 64);
    });

    // Give the waiter thread a moment to park on the condvar.
    thread::sleep(Duration::from_millis(20));
    let detached = lease.detach_and_replenish();
    assert_eq!(&detached[..], b"retained bytes");

    waiter.join().expect("waiter joined");
    assert!(pool.try_acquire().expect("post-waiter acquire").is_some());
}

#[tokio::test]
async fn fd_provider_replenish_retired_read_permit_is_idempotent() {
    let provider = FdProvider::with_cache(0, 1);
    let _held = provider.try_acquire_permit().expect("sole permit");
    assert!(provider.try_acquire_permit().is_none());

    let provider_clone = provider.clone();
    let waiter = tokio::spawn(async move {
        provider_clone
            .acquire_permit_async(Duration::from_secs(2))
            .await
    });

    tokio::time::sleep(Duration::from_millis(20)).await;
    assert!(provider.replenish_retired_read_permit());
    assert!(!provider.replenish_retired_read_permit());

    let woken_permit = waiter
        .await
        .expect("join")
        .expect("waiter should acquire replenished permit");
    assert!(provider.try_acquire_permit().is_none());
    drop(woken_permit);
    assert_eq!(provider.available_permits(), 1);
}

#[test]
fn reserved_slice_tracks_accounted_bytes_through_bytes_from_owner() {
    let accounted = Arc::new(AtomicU64::new(0));
    let reservation = TailCacheReservation::new_tracked(Arc::clone(&accounted), 128);
    assert_eq!(accounted.load(Ordering::Acquire), 128);

    let mut slice = ReservedSlice::from_parts(vec![7_u8; 128], reservation);
    slice.as_mut_slice()[0] = 42;
    assert_eq!(slice.len(), 128);
    assert!(!slice.is_empty());

    let bytes = Bytes::from_owner(slice);
    assert_eq!(bytes[0], 42);
    assert_eq!(accounted.load(Ordering::Acquire), 128);

    drop(bytes);
    assert_eq!(accounted.load(Ordering::Acquire), 0);
}
