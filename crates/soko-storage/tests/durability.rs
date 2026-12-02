use soko_storage::{
    config::{MultipartPartInput, StorageConfig, SyncMode},
    engine::StorageEngine,
    platform::{NativePlatformIo, PlatformIo},
};
use std::{
    collections::BTreeMap,
    io,
    os::fd::{BorrowedFd, OwnedFd},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
};

#[derive(Default)]
struct TraceIo {
    events: Mutex<Vec<&'static str>>,
    fail_next_dir: AtomicBool,
}
impl PlatformIo for TraceIo {
    fn sync_file(&self, fd: BorrowedFd<'_>, mode: SyncMode) -> io::Result<()> {
        self.events.lock().unwrap().push("file");
        NativePlatformIo.sync_file(fd, mode)
    }
    fn sync_dir(&self, fd: BorrowedFd<'_>, mode: SyncMode) -> io::Result<()> {
        self.events.lock().unwrap().push("dir");
        if self.fail_next_dir.swap(false, Ordering::SeqCst) {
            return Err(io::Error::other("injected dir sync failure"));
        }
        NativePlatformIo.sync_dir(fd, mode)
    }
    fn pread(&self, fd: BorrowedFd<'_>, buf: &mut [u8], offset: u64) -> io::Result<usize> {
        NativePlatformIo.pread(fd, buf, offset)
    }
    fn openat_read(&self, dir: BorrowedFd<'_>, name: &str) -> io::Result<OwnedFd> {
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
fn directories_and_parts_are_synced_before_publication() {
    let temp = tempfile::tempdir().unwrap();
    let trace = Arc::new(TraceIo::default());
    let engine = StorageEngine::open_with_platform(
        StorageConfig::new(temp.path().join("fresh")),
        trace.clone(),
    )
    .unwrap();
    assert!(
        trace
            .events
            .lock()
            .unwrap()
            .iter()
            .filter(|event| **event == "dir")
            .count()
            >= 520
    );
    engine.create_bucket("bucket", false).unwrap();
    let id = engine
        .create_multipart_upload("bucket", "key", "text/plain".into(), BTreeMap::new())
        .unwrap();
    trace.events.lock().unwrap().clear();
    let old = engine.upload_part("bucket", "key", &id, 1, b"old").unwrap();
    assert_eq!(&trace.events.lock().unwrap()[..2], &["file", "dir"]);
    trace.events.lock().unwrap().clear();
    trace.fail_next_dir.store(true, Ordering::SeqCst);
    assert!(
        engine
            .upload_part("bucket", "key", &id, 1, b"replacement")
            .is_err()
    );
    assert_eq!(&trace.events.lock().unwrap()[..2], &["file", "dir"]);
    let part = MultipartPartInput {
        part_number: 1,
        etag: old.etag,
    };
    engine
        .complete_multipart_upload("bucket", "key", &id, &[part])
        .unwrap();
    let pinned = engine.get_pinned("bucket", "key").unwrap().unwrap();
    assert_eq!(
        &engine.read_slice_single_block(&pinned, 0, 3).unwrap()[..],
        b"old"
    );
}

#[test]
fn initial_part_directory_sync_failure_does_not_publish_metadata() {
    let temp = tempfile::tempdir().unwrap();
    let trace = Arc::new(TraceIo::default());
    let engine = StorageEngine::open_with_platform(
        StorageConfig::new(temp.path().to_path_buf()),
        trace.clone(),
    )
    .unwrap();
    engine.create_bucket("bucket", false).unwrap();
    let id = engine
        .create_multipart_upload("bucket", "key", "text/plain".into(), BTreeMap::new())
        .unwrap();
    trace.fail_next_dir.store(true, Ordering::SeqCst);
    assert!(
        engine
            .upload_part("bucket", "key", &id, 1, b"failed")
            .is_err()
    );
    let missing = MultipartPartInput {
        part_number: 1,
        etag: "\"26934eb377001f66e37289a5c93fe284\"".into(),
    };
    assert!(
        engine
            .complete_multipart_upload("bucket", "key", &id, &[missing])
            .is_err()
    );
    let replacement = engine
        .upload_part("bucket", "key", &id, 1, b"success")
        .unwrap();
    let input = MultipartPartInput {
        part_number: 1,
        etag: replacement.etag,
    };
    engine
        .complete_multipart_upload("bucket", "key", &id, &[input])
        .unwrap();
    let pinned = engine.get_pinned("bucket", "key").unwrap().unwrap();
    assert_eq!(
        &engine.read_slice_single_block(&pinned, 0, 7).unwrap()[..],
        b"success"
    );
}
