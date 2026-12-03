use std::{
    collections::HashMap,
    io,
    net::SocketAddr,
    os::fd::{BorrowedFd, OwnedFd},
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::{SystemTime, UNIX_EPOCH},
};

use bytes::Bytes;
use http::Method;
use sha2::{Digest, Sha256};
use soko_client::{AsyncTransport, TransportRequest, transport::HyperTransport};
use soko_s3_core::{
    sigv4::{PayloadHashMode, sign_request},
    types::{
        BucketScope, Capabilities, Credentials, HttpRequestHead, HttpResponseHead, KeyEntry,
        Timestamp,
    },
};
use soko_server::{
    config::{ServerConfig, ZeroCopyMode},
    server::{RunningServer, start_server},
};
use soko_storage::{
    DerivedSource, EffectiveReadHint, NativePlatformIo, PlatformIo, ReadHintPolicy, StorageConfig,
    StorageEngine, SyncMode,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
};

#[derive(Default)]
struct IoCounters {
    preads: AtomicU64,
    openat_reads: AtomicU64,
    advises: AtomicU64,
}

impl IoCounters {
    fn snapshot(&self) -> (u64, u64, u64) {
        (
            self.preads.load(Ordering::Relaxed),
            self.openat_reads.load(Ordering::Relaxed),
            self.advises.load(Ordering::Relaxed),
        )
    }
}

struct CountingPlatformIo {
    inner: NativePlatformIo,
    counters: Arc<IoCounters>,
}

impl CountingPlatformIo {
    fn new(counters: Arc<IoCounters>) -> Self {
        Self {
            inner: NativePlatformIo,
            counters,
        }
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
        self.counters.openat_reads.fetch_add(1, Ordering::Relaxed);
        self.inner.openat_read_nocache(dir, name)
    }
    fn openat_read_with_noatime(
        &self,
        dir: BorrowedFd<'_>,
        name: &str,
        use_noatime: bool,
    ) -> io::Result<OwnedFd> {
        self.counters.openat_reads.fetch_add(1, Ordering::Relaxed);
        self.inner.openat_read_with_noatime(dir, name, use_noatime)
    }
    fn advise_read(&self, fd: BorrowedFd<'_>, hint: EffectiveReadHint, apply_fd_mode: bool) {
        self.counters.advises.fetch_add(1, Ordering::Relaxed);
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
        self.counters.preads.fetch_add(1, Ordering::Relaxed);
        self.inner.pread(fd, buf, offset)
    }
    fn openat_read(&self, dir: BorrowedFd<'_>, name: &str) -> io::Result<OwnedFd> {
        self.counters.openat_reads.fetch_add(1, Ordering::Relaxed);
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

fn full_caps() -> Capabilities {
    Capabilities {
        can_read: true,
        can_write: true,
        can_delete: true,
        can_list: true,
        can_admin: true,
    }
}

fn key_entry(id: &str, secret: &str, scope: BucketScope) -> KeyEntry {
    KeyEntry {
        access_key_id: id.into(),
        secret_access_key: secret.into(),
        caps: full_caps(),
        scope,
    }
}

fn make_payload(len: usize, seed: u8) -> Vec<u8> {
    (0..len)
        .map(|i| seed.wrapping_add((i.wrapping_mul(31) ^ (i >> 5)) as u8))
        .collect()
}

fn put_blob_direct(
    engine: &StorageEngine,
    bucket: &str,
    key: &str,
    data: &[u8],
    derived: Option<DerivedSource>,
) -> soko_storage::ObjectMeta {
    use std::io::Write;
    let mut writer = engine
        .begin_blob_write(Some(data.len() as u64))
        .expect("begin blob");
    writer.write_all(data).expect("write blob");
    let staged = writer.finish().expect("finish blob");
    match derived {
        Some(source) => engine
            .publish_blob_with_derived(
                bucket,
                key,
                staged,
                "application/octet-stream".into(),
                Default::default(),
                Some(source),
                |_| Ok(()),
            )
            .expect("publish derived blob"),
        None => engine
            .publish_blob(
                bucket,
                key,
                staged,
                "application/octet-stream".into(),
                Default::default(),
                |_| Ok(()),
            )
            .expect("publish blob"),
    }
}

fn build_signed_head(
    addr: SocketAddr,
    id: &str,
    secret: &str,
    method: Method,
    path: &str,
    extra_headers: &[(&str, &str)],
) -> HttpRequestHead {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("clock")
        .as_secs();
    let mut head = HttpRequestHead {
        method,
        uri: format!("http://{addr}{path}"),
        headers: vec![("host".into(), addr.to_string())],
    };
    head.headers.extend(
        extra_headers
            .iter()
            .map(|(k, v)| ((*k).to_owned(), (*v).to_owned())),
    );
    sign_request(
        &mut head,
        &Credentials {
            access_key_id: id.into(),
            secret_access_key: secret.into(),
            session_token: None,
        },
        "us-east-1",
        &PayloadHashMode::ExactSha256(hex::encode(Sha256::digest(b""))),
        Timestamp(i64::try_from(secs).unwrap_or(i64::MAX)),
    )
    .expect("sign");
    head
}

async fn signed_wire(
    addr: SocketAddr,
    id: &str,
    secret: &str,
    method: Method,
    path: &str,
    extra_headers: &[(&str, &str)],
) -> (HttpResponseHead, Bytes) {
    let head = build_signed_head(addr, id, secret, method, path, extra_headers);
    HyperTransport::new(2)
        .send(TransportRequest {
            head,
            body: Bytes::new(),
        })
        .await
        .expect("send")
        .bytes()
        .await
        .expect("collect")
}

fn header_value<'a>(head: &'a HttpResponseHead, name: &str) -> Option<&'a str> {
    head.headers
        .iter()
        .find(|(k, _)| k.eq_ignore_ascii_case(name))
        .map(|(_, v)| v.as_str())
}

async fn write_raw_signed_request(
    stream: &mut TcpStream,
    addr: SocketAddr,
    id: &str,
    secret: &str,
    method: Method,
    path: &str,
    extra_headers: &[(&str, &str)],
) {
    let head = build_signed_head(addr, id, secret, method, path, extra_headers);
    let mut raw = format!("{} {} HTTP/1.1\r\n", head.method, path);
    for (name, value) in &head.headers {
        raw.push_str(&format!("{name}: {value}\r\n"));
    }
    raw.push_str("\r\n");
    stream.write_all(raw.as_bytes()).await.expect("write raw");
}

async fn read_raw_response(
    stream: &mut TcpStream,
    buf: &mut Vec<u8>,
    expect_no_body: bool,
) -> (u16, String, Vec<u8>) {
    let header_end = loop {
        if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break pos + 4;
        }
        let mut tmp = [0u8; 4096];
        let n = stream.read(&mut tmp).await.expect("read header");
        assert!(n > 0, "unexpected EOF waiting for response headers");
        buf.extend_from_slice(&tmp[..n]);
    };
    let head = std::str::from_utf8(&buf[..header_end - 4])
        .expect("utf8 head")
        .to_owned();
    let status: u16 = head
        .lines()
        .next()
        .expect("status line")
        .split_whitespace()
        .nth(1)
        .expect("status code")
        .parse()
        .expect("u16 status");
    buf.drain(..header_end);

    if expect_no_body || status == 304 || status == 204 {
        return (status, head, Vec::new());
    }

    let content_length: usize = head
        .lines()
        .skip(1)
        .find_map(|line| {
            let (name, value) = line.split_once(':')?;
            name.eq_ignore_ascii_case("content-length")
                .then(|| value.trim().parse().ok())
                .flatten()
        })
        .unwrap_or(0);

    while buf.len() < content_length {
        let mut tmp = [0u8; 4096];
        let n = stream.read(&mut tmp).await.expect("read body");
        assert!(n > 0, "unexpected EOF waiting for body");
        buf.extend_from_slice(&tmp[..n]);
    }
    let body = buf.drain(..content_length).collect();
    (status, head, body)
}

async fn spawn_test_server(
    dir: &std::path::Path,
    zero_copy: ZeroCopyMode,
    tail_cache_bytes: u64,
    inline_read_threshold: u64,
    read_hint: ReadHintPolicy,
) -> (RunningServer, Arc<StorageEngine>, Arc<IoCounters>) {
    let counters = Arc::new(IoCounters::default());
    let tail_cache_max_slice = if tail_cache_bytes == 0 {
        65_536
    } else {
        tail_cache_bytes.min(65_536)
    };
    let mut storage_cfg = StorageConfig::new(dir.to_path_buf());
    storage_cfg.inline_read_threshold = inline_read_threshold;
    storage_cfg.tail_cache_bytes = tail_cache_bytes;
    storage_cfg.tail_cache_max_slice = tail_cache_max_slice;
    storage_cfg.read_hint = read_hint;
    storage_cfg.fd_cache_size = 32;
    let engine = Arc::new(
        StorageEngine::open_with_platform(
            storage_cfg,
            Arc::new(CountingPlatformIo::new(Arc::clone(&counters))),
        )
        .expect("open engine"),
    );

    let mut keys = HashMap::new();
    keys.insert(
        "admin-key".into(),
        key_entry("admin-key", "admin-secret", BucketScope::All),
    );
    keys.insert(
        "dest-only".into(),
        key_entry(
            "dest-only",
            "dest-secret",
            BucketScope::AllowList(vec!["dest".into()]),
        ),
    );

    let server_cfg = ServerConfig {
        listen: SocketAddr::from(([127, 0, 0, 1], 0)),
        data_dir: dir.to_path_buf(),
        zero_copy,
        inline_read_threshold,
        tail_cache_bytes,
        tail_cache_max_slice,
        read_hint,
        fd_cache_size: 32,
        keys,
        ..ServerConfig::default()
    };

    let server = start_server(server_cfg, Arc::clone(&engine))
        .await
        .expect("start server");
    (server, engine, counters)
}

#[tokio::test]
async fn tail_cache_hit_and_zero_disk_syscalls_on_both_paths() {
    for mode in [ZeroCopyMode::Off, ZeroCopyMode::Auto] {
        let dir = tempfile::tempdir().expect("tempdir");
        let (server, engine, counters) =
            spawn_test_server(dir.path(), mode, 65_536, 65_536, ReadHintPolicy::Auto).await;
        engine.create_bucket("data", false).expect("create bucket");
        let payload = make_payload(128 * 1024, 0x11);
        let meta = put_blob_direct(&engine, "data", "file.parquet", &payload, None);
        let expected_tail = &payload[payload.len() - 4096..];

        // First request: miss + admitted fill.
        let (head1, body1) = signed_wire(
            server.addr,
            "admin-key",
            "admin-secret",
            Method::GET,
            "/data/file.parquet",
            &[("range", "bytes=-4096")],
        )
        .await;
        assert_eq!(head1.status, 206, "mode={mode:?}");
        assert_eq!(body1.as_ref(), expected_tail, "mode={mode:?}");
        assert_eq!(
            header_value(&head1, "content-range"),
            Some("bytes 126976-131071/131072"),
            "mode={mode:?}"
        );
        assert_eq!(
            header_value(&head1, "etag"),
            Some(meta.etag.as_str()),
            "mode={mode:?}"
        );
        engine.sync_tail_cache();
        let stats_after_first = engine.tail_cache_stats();
        assert!(
            stats_after_first.misses >= 1,
            "mode={mode:?} stats={stats_after_first:?}"
        );

        let (preads_before, opens_before, _) = counters.snapshot();

        // Second request: L1 hit with zero disk pread/openat syscalls.
        let (head2, body2) = signed_wire(
            server.addr,
            "admin-key",
            "admin-secret",
            Method::GET,
            "/data/file.parquet",
            &[("range", "bytes=-4096")],
        )
        .await;
        assert_eq!(head2.status, 206, "mode={mode:?}");
        assert_eq!(body2.as_ref(), expected_tail, "mode={mode:?}");
        assert_eq!(
            header_value(&head2, "content-range"),
            header_value(&head1, "content-range"),
            "mode={mode:?}"
        );
        assert_eq!(
            header_value(&head2, "etag"),
            header_value(&head1, "etag"),
            "mode={mode:?}"
        );

        let (preads_after, opens_after, _) = counters.snapshot();
        assert_eq!(preads_after, preads_before, "mode={mode:?} hit did pread");
        assert_eq!(opens_after, opens_before, "mode={mode:?} hit did openat");
        let stats_after_second = engine.tail_cache_stats();
        assert!(
            stats_after_second.hits >= 1,
            "mode={mode:?} stats={stats_after_second:?}"
        );

        server.shutdown().await.expect("shutdown");
    }
}

#[tokio::test]
async fn cross_bucket_derivative_provenance_enforced_before_tail_cache_hit() {
    for mode in [ZeroCopyMode::Off, ZeroCopyMode::Auto] {
        let dir = tempfile::tempdir().expect("tempdir");
        let (server, engine, _counters) =
            spawn_test_server(dir.path(), mode, 65_536, 65_536, ReadHintPolicy::Auto).await;
        engine.create_bucket("source", false).expect("source");
        engine.create_bucket("dest", false).expect("dest");
        let source_id = engine.head_bucket("source").expect("head source").bucket_id;

        let secret_payload = make_payload(16 * 1024, 0xA5);
        let expected_tail = &secret_payload[secret_payload.len() - 4096..];
        put_blob_direct(
            &engine,
            "dest",
            "derived.bin",
            &secret_payload,
            Some(DerivedSource {
                src_bucket: "source".into(),
                src_bucket_id: source_id,
                src_key: "orig.bin".into(),
                src_generation: 1,
            }),
        );

        // Warm tail cache with authorized key, then verify hit increments.
        let (h1, b1) = signed_wire(
            server.addr,
            "admin-key",
            "admin-secret",
            Method::GET,
            "/dest/derived.bin",
            &[("range", "bytes=-4096")],
        )
        .await;
        assert_eq!(h1.status, 206, "mode={mode:?}");
        assert_eq!(b1.as_ref(), expected_tail);
        engine.sync_tail_cache();

        let (h2, b2) = signed_wire(
            server.addr,
            "admin-key",
            "admin-secret",
            Method::GET,
            "/dest/derived.bin",
            &[("range", "bytes=-4096")],
        )
        .await;
        assert_eq!(h2.status, 206, "mode={mode:?}");
        assert_eq!(b2.as_ref(), expected_tail);
        let hits_before_unauth = engine.tail_cache_stats().hits;
        assert!(hits_before_unauth >= 1, "mode={mode:?}");

        // Unauthorized key (scoped only to `dest`) MUST get 403 AccessDenied and zero cache hit.
        let (h_unauth, b_unauth) = signed_wire(
            server.addr,
            "dest-only",
            "dest-secret",
            Method::GET,
            "/dest/derived.bin",
            &[("range", "bytes=-4096")],
        )
        .await;
        assert_eq!(h_unauth.status, 403, "mode={mode:?}");
        assert!(
            std::str::from_utf8(&b_unauth)
                .expect("xml")
                .contains("AccessDenied"),
            "mode={mode:?}"
        );
        assert!(
            !b_unauth.windows(32).any(|w| w == &expected_tail[..32]),
            "mode={mode:?} leaked cached bytes"
        );
        assert_eq!(
            engine.tail_cache_stats().hits,
            hits_before_unauth,
            "mode={mode:?} unauthorized request hit tail cache"
        );

        // Recreate source bucket (new bucket_id) -> even admin-key MUST get 403 AccessDenied.
        engine.delete_bucket("source").expect("delete source");
        engine.create_bucket("source", false).expect("recreate");
        let (h_recreated, b_recreated) = signed_wire(
            server.addr,
            "admin-key",
            "admin-secret",
            Method::GET,
            "/dest/derived.bin",
            &[("range", "bytes=-4096")],
        )
        .await;
        assert_eq!(h_recreated.status, 403, "mode={mode:?}");
        assert!(
            std::str::from_utf8(&b_recreated)
                .expect("xml")
                .contains("AccessDenied"),
            "mode={mode:?}"
        );
        assert_eq!(
            engine.tail_cache_stats().hits,
            hits_before_unauth,
            "mode={mode:?} recreated source bucket hit tail cache"
        );

        server.shutdown().await.expect("shutdown");
    }
}

#[tokio::test]
async fn conditionals_and_head_do_not_serve_cached_body_on_both_paths() {
    for mode in [ZeroCopyMode::Off, ZeroCopyMode::Auto] {
        let dir = tempfile::tempdir().expect("tempdir");
        let (server, engine, _counters) =
            spawn_test_server(dir.path(), mode, 65_536, 65_536, ReadHintPolicy::Auto).await;
        engine.create_bucket("bucket", false).expect("bucket");
        let payload = make_payload(32 * 1024, 0x33);
        let meta = put_blob_direct(&engine, "bucket", "obj.bin", &payload, None);

        // Warm tail cache.
        let (h_warm, b_warm) = signed_wire(
            server.addr,
            "admin-key",
            "admin-secret",
            Method::GET,
            "/bucket/obj.bin",
            &[("range", "bytes=-4096")],
        )
        .await;
        assert_eq!(h_warm.status, 206, "mode={mode:?}");
        assert_eq!(b_warm.len(), 4096);
        engine.sync_tail_cache();
        let hits_before = engine.tail_cache_stats().hits;

        // If-None-Match -> 304 with zero wire body bytes.
        let (h_304, b_304) = signed_wire(
            server.addr,
            "admin-key",
            "admin-secret",
            Method::GET,
            "/bucket/obj.bin",
            &[
                ("range", "bytes=-4096"),
                ("if-none-match", meta.etag.as_str()),
            ],
        )
        .await;
        assert_eq!(h_304.status, 304, "mode={mode:?}");
        assert!(b_304.is_empty(), "mode={mode:?}");
        assert_eq!(engine.tail_cache_stats().hits, hits_before, "mode={mode:?}");

        // If-Match mismatch -> 412 with XML error (never cached payload).
        let (h_412, b_412) = signed_wire(
            server.addr,
            "admin-key",
            "admin-secret",
            Method::GET,
            "/bucket/obj.bin",
            &[("range", "bytes=-4096"), ("if-match", "\"mismatch\"")],
        )
        .await;
        assert_eq!(h_412.status, 412, "mode={mode:?}");
        assert!(
            std::str::from_utf8(&b_412)
                .expect("xml")
                .contains("PreconditionFailed"),
            "mode={mode:?}"
        );
        assert_eq!(engine.tail_cache_stats().hits, hits_before, "mode={mode:?}");

        // HEAD -> 200 with zero wire body bytes.
        let (h_head, b_head) = signed_wire(
            server.addr,
            "admin-key",
            "admin-secret",
            Method::HEAD,
            "/bucket/obj.bin",
            &[("range", "bytes=-4096")],
        )
        .await;
        assert_eq!(h_head.status, 200, "mode={mode:?}");
        assert!(b_head.is_empty(), "mode={mode:?}");
        assert_eq!(engine.tail_cache_stats().hits, hits_before, "mode={mode:?}");

        server.shutdown().await.expect("shutdown");
    }
}

#[tokio::test]
async fn overwrite_immutability_never_serves_stale_tail_bytes() {
    for mode in [ZeroCopyMode::Off, ZeroCopyMode::Auto] {
        let dir = tempfile::tempdir().expect("tempdir");
        let (server, engine, _counters) =
            spawn_test_server(dir.path(), mode, 65_536, 65_536, ReadHintPolicy::Auto).await;
        engine.create_bucket("bucket", false).expect("bucket");

        let v1 = make_payload(32 * 1024, 0x01);
        let meta1 = put_blob_direct(&engine, "bucket", "mut.bin", &v1, None);
        let (h1, b1) = signed_wire(
            server.addr,
            "admin-key",
            "admin-secret",
            Method::GET,
            "/bucket/mut.bin",
            &[("range", "bytes=-4096")],
        )
        .await;
        assert_eq!(h1.status, 206, "mode={mode:?}");
        assert_eq!(b1.as_ref(), &v1[v1.len() - 4096..]);
        assert_eq!(header_value(&h1, "etag"), Some(meta1.etag.as_str()));
        engine.sync_tail_cache();

        // Overwrite with v2.
        let v2 = make_payload(32 * 1024, 0x77);
        let meta2 = put_blob_direct(&engine, "bucket", "mut.bin", &v2, None);
        assert_ne!(meta1.etag, meta2.etag);

        let (h2, b2) = signed_wire(
            server.addr,
            "admin-key",
            "admin-secret",
            Method::GET,
            "/bucket/mut.bin",
            &[("range", "bytes=-4096")],
        )
        .await;
        assert_eq!(h2.status, 206, "mode={mode:?}");
        assert_eq!(b2.as_ref(), &v2[v2.len() - 4096..], "mode={mode:?}");
        assert_eq!(
            header_value(&h2, "etag"),
            Some(meta2.etag.as_str()),
            "mode={mode:?}"
        );

        server.shutdown().await.expect("shutdown");
    }
}

#[tokio::test]
async fn oversized_tail_bypasses_cache_and_preserves_keep_alive_framing() {
    for mode in [ZeroCopyMode::Off, ZeroCopyMode::Auto] {
        let dir = tempfile::tempdir().expect("tempdir");
        let (server, engine, _counters) =
            spawn_test_server(dir.path(), mode, 65_536, 65_536, ReadHintPolicy::Auto).await;
        engine.create_bucket("bucket", false).expect("bucket");

        let payload = make_payload(512 * 1024, 0x42);
        put_blob_direct(&engine, "bucket", "big.bin", &payload, None);
        let expected_256k = &payload[payload.len() - 262_144..];
        let expected_4k = &payload[payload.len() - 4096..];

        // Use a single keep-alive TCP connection: 256 KiB bypass read followed by 4 KiB tail read.
        let mut stream = TcpStream::connect(server.addr).await.expect("connect");
        let mut buf = Vec::new();

        write_raw_signed_request(
            &mut stream,
            server.addr,
            "admin-key",
            "admin-secret",
            Method::GET,
            "/bucket/big.bin",
            &[("range", "bytes=-262144")],
        )
        .await;
        let (status1, _head1, body1) = read_raw_response(&mut stream, &mut buf, false).await;
        assert_eq!(status1, 206, "mode={mode:?}");
        assert_eq!(body1.len(), 262_144, "mode={mode:?}");
        assert_eq!(body1.as_slice(), expected_256k, "mode={mode:?}");
        assert_eq!(
            engine.tail_cache_stats().hits,
            0,
            "mode={mode:?} oversized read should not hit tail cache"
        );

        // Subsequent request on the same keep-alive connection must succeed cleanly.
        write_raw_signed_request(
            &mut stream,
            server.addr,
            "admin-key",
            "admin-secret",
            Method::GET,
            "/bucket/big.bin",
            &[("range", "bytes=-4096")],
        )
        .await;
        let (status2, _head2, body2) = read_raw_response(&mut stream, &mut buf, false).await;
        assert_eq!(status2, 206, "mode={mode:?}");
        assert_eq!(body2.as_slice(), expected_4k, "mode={mode:?}");

        // And a third request on the same keep-alive connection should hit the warmed tail cache!
        engine.sync_tail_cache();
        write_raw_signed_request(
            &mut stream,
            server.addr,
            "admin-key",
            "admin-secret",
            Method::GET,
            "/bucket/big.bin",
            &[("range", "bytes=-4096")],
        )
        .await;
        let (status3, _head3, body3) = read_raw_response(&mut stream, &mut buf, false).await;
        assert_eq!(status3, 206, "mode={mode:?}");
        assert_eq!(body3.as_slice(), expected_4k, "mode={mode:?}");
        assert!(engine.tail_cache_stats().hits >= 1, "mode={mode:?}");

        server.shutdown().await.expect("shutdown");
    }
}

#[tokio::test]
async fn all_read_hint_policies_serve_full_and_ranged_reads_on_both_paths() {
    for mode in [ZeroCopyMode::Off, ZeroCopyMode::Auto] {
        for policy in [
            ReadHintPolicy::Auto,
            ReadHintPolicy::Sequential,
            ReadHintPolicy::Random,
            ReadHintPolicy::Off,
        ] {
            let dir = tempfile::tempdir().expect("tempdir");
            let (server, engine, counters) =
                spawn_test_server(dir.path(), mode, 0, 32_768, policy).await;
            engine.create_bucket("bucket", false).expect("bucket");
            let payload = make_payload(128 * 1024, 0x5A);
            put_blob_direct(&engine, "bucket", "hint.bin", &payload, None);

            // Full GET (exceeds inline threshold on Hyper -> exercises streaming + advise_read).
            let (h_full, b_full) = signed_wire(
                server.addr,
                "admin-key",
                "admin-secret",
                Method::GET,
                "/bucket/hint.bin",
                &[],
            )
            .await;
            assert_eq!(h_full.status, 200, "mode={mode:?} policy={policy:?}");
            assert_eq!(b_full.as_ref(), payload.as_slice());

            // Ranged GET (within inline threshold on Hyper -> exercises read_slice_owned + advise_read).
            let (h_rng, b_rng) = signed_wire(
                server.addr,
                "admin-key",
                "admin-secret",
                Method::GET,
                "/bucket/hint.bin",
                &[("range", "bytes=1024-9215")],
            )
            .await;
            assert_eq!(h_rng.status, 206, "mode={mode:?} policy={policy:?}");
            assert_eq!(b_rng.as_ref(), &payload[1024..9216]);

            let (_, _, advises) = counters.snapshot();
            if policy == ReadHintPolicy::Off {
                assert_eq!(advises, 0, "mode={mode:?} policy=Off should not advise");
            } else {
                assert!(
                    advises >= 1,
                    "mode={mode:?} policy={policy:?} should advise"
                );
            }

            server.shutdown().await.expect("shutdown");
        }
    }
}
