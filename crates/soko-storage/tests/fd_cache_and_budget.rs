use std::{
    fs::{self, File},
    io,
    os::fd::{AsFd, BorrowedFd, OwnedFd},
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};

use soko_storage::{
    NativePlatformIo, PlatformIo, StorageError, SyncMode,
    fd::{FdBudget, FdProvider, WriteMaintenancePool},
    lease::FileKey,
};

#[derive(Default)]
struct CountingIo(AtomicUsize);
impl PlatformIo for CountingIo {
    fn sync_file(&self, fd: BorrowedFd<'_>, mode: SyncMode) -> io::Result<()> {
        NativePlatformIo.sync_file(fd, mode)
    }
    fn sync_dir(&self, fd: BorrowedFd<'_>, mode: SyncMode) -> io::Result<()> {
        NativePlatformIo.sync_dir(fd, mode)
    }
    fn pread(&self, fd: BorrowedFd<'_>, buf: &mut [u8], offset: u64) -> io::Result<usize> {
        NativePlatformIo.pread(fd, buf, offset)
    }
    fn openat_read(&self, dir: BorrowedFd<'_>, name: &str) -> io::Result<OwnedFd> {
        self.0.fetch_add(1, Ordering::SeqCst);
        NativePlatformIo.openat_read(dir, name)
    }
    fn openat_create_tmp(
        &self,
        dir: BorrowedFd<'_>,
        name: &str,
        cold: bool,
    ) -> io::Result<OwnedFd> {
        NativePlatformIo.openat_create_tmp(dir, name, cold)
    }
    fn renameat_into_shard(
        &self,
        tmp: BorrowedFd<'_>,
        name: &str,
        shard: BorrowedFd<'_>,
        blob: &str,
    ) -> io::Result<()> {
        NativePlatformIo.renameat_into_shard(tmp, name, shard, blob)
    }
    fn unlinkat_file(&self, dir: BorrowedFd<'_>, name: &str) -> io::Result<()> {
        NativePlatformIo.unlinkat_file(dir, name)
    }
    fn post_sync_cold_hint(&self, fd: BorrowedFd<'_>) -> io::Result<()> {
        NativePlatformIo.post_sync_cold_hint(fd)
    }
    fn copy_file_seam(
        &self,
        src: BorrowedFd<'_>,
        dst: BorrowedFd<'_>,
        len: u64,
    ) -> io::Result<u64> {
        NativePlatformIo.copy_file_seam(src, dst, len)
    }
}

#[test]
fn budget_partitions_and_clamps() {
    let budget = FdBudget::calculate_phase2(500, 100, 10, 128, None, false).unwrap();
    assert_eq!(
        (
            budget.fixed_reserve,
            budget.max_write_maintenance_fds,
            budget.max_connections
        ),
        (16, 32, 80)
    );
    assert_eq!(budget.fd_cache_size, 100);
    assert_eq!(
        FdBudget::calculate_phase2(400, 100, 10, 128, None, false)
            .unwrap()
            .fd_cache_size,
        4
    );
    assert!(matches!(
        FdBudget::calculate_phase2(395, 0, 10, 128, None, false),
        Err(StorageError::InsufficientFdLimit)
    ));
    assert!(matches!(
        FdBudget::calculate_phase2(500, 0, 10, 128, Some(3), true),
        Err(StorageError::InsufficientFdLimit)
    ));
    assert!(matches!(
        FdBudget::calculate_phase2(500, 0, 0, 128, None, false),
        Err(StorageError::InsufficientFdLimit)
    ));
}

#[tokio::test]
async fn batches_are_atomic_fifo_and_timeout() {
    let pool = WriteMaintenancePool::new(2);
    assert!(matches!(
        pool.acquire_batch(0, Duration::from_millis(1)).await,
        Err(StorageError::InvalidArgument(_))
    ));
    assert!(matches!(
        pool.try_acquire_batch(3),
        Err(StorageError::InvalidArgument(_))
    ));
    let held = pool.acquire_batch(2, Duration::from_secs(1)).await.unwrap();
    assert!(matches!(
        pool.acquire_batch(1, Duration::from_millis(20)).await,
        Err(StorageError::SlowDown)
    ));
    let waiting_pool = pool.clone();
    let first = tokio::spawn(async move {
        waiting_pool
            .acquire_batch(2, Duration::from_secs(2))
            .await
            .unwrap()
    });
    tokio::task::yield_now().await;
    assert!(pool.try_acquire_batch(1).unwrap().is_none());
    drop(held);
    let first = first.await.unwrap();
    assert!(pool.try_acquire_batch(1).unwrap().is_none());
    drop(first);
    assert!(pool.try_acquire_batch(2).unwrap().is_some());
}

#[tokio::test]
async fn cache_hits_evicts_and_invalidates() {
    let temp = tempfile::tempdir().unwrap();
    fs::write(temp.path().join("a"), b"a").unwrap();
    fs::write(temp.path().join("b"), b"b").unwrap();
    let dir = File::open(temp.path()).unwrap();
    let io = CountingIo::default();
    let provider = FdProvider::with_cache(1, 1);
    let a = FileKey::Blob([1; 16]);
    let b = FileKey::Blob([2; 16]);
    let fd = provider
        .open_with_permit(
            a,
            provider
                .acquire_permit_async(Duration::from_secs(1))
                .await
                .unwrap(),
            &io,
            dir.as_fd(),
            "a",
        )
        .unwrap();
    let hit = provider.get_cached(&a).unwrap();
    assert!(Arc::ptr_eq(&fd, &hit));
    assert_eq!(io.0.load(Ordering::SeqCst), 1);
    drop((fd, hit));
    drop(
        provider
            .open_with_permit(
                b,
                provider
                    .acquire_permit_async(Duration::from_secs(1))
                    .await
                    .unwrap(),
                &io,
                dir.as_fd(),
                "b",
            )
            .unwrap(),
    );
    assert!(provider.get_cached(&a).is_none());
    assert!(provider.get_cached(&b).is_some());
    assert_eq!(provider.available_permits(), 1);
    provider.invalidate(&b);
    assert!(provider.get_cached(&b).is_none());
    assert_eq!(provider.available_permits(), 2);
}

#[tokio::test]
async fn zero_cache_caps_descriptors() {
    let temp = tempfile::tempdir().unwrap();
    fs::write(temp.path().join("a"), b"a").unwrap();
    let dir = File::open(temp.path()).unwrap();
    let io = CountingIo::default();
    let provider = FdProvider::with_cache(0, 1);
    let key = FileKey::Blob([1; 16]);
    let fd = provider
        .open_with_permit(
            key,
            provider
                .acquire_permit_async(Duration::from_secs(1))
                .await
                .unwrap(),
            &io,
            dir.as_fd(),
            "a",
        )
        .unwrap();
    assert!(provider.get_cached(&key).is_none());
    assert!(matches!(
        provider
            .acquire_permit_async(Duration::from_millis(20))
            .await,
        Err(StorageError::SlowDown)
    ));
    drop(fd);
    assert_eq!(provider.available_permits(), 1);
    drop(
        provider
            .open_with_permit(
                key,
                provider
                    .acquire_permit_async(Duration::from_secs(1))
                    .await
                    .unwrap(),
                &io,
                dir.as_fd(),
                "a",
            )
            .unwrap(),
    );
    assert_eq!(io.0.load(Ordering::SeqCst), 2);
}

#[test]
fn single_disk_worker_progresses_under_fd_saturation() {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .max_blocking_threads(1)
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        for cache_size in [0, 1] {
            let temp = tempfile::tempdir().unwrap();
            fs::write(temp.path().join("a"), vec![7_u8; 128 * 1024]).unwrap();
            let dir = Arc::new(File::open(temp.path()).unwrap());
            let provider = FdProvider::with_cache(cache_size, 1);
            let io = Arc::new(CountingIo::default());
            if cache_size == 1 {
                let cached = provider
                    .open_with_permit(
                        FileKey::Blob([0; 16]),
                        provider
                            .acquire_permit_async(Duration::from_secs(1))
                            .await
                            .unwrap(),
                        io.as_ref(),
                        dir.as_fd(),
                        "a",
                    )
                    .unwrap();
                drop(cached);
                assert!(provider.get_cached(&FileKey::Blob([0; 16])).is_some());
            }
            let first_permit = provider
                .acquire_permit_async(Duration::from_secs(1))
                .await
                .unwrap();
            assert_eq!(provider.available_permits(), 0);
            let other = provider.clone();
            let other_dir = Arc::clone(&dir);
            let other_io = Arc::clone(&io);
            let (started_tx, started_rx) = tokio::sync::oneshot::channel();
            let waiter = tokio::spawn(async move {
                started_tx.send(()).unwrap();
                let permit = other
                    .acquire_permit_async(Duration::from_secs(2))
                    .await
                    .unwrap();
                assert_eq!(other.available_permits(), 0);
                tokio::task::spawn_blocking(move || {
                    let second = other
                        .open_with_permit(
                            FileKey::Blob([2; 16]),
                            permit,
                            other_io.as_ref(),
                            other_dir.as_fd(),
                            "a",
                        )
                        .unwrap();
                    let mut chunk = [0; 4096];
                    for offset in (0..128 * 1024).step_by(chunk.len()) {
                        assert_eq!(
                            NativePlatformIo
                                .pread(second.fd.as_fd(), &mut chunk, offset as u64)
                                .unwrap(),
                            chunk.len()
                        );
                    }
                })
                .await
                .unwrap();
            });
            started_rx.await.unwrap();
            tokio::time::sleep(Duration::from_millis(20)).await;
            assert!(!waiter.is_finished());
            assert_eq!(io.0.load(Ordering::SeqCst), cache_size);
            let first_provider = provider.clone();
            let first_dir = Arc::clone(&dir);
            let first_io = Arc::clone(&io);
            tokio::time::timeout(
                Duration::from_secs(1),
                tokio::task::spawn_blocking(move || {
                    let reader = first_provider
                        .open_with_permit(
                            FileKey::Blob([1; 16]),
                            first_permit,
                            first_io.as_ref(),
                            first_dir.as_fd(),
                            "a",
                        )
                        .unwrap();
                    let mut chunk = [0; 4096];
                    for offset in (0..128 * 1024).step_by(chunk.len()) {
                        assert_eq!(
                            NativePlatformIo
                                .pread(reader.fd.as_fd(), &mut chunk, offset as u64)
                                .unwrap(),
                            chunk.len()
                        );
                    }
                }),
            )
            .await
            .unwrap()
            .unwrap();
            tokio::time::timeout(Duration::from_secs(1), waiter)
                .await
                .unwrap()
                .unwrap();
            assert_eq!(io.0.load(Ordering::SeqCst), cache_size + 2);
            assert_eq!(provider.available_permits(), 1);
            provider.invalidate(&FileKey::Blob([2; 16]));
            assert_eq!(provider.available_permits(), cache_size + 1);
        }
    });
}
