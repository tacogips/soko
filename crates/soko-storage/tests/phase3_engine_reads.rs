use std::{
    collections::BTreeMap,
    io::{self, Write},
    os::fd::{BorrowedFd, OwnedFd},
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
};

use soko_storage::{
    ActiveReadBackend, CompactOptions, EffectiveReadHint, FileKey, IoEngineMode, NativePlatformIo,
    ObjectLocation, PlatformIo, ReadHintPolicy, StorageConfig, StorageEngine, StorageError,
    SyncMode,
};

struct CountingPlatformIo {
    inner: NativePlatformIo,
    open_count: AtomicUsize,
    pread_count: AtomicUsize,
    noatime_flags: Mutex<Vec<bool>>,
    advise_calls: Mutex<Vec<(EffectiveReadHint, bool)>>,
}

impl Default for CountingPlatformIo {
    fn default() -> Self {
        Self {
            inner: NativePlatformIo,
            open_count: AtomicUsize::new(0),
            pread_count: AtomicUsize::new(0),
            noatime_flags: Mutex::new(Vec::new()),
            advise_calls: Mutex::new(Vec::new()),
        }
    }
}

impl CountingPlatformIo {
    fn open_count(&self) -> usize {
        self.open_count.load(Ordering::SeqCst)
    }

    fn pread_count(&self) -> usize {
        self.pread_count.load(Ordering::SeqCst)
    }

    fn noatime_flags(&self) -> Vec<bool> {
        self.noatime_flags
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone()
    }

    fn advise_calls(&self) -> Vec<(EffectiveReadHint, bool)> {
        self.advise_calls
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone()
    }
}

impl PlatformIo for CountingPlatformIo {
    fn preallocate(&self, fd: BorrowedFd<'_>, len: u64) -> io::Result<()> {
        self.inner.preallocate(fd, len)
    }

    fn clone_file_into_tmp(
        &self,
        src_dir: BorrowedFd<'_>,
        src_name: &str,
        tmp_dir: BorrowedFd<'_>,
        tmp_name: &str,
    ) -> io::Result<bool> {
        self.inner
            .clone_file_into_tmp(src_dir, src_name, tmp_dir, tmp_name)
    }

    fn openat_read_nocache(&self, dir: BorrowedFd<'_>, name: &str) -> io::Result<OwnedFd> {
        self.open_count.fetch_add(1, Ordering::SeqCst);
        self.inner.openat_read_nocache(dir, name)
    }

    fn openat_read_with_noatime(
        &self,
        dir: BorrowedFd<'_>,
        name: &str,
        use_noatime: bool,
    ) -> io::Result<OwnedFd> {
        self.open_count.fetch_add(1, Ordering::SeqCst);
        self.noatime_flags
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push(use_noatime);
        self.inner.openat_read_with_noatime(dir, name, use_noatime)
    }

    fn advise_read(&self, fd: BorrowedFd<'_>, hint: EffectiveReadHint, apply_fd_mode: bool) {
        self.advise_calls
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push((hint, apply_fd_mode));
        self.inner.advise_read(fd, hint, apply_fd_mode);
    }

    fn openat_segment_rw(
        &self,
        dir: BorrowedFd<'_>,
        name: &str,
        create: bool,
        cold_write: bool,
    ) -> io::Result<OwnedFd> {
        self.inner.openat_segment_rw(dir, name, create, cold_write)
    }

    fn pwrite_all(&self, fd: BorrowedFd<'_>, buf: &[u8], offset: u64) -> io::Result<()> {
        self.inner.pwrite_all(fd, buf, offset)
    }

    fn ftruncate_file(&self, fd: BorrowedFd<'_>, len: u64) -> io::Result<()> {
        self.inner.ftruncate_file(fd, len)
    }

    fn sync_file(&self, fd: BorrowedFd<'_>, mode: SyncMode) -> io::Result<()> {
        self.inner.sync_file(fd, mode)
    }

    fn sync_dir(&self, fd: BorrowedFd<'_>, mode: SyncMode) -> io::Result<()> {
        self.inner.sync_dir(fd, mode)
    }

    fn pread(&self, fd: BorrowedFd<'_>, buf: &mut [u8], offset: u64) -> io::Result<usize> {
        self.pread_count.fetch_add(1, Ordering::SeqCst);
        self.inner.pread(fd, buf, offset)
    }

    fn openat_read(&self, dir: BorrowedFd<'_>, name: &str) -> io::Result<OwnedFd> {
        self.open_count.fetch_add(1, Ordering::SeqCst);
        self.inner.openat_read(dir, name)
    }

    fn openat_create_tmp(
        &self,
        dir: BorrowedFd<'_>,
        name: &str,
        cold_write: bool,
    ) -> io::Result<OwnedFd> {
        self.inner.openat_create_tmp(dir, name, cold_write)
    }

    fn renameat_into_shard(
        &self,
        tmp: BorrowedFd<'_>,
        name: &str,
        shard: BorrowedFd<'_>,
        blob: &str,
    ) -> io::Result<()> {
        self.inner.renameat_into_shard(tmp, name, shard, blob)
    }

    fn unlinkat_file(&self, dir: BorrowedFd<'_>, name: &str) -> io::Result<()> {
        self.inner.unlinkat_file(dir, name)
    }

    fn post_sync_cold_hint(&self, fd: BorrowedFd<'_>) -> io::Result<()> {
        self.inner.post_sync_cold_hint(fd)
    }

    fn copy_file_seam(
        &self,
        src: BorrowedFd<'_>,
        dst: BorrowedFd<'_>,
        len: u64,
    ) -> io::Result<u64> {
        self.inner.copy_file_seam(src, dst, len)
    }
}

fn write_blob(engine: &StorageEngine, bucket: &str, key: &str, payload: &[u8]) {
    let mut writer = engine.begin_blob_write(Some(payload.len() as u64)).unwrap();
    writer.write_all(payload).unwrap();
    let staged = writer.finish().unwrap();
    engine
        .publish_blob(
            bucket,
            key,
            staged,
            "application/octet-stream".into(),
            BTreeMap::new(),
            |_| Ok(()),
        )
        .unwrap();
}

fn base_config(dir: &tempfile::TempDir) -> StorageConfig {
    let mut cfg = StorageConfig::new(dir.path().to_path_buf());
    cfg.sync_mode = SyncMode::Relaxed;
    cfg.fd_cache_size = 64;
    cfg
}

#[tokio::test]
async fn disabled_tail_cache_always_invokes_pread() {
    let dir = tempfile::tempdir().unwrap();
    let io = Arc::new(CountingPlatformIo::default());
    let mut cfg = base_config(&dir);
    cfg.tail_cache_bytes = 0;

    let engine = Arc::new(StorageEngine::open_with_platform(cfg, io.clone()).unwrap());
    assert!(!engine.tail_cache_enabled());
    engine.create_bucket("b", false).unwrap();

    let payload: Vec<u8> = (0..16_384_u32).map(|i| (i % 251) as u8).collect();
    write_blob(&engine, "b", "k", &payload);

    let pinned = Arc::new(engine.get_pinned("b", "k").unwrap().unwrap());
    let tail_offset = payload.len() as u64 - 4096;
    let tail_len = 4096;

    assert!(
        engine
            .try_get_tail_cached(&pinned, tail_offset, tail_len)
            .is_none()
    );
    assert!(
        engine
            .try_read_and_cache_tail_async(&pinned, tail_offset, tail_len, true)
            .await
            .unwrap()
            .is_none()
    );

    let reader = engine.open_reader_async(&pinned).await.unwrap();
    let first = engine
        .read_slice_owned_with_reader(&pinned, &reader, tail_offset, tail_len, true)
        .unwrap();
    let after_first = io.pread_count();
    let second = engine
        .read_slice_owned_with_reader(&pinned, &reader, tail_offset, tail_len, true)
        .unwrap();
    let after_second = io.pread_count();

    assert_eq!(first.as_ref(), &payload[payload.len() - 4096..]);
    assert_eq!(second, first);
    assert!(after_first >= 1);
    assert!(after_second > after_first);
    assert_eq!(engine.tail_cache_stats().hits, 0);
}

#[tokio::test]
async fn enabled_tail_cache_hits_with_zero_syscalls_and_respects_overwrite() {
    let dir = tempfile::tempdir().unwrap();
    let io = Arc::new(CountingPlatformIo::default());
    let mut cfg = base_config(&dir);
    cfg.tail_cache_bytes = 65_536;
    cfg.tail_cache_max_slice = 16_384;

    let engine = Arc::new(StorageEngine::open_with_platform(cfg, io.clone()).unwrap());
    assert!(engine.tail_cache_enabled());
    engine.create_bucket("b", false).unwrap();

    let payload_v1: Vec<u8> = (0..32_768_u32).map(|i| (i % 199) as u8).collect();
    write_blob(&engine, "b", "obj", &payload_v1);

    let pinned_v1 = Arc::new(engine.get_pinned("b", "obj").unwrap().unwrap());
    let tail_offset = payload_v1.len() as u64 - 4096;
    let tail_len = 4096_u64;

    assert!(
        engine
            .try_get_tail_cached(&pinned_v1, tail_offset, tail_len)
            .is_none()
    );

    let pread_before = io.pread_count();
    let filled = engine
        .try_read_and_cache_tail_async(&pinned_v1, tail_offset, tail_len, true)
        .await
        .unwrap()
        .expect("tail slice must be admitted");
    assert_eq!(filled.as_ref(), &payload_v1[payload_v1.len() - 4096..]);
    let pread_after_fill = io.pread_count();
    let open_after_fill = io.open_count();
    assert!(pread_after_fill > pread_before);

    let cached = engine
        .try_get_tail_cached(&pinned_v1, tail_offset, tail_len)
        .expect("second lookup must hit L1 tail cache");
    assert_eq!(cached, filled);
    assert_eq!(io.open_count(), open_after_fill);
    assert_eq!(io.pread_count(), pread_after_fill);
    assert_eq!(engine.tail_cache_stats().hits, 1);

    // Overwrite same (bucket, key) with different bytes -> new FileKey must miss and return new data.
    let payload_v2: Vec<u8> = (0..32_768_u32).map(|i| ((i + 77) % 211) as u8).collect();
    write_blob(&engine, "b", "obj", &payload_v2);

    let pinned_v2 = Arc::new(engine.get_pinned("b", "obj").unwrap().unwrap());
    assert_ne!(
        FileKey::from(&pinned_v1.meta.location),
        FileKey::from(&pinned_v2.meta.location)
    );
    assert!(
        engine
            .try_get_tail_cached(&pinned_v2, tail_offset, tail_len)
            .is_none()
    );

    let filled_v2 = engine
        .try_read_and_cache_tail_async(&pinned_v2, tail_offset, tail_len, true)
        .await
        .unwrap()
        .expect("new version tail slice must be admitted");
    assert_eq!(filled_v2.as_ref(), &payload_v2[payload_v2.len() - 4096..]);
    assert_ne!(filled_v2, filled);
}

#[tokio::test]
async fn packed_tail_cache_hits_and_compaction_moves_to_new_segment_key() {
    let dir = tempfile::tempdir().unwrap();
    let io = Arc::new(CountingPlatformIo::default());
    let mut cfg = base_config(&dir);
    cfg.packed_threshold_bytes = 65_536;
    cfg.tail_cache_bytes = 65_536;
    cfg.tail_cache_max_slice = 16_384;

    let engine = Arc::new(StorageEngine::open_with_platform(cfg, io.clone()).unwrap());
    engine.create_bucket("b", false).unwrap();

    let dead_payload = vec![0x11_u8; 4096];
    let live_payload: Vec<u8> = (0..4096_u32).map(|i| ((i * 7) % 251) as u8).collect();

    engine
        .put_packed(
            "b",
            "dead",
            &dead_payload,
            "application/octet-stream".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();
    engine
        .put_packed(
            "b",
            "live",
            &live_payload,
            "application/octet-stream".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();

    let pinned_before = Arc::new(engine.get_pinned("b", "live").unwrap().unwrap());
    let (seg_before, phys_before) = match pinned_before.meta.location {
        ObjectLocation::Packed {
            segment_id, offset, ..
        } => (segment_id, offset),
        ObjectLocation::Blob { .. } => panic!("expected packed object"),
    };

    let tail_offset = 3072_u64;
    let tail_len = 1024_u64;
    let key_before = StorageEngine::tail_cache_key(&pinned_before, tail_offset, tail_len).unwrap();
    assert_eq!(key_before.file_key, FileKey::Segment(seg_before));
    assert_eq!(key_before.phys_offset, phys_before + tail_offset);
    assert_eq!(key_before.len, tail_len);

    let filled = engine
        .try_read_and_cache_tail_async(&pinned_before, tail_offset, tail_len, true)
        .await
        .unwrap()
        .expect("packed tail must be admitted");
    assert_eq!(filled.as_ref(), &live_payload[3072..4096]);

    let opens_after_fill = io.open_count();
    let preads_after_fill = io.pread_count();
    let hit = engine
        .try_get_tail_cached(&pinned_before, tail_offset, tail_len)
        .expect("packed tail must hit L1 cache");
    assert_eq!(hit, filled);
    assert_eq!(io.open_count(), opens_after_fill);
    assert_eq!(io.pread_count(), preads_after_fill);

    // Drop old pin, delete dead object, and compact segment so live object relocates to new segment.
    drop(pinned_before);
    engine.delete_object("b", "dead", |_| Ok(())).unwrap();
    let report = engine
        .run_compaction(
            &CompactOptions {
                min_dead_ratio: 0.1,
                force: true,
                seal_active: true,
            },
            None,
        )
        .unwrap();
    assert_eq!(report.objects_relocated, 1);

    let pinned_after = Arc::new(engine.get_pinned("b", "live").unwrap().unwrap());
    let seg_after = match pinned_after.meta.location {
        ObjectLocation::Packed { segment_id, .. } => segment_id,
        ObjectLocation::Blob { .. } => panic!("expected relocated packed object"),
    };
    assert_ne!(seg_after, seg_before);

    let key_after = StorageEngine::tail_cache_key(&pinned_after, tail_offset, tail_len).unwrap();
    assert_eq!(key_after.file_key, FileKey::Segment(seg_after));
    assert!(
        engine
            .try_get_tail_cached(&pinned_after, tail_offset, tail_len)
            .is_none()
    );

    let filled_after = engine
        .try_read_and_cache_tail_async(&pinned_after, tail_offset, tail_len, true)
        .await
        .unwrap()
        .expect("relocated packed tail must be admitted");
    assert_eq!(filled_after.as_ref(), &live_payload[3072..4096]);
}

#[tokio::test]
async fn read_hint_policies_wire_noatime_and_deduplicate_fd_mode() {
    // 1. Off: noatime = false, zero advise_read calls.
    {
        let dir = tempfile::tempdir().unwrap();
        let io = Arc::new(CountingPlatformIo::default());
        let mut cfg = base_config(&dir);
        cfg.read_hint = ReadHintPolicy::Off;

        let engine = Arc::new(StorageEngine::open_with_platform(cfg, io.clone()).unwrap());
        engine.create_bucket("b", false).unwrap();
        let payload = vec![0xAB_u8; 300_000];
        write_blob(&engine, "b", "k", &payload);

        let pinned = Arc::new(engine.get_pinned("b", "k").unwrap().unwrap());
        let reader = engine.open_reader_async(&pinned).await.unwrap();
        let _ = engine
            .read_slice_owned_with_reader(&pinned, &reader, 0, payload.len() as u64, false)
            .unwrap();

        assert_eq!(io.noatime_flags(), vec![false]);
        assert!(io.advise_calls().is_empty());
    }

    // 2. Auto: full >= 256 KiB -> Sequential (deduplicated on repeat), then partial -> Random (mode flips).
    {
        let dir = tempfile::tempdir().unwrap();
        let io = Arc::new(CountingPlatformIo::default());
        let mut cfg = base_config(&dir);
        cfg.read_hint = ReadHintPolicy::Auto;

        let engine = Arc::new(StorageEngine::open_with_platform(cfg, io.clone()).unwrap());
        engine.create_bucket("b", false).unwrap();
        let payload = vec![0xCD_u8; 300_000];
        write_blob(&engine, "b", "k", &payload);

        let pinned = Arc::new(engine.get_pinned("b", "k").unwrap().unwrap());
        let reader = engine.open_reader_async(&pinned).await.unwrap();
        let _ = engine
            .read_slice_owned_with_reader(&pinned, &reader, 0, payload.len() as u64, false)
            .unwrap();
        let _ = engine
            .read_slice_owned_with_reader(&pinned, &reader, 0, payload.len() as u64, false)
            .unwrap();
        let _ = engine
            .read_slice_owned_with_reader(&pinned, &reader, 1024, 8192, true)
            .unwrap();
        let _ = engine
            .read_slice_owned_with_reader(&pinned, &reader, 2048, 8192, true)
            .unwrap();

        assert_eq!(io.noatime_flags(), vec![true]);
        let calls = io.advise_calls();
        assert_eq!(calls.len(), 4);
        assert!(matches!(calls[0].0, EffectiveReadHint::Sequential { .. }));
        assert!(calls[0].1, "first Sequential call applies fd mode");
        assert!(matches!(calls[1].0, EffectiveReadHint::Sequential { .. }));
        assert!(
            !calls[1].1,
            "repeat Sequential call on cached fd deduplicates fd mode"
        );
        assert!(matches!(calls[2].0, EffectiveReadHint::Random { .. }));
        assert!(calls[2].1, "mode transition to Random applies fd mode");
        assert!(matches!(calls[3].0, EffectiveReadHint::Random { .. }));
        assert!(
            !calls[3].1,
            "repeat Random call on cached fd deduplicates fd mode"
        );
    }

    // 3. Explicit Sequential and Random policies.
    for (policy, expect_seq) in [
        (ReadHintPolicy::Sequential, true),
        (ReadHintPolicy::Random, false),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let io = Arc::new(CountingPlatformIo::default());
        let mut cfg = base_config(&dir);
        cfg.read_hint = policy;

        let engine = Arc::new(StorageEngine::open_with_platform(cfg, io.clone()).unwrap());
        engine.create_bucket("b", false).unwrap();
        let payload = vec![0xEF_u8; 8192];
        write_blob(&engine, "b", "k", &payload);

        let pinned = Arc::new(engine.get_pinned("b", "k").unwrap().unwrap());
        let reader = engine.open_reader_async(&pinned).await.unwrap();
        let _ = engine
            .read_slice_owned_with_reader(&pinned, &reader, 0, 4096, true)
            .unwrap();
        let _ = engine
            .read_slice_owned_with_reader(&pinned, &reader, 4096, 4096, true)
            .unwrap();

        assert_eq!(io.noatime_flags(), vec![true]);
        let calls = io.advise_calls();
        assert_eq!(calls.len(), 2);
        if expect_seq {
            assert!(matches!(calls[0].0, EffectiveReadHint::Sequential { .. }));
            assert!(matches!(calls[1].0, EffectiveReadHint::Sequential { .. }));
        } else {
            assert!(matches!(calls[0].0, EffectiveReadHint::Random { .. }));
            assert!(matches!(calls[1].0, EffectiveReadHint::Random { .. }));
        }
        assert!(calls[0].1);
        assert!(!calls[1].1);
    }
}

#[tokio::test]
async fn streaming_batch_reads_multi_chunk_object_without_deadlock_on_single_chunk_pool() {
    for pool_chunks in [1_usize, 8_usize] {
        let dir = tempfile::tempdir().unwrap();
        let mut cfg = base_config(&dir);
        cfg.buffer_pool_chunks = pool_chunks;
        cfg.stream_chunk_size = 4096;

        let engine = Arc::new(StorageEngine::open(cfg).unwrap());
        engine.create_bucket("b", false).unwrap();

        let payload: Vec<u8> = (0..22_000_u32).map(|i| ((i * 13) % 251) as u8).collect();
        write_blob(&engine, "b", "stream", &payload);

        let pinned = Arc::new(engine.get_pinned("b", "stream").unwrap().unwrap());
        let reader = engine.open_reader_async(&pinned).await.unwrap();

        let mut assembled = Vec::with_capacity(payload.len());
        let mut cursor = reader.base_offset;
        let end = reader.base_offset + reader.length;
        let mut max_batch_len = 0_usize;

        while cursor < end {
            let chunks = engine
                .read_streaming_batch(&pinned, &reader, cursor, end)
                .unwrap();
            assert!(!chunks.is_empty());
            max_batch_len = max_batch_len.max(chunks.len());
            for chunk in chunks {
                cursor += chunk.len() as u64;
                assembled.extend_from_slice(&chunk);
            }
        }

        assert_eq!(assembled, payload);
        if pool_chunks == 1 {
            assert_eq!(max_batch_len, 1);
        } else {
            assert_eq!(max_batch_len, 4);
        }
    }
}

#[test]
fn io_engine_selection_and_tail_cache_config_validation() {
    // Validation: tail_cache_max_slice == 0 or > u32::MAX must fail with InvalidArgument.
    for invalid_max_slice in [0_u64, u64::from(u32::MAX) + 1] {
        let dir = tempfile::tempdir().unwrap();
        let mut cfg = base_config(&dir);
        cfg.tail_cache_max_slice = invalid_max_slice;
        assert!(matches!(
            StorageEngine::open(cfg),
            Err(StorageError::InvalidArgument(_))
        ));
    }

    // Auto selects Pread on non-io-uring platforms/builds; explicit IoUring returns UnsupportedIoEngine.
    #[cfg(not(all(target_os = "linux", feature = "io-uring")))]
    {
        let dir = tempfile::tempdir().unwrap();
        let mut cfg = base_config(&dir);
        cfg.io_engine = IoEngineMode::Auto;
        let engine = StorageEngine::open(cfg).unwrap();
        assert_eq!(engine.active_io_engine(), ActiveReadBackend::Pread);

        let dir2 = tempfile::tempdir().unwrap();
        let mut cfg2 = base_config(&dir2);
        cfg2.io_engine = IoEngineMode::IoUring;
        assert!(matches!(
            StorageEngine::open(cfg2),
            Err(StorageError::UnsupportedIoEngine(_))
        ));
    }
}
