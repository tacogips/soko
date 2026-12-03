use std::sync::{Arc, Barrier};

use soko_storage::{
    FileKey, TailCacheStats,
    tail_cache::{MAX_TAIL_FILL_BYTES, TailCacheKey, TailSliceCache},
};

fn blob_key(id_byte: u8, phys_offset: u64, len: u64) -> TailCacheKey {
    TailCacheKey {
        file_key: FileKey::Blob([id_byte; 16]),
        phys_offset,
        len,
    }
}

#[test]
fn disabled_cache_performs_no_work_and_reports_zero_stats() {
    for cache in [
        TailSliceCache::new(0, 262_144, 262_144),
        TailSliceCache::default(),
    ] {
        assert!(!cache.is_enabled());
        assert_eq!(cache.effective_max_slice(), 0);
        assert!(!cache.is_eligible(65_536, 0, 65_536));
        assert!(!cache.is_eligible(10_000, 9_000, 1_000));

        let key = blob_key(1, 0, 1_024);
        assert!(cache.get(&key).is_none());
        assert!(cache.try_reserve_fill(1_024).is_none());
        cache.record_bypass();
        cache.sync_pending_tasks();

        assert_eq!(cache.stats(), TailCacheStats::default());
    }
}

#[test]
fn eligibility_boundaries_and_effective_max_slice_clamping() {
    let ten_mib = 10 * 1024 * 1024;
    let slice_256k = 262_144;
    let slice_64k = 65_536;

    let cache = TailSliceCache::new(1024 * 1024, slice_256k, slice_256k);
    assert!(cache.is_enabled());
    assert_eq!(cache.effective_max_slice(), slice_256k);

    // Suffix tail [size - 64KiB, size)
    assert!(cache.is_eligible(ten_mib, ten_mib - slice_64k, slice_64k));

    // 2-step Parquet footer: [size - 8, size) and [size - 8 - 64KiB, size - 8)
    assert!(cache.is_eligible(ten_mib, ten_mib - 8, 8));
    assert!(cache.is_eligible(ten_mib, ten_mib - 8 - slice_64k, slice_64k));

    // Whole small object (size <= effective_max_slice)
    assert!(cache.is_eligible(slice_64k, 0, slice_64k));
    assert!(cache.is_eligible(slice_256k, 0, slice_256k));

    // Middle-of-file range [1MiB, 1MiB + 64KiB) on 10 MiB file -> ineligible
    assert!(!cache.is_eligible(ten_mib, 1024 * 1024, slice_64k));

    // Edge cases: 0-length, out-of-bounds, overflow
    assert!(!cache.is_eligible(ten_mib, ten_mib, 0));
    assert!(!cache.is_eligible(ten_mib, ten_mib - 16, 32));
    assert!(!cache.is_eligible(ten_mib, u64::MAX - 4, 8));

    // Oversized slice clamped by inline_read_threshold even with 2 GiB max_bytes & max_slice
    let two_gib = 2 * 1024 * 1024 * 1024;
    let clamped_inline = TailSliceCache::new(two_gib, two_gib, slice_256k);
    assert_eq!(clamped_inline.effective_max_slice(), slice_256k);
    assert!(!clamped_inline.is_eligible(ten_mib, ten_mib - (slice_256k + 1), slice_256k + 1));
    assert!(clamped_inline.try_reserve_fill(slice_256k + 1).is_none());
    assert_eq!(clamped_inline.stats().bypasses, 1);

    // Clamped by MAX_TAIL_FILL_BYTES (16 MiB) when all configured knobs are 2 GiB
    let clamped_hard = TailSliceCache::new(two_gib, two_gib, two_gib);
    assert_eq!(clamped_hard.effective_max_slice(), MAX_TAIL_FILL_BYTES);
    assert!(!clamped_hard.is_eligible(
        two_gib,
        two_gib - (MAX_TAIL_FILL_BYTES + 1),
        MAX_TAIL_FILL_BYTES + 1
    ));

    // Clamped by max_bytes when smaller than max_slice and inline_read_threshold
    let clamped_budget = TailSliceCache::new(slice_64k, slice_256k, slice_256k);
    assert_eq!(clamped_budget.effective_max_slice(), slice_64k);
    assert!(!clamped_budget.is_eligible(ten_mib, ten_mib - slice_256k, slice_256k));
    assert!(clamped_budget.is_eligible(ten_mib, ten_mib - slice_64k, slice_64k));
}

#[test]
fn hit_miss_and_immutable_file_key_isolation() {
    let cache = TailSliceCache::new(262_144, 65_536, 262_144);
    let key1 = blob_key(1, 4096, 128);
    let key2 = blob_key(2, 4096, 128);

    assert!(cache.get(&key1).is_none());
    assert_eq!(cache.stats().misses, 1);
    assert_eq!(cache.stats().hits, 0);

    let Some(mut reserved) = cache.try_reserve_fill(128) else {
        panic!("expected fill reservation to succeed");
    };
    reserved.as_mut_slice().fill(0x5A);
    let inserted = cache.insert(key1, reserved);
    assert_eq!(inserted.as_ref(), &[0x5A; 128]);
    cache.sync_pending_tasks();

    let Some(hit) = cache.get(&key1) else {
        panic!("expected cache hit for key1");
    };
    assert_eq!(hit.as_ref(), &[0x5A; 128]);
    assert_eq!(cache.stats().hits, 1);
    assert_eq!(cache.stats().misses, 1);
    assert_eq!(cache.stats().accounted_bytes, 128);
    assert_eq!(cache.stats().entry_count, 1);

    // Distinct FileKey (simulated overwrite) misses and never returns id1 bytes
    assert!(cache.get(&key2).is_none());
    assert_eq!(cache.stats().misses, 2);
}

#[test]
fn one_slice_budget_concurrent_distinct_race_never_exceeds_cap() {
    let budget = 65_536_u64;

    for round in 0..32_u8 {
        let cache = Arc::new(TailSliceCache::new(budget, budget, budget));
        let start_barrier = Arc::new(Barrier::new(2));
        let finish_barrier = Arc::new(Barrier::new(2));

        let mut handles = Vec::with_capacity(2);
        for tid in 0..2_u8 {
            let cache = Arc::clone(&cache);
            let start_barrier = Arc::clone(&start_barrier);
            let finish_barrier = Arc::clone(&finish_barrier);
            handles.push(std::thread::spawn(move || {
                start_barrier.wait();
                let res = cache.try_reserve_fill(budget);
                let observed = cache.stats().accounted_bytes;
                assert!(
                    observed <= budget,
                    "accounted_bytes {observed} exceeded budget {budget}"
                );
                // Keep the winning reservation alive until both threads finish reserving.
                finish_barrier.wait();
                if let Some(mut slice) = res {
                    slice.as_mut_slice().fill(round.wrapping_add(tid));
                    let key = blob_key(tid.wrapping_add(1), 0, budget);
                    let _bytes = cache.insert(key, slice);
                    assert!(cache.stats().accounted_bytes <= budget);
                    true
                } else {
                    false
                }
            }));
        }

        let winners: usize = handles
            .into_iter()
            .map(|h| {
                let Ok(won) = h.join() else {
                    panic!("worker thread panicked");
                };
                usize::from(won)
            })
            .sum();

        let stats = cache.stats();
        assert_eq!(
            winners, 1,
            "exactly one thread must win single-slice budget"
        );
        assert_eq!(stats.bypasses, 1);
        assert!(stats.accounted_bytes <= budget);
    }
}

#[test]
fn one_slice_budget_paused_fill_cancellation_holds_charge_until_drop() {
    let budget = 65_536_u64;
    let cache = TailSliceCache::new(budget, budget, budget);

    let Some(paused_fill) = cache.try_reserve_fill(budget) else {
        panic!("expected initial fill reservation to succeed");
    };
    assert_eq!(cache.stats().accounted_bytes, budget);

    // Simulated caller cancellation: worker still owns paused_fill
    assert!(cache.try_reserve_fill(budget).is_none());
    assert_eq!(cache.stats().accounted_bytes, budget);
    assert_eq!(cache.stats().bypasses, 1);

    // Once blocking worker finishes and drops ReservedSlice, budget is credited
    drop(paused_fill);
    assert_eq!(cache.stats().accounted_bytes, 0);

    let Some(next_fill) = cache.try_reserve_fill(budget) else {
        panic!("expected reservation to succeed after paused fill dropped");
    };
    assert_eq!(cache.stats().accounted_bytes, budget);
    drop(next_fill);
    assert_eq!(cache.stats().accounted_bytes, 0);
}

#[test]
fn live_response_clone_across_eviction_holds_budget_until_dropped() {
    let budget = 65_536_u64;
    let cache = TailSliceCache::new(budget, budget, budget);
    let key_a = blob_key(10, 0, budget);
    let key_b = blob_key(11, 0, budget);

    let Some(mut slice_a) = cache.try_reserve_fill(budget) else {
        panic!("expected slice A reservation to succeed");
    };
    slice_a.as_mut_slice().fill(0xAA);
    let response_a = cache.insert(key_a, slice_a);
    assert_eq!(cache.stats().accounted_bytes, budget);

    // While A's response Bytes clone is live, B cannot be admitted even after invalidation
    assert!(cache.try_reserve_fill(budget).is_none());
    assert_eq!(cache.stats().accounted_bytes, budget);
    assert_eq!(cache.stats().bypasses, 1);
    assert_eq!(response_a.as_ref(), &[0xAA; 65_536]);

    // Once A's response Bytes clone drops, budget is freed and B succeeds
    drop(response_a);
    assert_eq!(cache.stats().accounted_bytes, 0);

    let Some(mut slice_b) = cache.try_reserve_fill(budget) else {
        panic!("expected slice B reservation to succeed after A response dropped");
    };
    slice_b.as_mut_slice().fill(0xBB);
    let response_b = cache.insert(key_b, slice_b);
    assert_eq!(cache.stats().accounted_bytes, budget);
    assert_eq!(response_b.as_ref(), &[0xBB; 65_536]);

    // Idle resident eviction: drop response_b so B is idle in Moka, then reserve C
    drop(response_b);
    assert_eq!(cache.stats().accounted_bytes, budget);

    let Some(mut slice_c) = cache.try_reserve_fill(budget) else {
        panic!("expected idle resident B to be evicted for C");
    };
    slice_c.as_mut_slice().fill(0xCC);
    let key_c = blob_key(12, 0, budget);
    let response_c = cache.insert(key_c, slice_c);
    assert_eq!(cache.stats().accounted_bytes, budget);
    assert_eq!(response_c.as_ref(), &[0xCC; 65_536]);
    assert!(cache.get(&key_b).is_none());
    assert!(cache.get(&key_c).is_some());
}

#[test]
fn duplicate_key_race_drops_loser_immediately_and_restores_single_weight() {
    let slice_len = 65_536_u64;
    let cache = TailSliceCache::new(slice_len * 2, slice_len, slice_len);
    let key = blob_key(42, 1024, slice_len);

    let Some(mut first) = cache.try_reserve_fill(slice_len) else {
        panic!("expected first reservation to succeed");
    };
    first.as_mut_slice().fill(0x11);

    let Some(mut second) = cache.try_reserve_fill(slice_len) else {
        panic!("expected second reservation to succeed");
    };
    second.as_mut_slice().fill(0x22);
    assert_eq!(cache.stats().accounted_bytes, slice_len * 2);

    let winner = cache.insert(key, first);
    let loser_result = cache.insert(key, second);

    // Losing ReservedSlice was dropped synchronously before insert returned
    assert_eq!(cache.stats().accounted_bytes, slice_len);
    assert_eq!(winner.as_ref(), &[0x11; 65_536]);
    assert_eq!(loser_result.as_ref(), &[0x11; 65_536]);

    drop(winner);
    drop(loser_result);
    assert_eq!(cache.stats().accounted_bytes, slice_len);
}

#[test]
fn concurrent_duplicate_key_commits_keep_single_entry_weight() {
    let slice_len = 65_536_u64;
    let cache = Arc::new(TailSliceCache::new(slice_len * 2, slice_len, slice_len));
    let key = blob_key(99, 2048, slice_len);

    let Some(mut s1) = cache.try_reserve_fill(slice_len) else {
        panic!("expected s1 reservation");
    };
    s1.as_mut_slice().fill(0x33);

    let Some(mut s2) = cache.try_reserve_fill(slice_len) else {
        panic!("expected s2 reservation");
    };
    s2.as_mut_slice().fill(0x44);
    assert_eq!(cache.stats().accounted_bytes, slice_len * 2);

    let barrier = Arc::new(Barrier::new(2));
    let c1 = Arc::clone(&cache);
    let b1 = Arc::clone(&barrier);
    let t1 = std::thread::spawn(move || {
        b1.wait();
        c1.insert(key, s1)
    });

    let c2 = Arc::clone(&cache);
    let b2 = Arc::clone(&barrier);
    let t2 = std::thread::spawn(move || {
        b2.wait();
        c2.insert(key, s2)
    });

    let Ok(r1) = t1.join() else {
        panic!("t1 panicked");
    };
    let Ok(r2) = t2.join() else {
        panic!("t2 panicked");
    };

    assert_eq!(r1, r2);
    assert_eq!(cache.stats().accounted_bytes, slice_len);
}
