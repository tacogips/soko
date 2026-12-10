use std::{
    collections::BTreeMap,
    fs::{self, OpenOptions},
    io::Write,
    net::SocketAddr,
    path::Path,
    process::{Command, Output},
    sync::Arc,
    time::Duration,
};

use bytes::Bytes;
use http_body_util::BodyExt;
use soko_client::{SokoClient, SokoClientBuilder, upload::UploadOptions};
use soko_s3_core::types::{
    AddressingMode, BucketName, BucketScope, Capabilities, Credentials, EndpointConfig, KeyEntry,
    ObjectKey,
};
use soko_server::{
    config::{ServerConfig, ZeroCopyMode},
    server::start_server,
};
use soko_storage::{CompactOptions, ObjectLocation, StorageConfig, StorageEngine};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
};

fn admin_key() -> KeyEntry {
    KeyEntry {
        access_key_id: "test-key".into(),
        secret_access_key: "test-secret".into(),
        caps: Capabilities {
            can_read: true,
            can_write: true,
            can_delete: true,
            can_list: true,
            can_admin: true,
        },
        scope: BucketScope::All,
    }
}

fn build_client(addr: SocketAddr) -> SokoClient {
    SokoClientBuilder::new(EndpointConfig {
        endpoint_url: format!("http://{addr}"),
        region: "us-east-1".into(),
        addressing: AddressingMode::PathStyle,
    })
    .credentials(Credentials {
        access_key_id: "test-key".into(),
        secret_access_key: "test-secret".into(),
        session_token: None,
    })
    .build()
    .expect("client")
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

fn put_blob_direct(
    engine: &StorageEngine,
    bucket: &str,
    key: &str,
    data: &[u8],
) -> soko_storage::ObjectMeta {
    let mut writer = engine
        .begin_blob_write(Some(data.len() as u64))
        .expect("begin blob");
    writer.write_all(data).expect("write blob");
    let staged = writer.finish().expect("finish blob");
    engine
        .publish_blob(
            bucket,
            key,
            staged,
            "application/octet-stream".into(),
            BTreeMap::new(),
            |_| Ok(()),
        )
        .expect("publish blob")
}

fn header_value<'a>(head: &'a str, name: &str) -> Option<&'a str> {
    head.lines().skip(1).find_map(|line| {
        let (k, v) = line.split_once(':')?;
        k.eq_ignore_ascii_case(name).then(|| v.trim())
    })
}

#[tokio::test]
async fn zero_copy_auto_vs_off_packed_and_blob_matrix() {
    for mode in [ZeroCopyMode::Auto, ZeroCopyMode::Off] {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut sc = StorageConfig::new(dir.path().to_path_buf());
        sc.packed_threshold_bytes = 256;
        sc.fd_cache_size = 16;
        let engine = Arc::new(StorageEngine::open(sc).expect("open"));
        engine.create_bucket("pub", true).expect("bucket");

        let before = b"AAAA-BEFORE-SEGMENT-DATA-AAAA";
        let middle = b"0123456789abcdefghij";
        let after = b"ZZZZ-AFTER-SEGMENT-DATA-ZZZZ";
        let large: Vec<u8> = (0..1024).map(|i| (i % 251) as u8).collect();

        let put_small = |key: &str, data: &[u8]| {
            engine
                .put_packed(
                    "pub",
                    key,
                    data,
                    "application/octet-stream".into(),
                    BTreeMap::new(),
                    None,
                    |_| Ok(()),
                )
                .expect("put packed")
        };
        let _ = put_small("adj-before", before);
        let mid_meta = put_small("small-mid", middle);
        let _ = put_small("adj-after", after);
        let empty_meta = put_small("empty-packed", b"");
        assert!(matches!(mid_meta.location, ObjectLocation::Packed { .. }));
        assert!(matches!(empty_meta.location, ObjectLocation::Packed { .. }));

        let large_meta = put_blob_direct(&engine, "pub", "large-blob", &large);
        assert!(matches!(large_meta.location, ObjectLocation::Blob { .. }));

        let config = ServerConfig {
            listen: SocketAddr::from(([127, 0, 0, 1], 0)),
            data_dir: dir.path().to_path_buf(),
            packed_threshold: 256,
            zero_copy: mode,
            compact_interval_secs: 0,
            ..ServerConfig::default()
        };
        let server = start_server(config, Arc::clone(&engine))
            .await
            .expect("start server");

        let mut stream = TcpStream::connect(server.addr).await.expect("connect");
        let mut buf = Vec::new();

        for (key, expected, etag) in [
            ("small-mid", middle.as_slice(), mid_meta.etag.as_str()),
            ("large-blob", large.as_slice(), large_meta.etag.as_str()),
        ] {
            // Full 200 GET
            let req = format!("GET /pub/{key} HTTP/1.1\r\nHost: localhost\r\n\r\n");
            stream.write_all(req.as_bytes()).await.expect("write");
            let (status, head, body) = read_raw_response(&mut stream, &mut buf, false).await;
            assert_eq!(status, 200, "mode={mode:?} key={key}");
            assert_eq!(body, expected);
            assert_eq!(
                header_value(&head, "content-length"),
                Some(expected.len().to_string().as_str())
            );

            // Single-range 206 GET (verifies zero cross-object byte leakage in packed segments)
            let req =
                format!("GET /pub/{key} HTTP/1.1\r\nHost: localhost\r\nRange: bytes=4-13\r\n\r\n");
            stream.write_all(req.as_bytes()).await.expect("write");
            let (status, head, body) = read_raw_response(&mut stream, &mut buf, false).await;
            assert_eq!(status, 206, "mode={mode:?} key={key}");
            assert_eq!(body, &expected[4..=13]);
            assert_eq!(
                header_value(&head, "content-range"),
                Some(format!("bytes 4-13/{}", expected.len()).as_str())
            );

            // HEAD 200 (zero wire body bytes, Content-Length == size)
            let req = format!("HEAD /pub/{key} HTTP/1.1\r\nHost: localhost\r\n\r\n");
            stream.write_all(req.as_bytes()).await.expect("write");
            let (status, head, body) = read_raw_response(&mut stream, &mut buf, true).await;
            assert_eq!(status, 200);
            assert!(body.is_empty());
            assert_eq!(
                header_value(&head, "content-length"),
                Some(expected.len().to_string().as_str())
            );

            // HEAD 304 (zero wire body bytes)
            let req = format!(
                "HEAD /pub/{key} HTTP/1.1\r\nHost: localhost\r\nIf-None-Match: {etag}\r\n\r\n"
            );
            stream.write_all(req.as_bytes()).await.expect("write");
            let (status, _, body) = read_raw_response(&mut stream, &mut buf, true).await;
            assert_eq!(status, 304);
            assert!(body.is_empty());

            // HEAD 404 (zero wire body bytes)
            stream
                .write_all(b"HEAD /pub/does-not-exist HTTP/1.1\r\nHost: localhost\r\n\r\n")
                .await
                .expect("write");
            let (status, _, body) = read_raw_response(&mut stream, &mut buf, true).await;
            assert_eq!(status, 404);
            assert!(body.is_empty());

            // GET 304 Not Modified
            let req = format!(
                "GET /pub/{key} HTTP/1.1\r\nHost: localhost\r\nIf-None-Match: {etag}\r\n\r\n"
            );
            stream.write_all(req.as_bytes()).await.expect("write");
            let (status, _, body) = read_raw_response(&mut stream, &mut buf, false).await;
            assert_eq!(status, 304);
            assert!(body.is_empty());

            // GET 416 InvalidRange
            let req = format!(
                "GET /pub/{key} HTTP/1.1\r\nHost: localhost\r\nRange: bytes=99999-100000\r\n\r\n"
            );
            stream.write_all(req.as_bytes()).await.expect("write");
            let (status, _, body) = read_raw_response(&mut stream, &mut buf, false).await;
            assert_eq!(status, 416);
            assert!(String::from_utf8_lossy(&body).contains("InvalidRange"));

            // GET 412 PreconditionFailed
            let req = format!(
                "GET /pub/{key} HTTP/1.1\r\nHost: localhost\r\nIf-Match: \"different\"\r\n\r\n"
            );
            stream.write_all(req.as_bytes()).await.expect("write");
            let (status, _, body) = read_raw_response(&mut stream, &mut buf, false).await;
            assert_eq!(status, 412);
            assert!(String::from_utf8_lossy(&body).contains("PreconditionFailed"));
        }

        // 0-byte packed GET & HEAD
        stream
            .write_all(b"GET /pub/empty-packed HTTP/1.1\r\nHost: localhost\r\n\r\n")
            .await
            .expect("write");
        let (status, head, body) = read_raw_response(&mut stream, &mut buf, false).await;
        assert_eq!(status, 200);
        assert_eq!(header_value(&head, "content-length"), Some("0"));
        assert!(body.is_empty());

        stream
            .write_all(
                b"HEAD /pub/empty-packed HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
            )
            .await
            .expect("write");
        let (status, head, body) = read_raw_response(&mut stream, &mut buf, true).await;
        assert_eq!(status, 200);
        assert_eq!(header_value(&head, "content-length"), Some("0"));
        assert!(body.is_empty());

        server.shutdown().await.expect("shutdown");
    }
}

#[tokio::test]
async fn p2_http_framing_body_bearing_keepalive_regressions() {
    let dir = tempfile::tempdir().expect("tempdir");
    let mut sc = StorageConfig::new(dir.path().to_path_buf());
    sc.packed_threshold_bytes = 256;
    let engine = Arc::new(StorageEngine::open(sc).expect("open"));
    engine.create_bucket("box", true).expect("bucket");
    engine
        .put_packed(
            "box",
            "existing",
            b"hello-world",
            "text/plain".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .expect("put");

    let config = ServerConfig {
        listen: SocketAddr::from(([127, 0, 0, 1], 0)),
        data_dir: dir.path().to_path_buf(),
        zero_copy: ZeroCopyMode::Auto,
        compact_interval_secs: 0,
        ..ServerConfig::default()
    };
    let server = start_server(config, Arc::clone(&engine))
        .await
        .expect("start server");

    // 1. HEAD with Content-Length: 5 + 5-byte body + pipelined GET -> hands off to Hyper cleanly.
    {
        let mut stream = TcpStream::connect(server.addr).await.expect("connect");
        let mut buf = Vec::new();
        stream
            .write_all(
                b"HEAD /box/existing HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nabcde\
                  GET /box/existing HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
            )
            .await
            .expect("write");
        let (s1, h1, b1) = read_raw_response(&mut stream, &mut buf, true).await;
        assert_eq!(s1, 200);
        assert_eq!(header_value(&h1, "content-length"), Some("11"));
        assert!(b1.is_empty());

        let (s2, _, b2) = read_raw_response(&mut stream, &mut buf, false).await;
        assert_eq!(s2, 200);
        assert_eq!(b2, b"hello-world");

        // Ensure no extra trailing response (pipelined GET executed exactly once).
        let mut extra = Vec::new();
        stream.read_to_end(&mut extra).await.expect("eof");
        assert!(buf.is_empty() && extra.is_empty());
    }

    // 2. GET with Transfer-Encoding: chunked (non-empty body) + pipelined GET -> 404 + 200 cleanly.
    {
        let mut stream = TcpStream::connect(server.addr).await.expect("connect");
        let mut buf = Vec::new();
        stream
            .write_all(
                b"GET /box/missing HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n\
                  5\r\nhello\r\n0\r\n\r\n\
                  GET /box/existing HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
            )
            .await
            .expect("write");
        let (s1, _, b1) = read_raw_response(&mut stream, &mut buf, false).await;
        assert_eq!(s1, 404);
        assert!(String::from_utf8_lossy(&b1).contains("NoSuchKey"));

        let (s2, _, b2) = read_raw_response(&mut stream, &mut buf, false).await;
        assert_eq!(s2, 200);
        assert_eq!(b2, b"hello-world");
    }

    // 3. Keep-alive reuse after direct body-free 404 XML error + subsequent 200 GET on same socket.
    {
        let mut stream = TcpStream::connect(server.addr).await.expect("connect");
        let mut buf = Vec::new();
        stream
            .write_all(b"GET /box/missing HTTP/1.1\r\nHost: localhost\r\n\r\n")
            .await
            .expect("write 404");
        let (s1, _, b1) = read_raw_response(&mut stream, &mut buf, false).await;
        assert_eq!(s1, 404);
        assert!(String::from_utf8_lossy(&b1).contains("NoSuchKey"));

        stream
            .write_all(
                b"GET /box/existing HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
            )
            .await
            .expect("write 200");
        let (s2, _, b2) = read_raw_response(&mut stream, &mut buf, false).await;
        assert_eq!(s2, 200);
        assert_eq!(b2, b"hello-world");
    }

    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn sendfile_mid_body_premature_eof_closes_tcp_connection() {
    let dir = tempfile::tempdir().expect("tempdir");
    let mut sc = StorageConfig::new(dir.path().to_path_buf());
    sc.packed_threshold_bytes = 0;
    sc.fd_cache_size = 0;
    let engine = Arc::new(StorageEngine::open(sc).expect("open"));
    engine.create_bucket("box", true).expect("bucket");

    let payload = vec![b'X'; 65_536];
    let meta = put_blob_direct(&engine, "box", "truncated.bin", &payload);
    let ObjectLocation::Blob { blob_id } = meta.location else {
        panic!("expected blob");
    };
    let blob_path = dir
        .path()
        .join("objects")
        .join(format!("{:02x}", blob_id[0]))
        .join(hex::encode(blob_id));

    // Also store a second healthy object to verify no second response is emitted on the broken socket.
    let _ = put_blob_direct(&engine, "box", "ok.bin", b"ok");

    // Truncate the backing blob file on disk so sendfile hits premature EOF mid-body.
    let file = OpenOptions::new()
        .write(true)
        .open(&blob_path)
        .expect("open blob");
    file.set_len(100).expect("truncate");
    drop(file);

    let config = ServerConfig {
        listen: SocketAddr::from(([127, 0, 0, 1], 0)),
        data_dir: dir.path().to_path_buf(),
        zero_copy: ZeroCopyMode::Auto,
        compact_interval_secs: 0,
        ..ServerConfig::default()
    };
    let server = start_server(config, Arc::clone(&engine))
        .await
        .expect("start server");

    let mut stream = TcpStream::connect(server.addr).await.expect("connect");
    stream
        .write_all(
            b"GET /box/truncated.bin HTTP/1.1\r\nHost: localhost\r\n\r\n\
              GET /box/ok.bin HTTP/1.1\r\nHost: localhost\r\n\r\n",
        )
        .await
        .expect("write");

    let mut received = Vec::new();
    tokio::time::timeout(Duration::from_secs(5), stream.read_to_end(&mut received))
        .await
        .expect("connection must close promptly on premature EOF")
        .expect("read to end");

    let header_end = received
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .expect("response headers")
        + 4;
    let body = &received[header_end..];
    assert_eq!(body.len(), 100);
    assert!(body.iter().all(|&b| b == b'X'));

    server.shutdown().await.expect("shutdown");
}

fn run_soko_cli(data_dir: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_soko-server"))
        .args(["--data-dir", data_dir.to_str().expect("utf8 path")])
        .args(args)
        .output()
        .expect("run soko cli")
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn packed_compaction_reader_pin_cli_verify_compact_and_threshold_zero() {
    let dir = tempfile::tempdir().expect("tempdir");
    let data_dir = dir.path().to_path_buf();

    // 1. Open packed store, write/overwrite/delete to exceed dead-byte ratio, pin old reader across compaction.
    let mut sc = StorageConfig::new(data_dir.clone());
    sc.packed_threshold_bytes = 4096;
    sc.segment_max_bytes = 2048;
    sc.fd_cache_size = 16;
    let engine = Arc::new(StorageEngine::open(sc).expect("open"));
    engine.create_bucket("pack", false).expect("bucket");

    let old_bytes = vec![b'O'; 512];
    let new_bytes = vec![b'N'; 512];
    let keep_bytes = vec![b'K'; 256];

    let old_meta = engine
        .put_packed(
            "pack",
            "victim",
            &old_bytes,
            "application/octet-stream".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .expect("put victim");
    let ObjectLocation::Packed {
        segment_id: old_seg_id,
        ..
    } = old_meta.location
    else {
        panic!("expected packed");
    };
    engine
        .put_packed(
            "pack",
            "survivor",
            &keep_bytes,
            "application/octet-stream".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .expect("put survivor");
    engine
        .put_packed(
            "pack",
            "dead1",
            &vec![b'D'; 600],
            "application/octet-stream".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .expect("put dead1");

    // Hold an active streaming reader on old generation BEFORE overwriting/deleting & compacting.
    let pinned_old = engine
        .get_pinned("pack", "victim")
        .expect("pin")
        .expect("exists");
    let opened_old = engine
        .open_reader_async(&pinned_old)
        .await
        .expect("open old reader");

    // Overwrite victim and delete dead1 so old_seg_id has >50% dead bytes.
    engine
        .put_packed(
            "pack",
            "victim",
            &new_bytes,
            "application/octet-stream".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .expect("overwrite victim");
    engine
        .delete_object("pack", "dead1", |_| Ok(()))
        .expect("delete dead1");

    let report = engine
        .run_compaction(
            &CompactOptions {
                min_dead_ratio: 0.5,
                force: false,
                seal_active: true,
            },
            None,
        )
        .expect("run compaction");
    assert!(report.segments_compacted >= 1);
    assert!(report.segments_retired >= 1);

    // Active reader on old generation still reads exact old bytes.
    let read_old = engine
        .read_slice_single_block_with_reader(&opened_old, 0, old_bytes.len() as u64)
        .expect("read pinned old");
    assert_eq!(read_old.as_ref(), old_bytes.as_slice());

    // Retired segment cannot be unlinked while reader is pinned; once dropped + GC, it is unlinked.
    let old_seg_path = data_dir
        .join("segments")
        .join(format!("seg-{old_seg_id:08}.dat"));
    drop(opened_old);
    drop(pinned_old);
    engine.run_gc().expect("gc");
    assert!(
        !old_seg_path.exists(),
        "retired segment {old_seg_path:?} should be unlinked after reader drops"
    );

    // Also write one large blob so verify checks both packed + blob objects.
    let _ = put_blob_direct(&engine, "pack", "big.blob", &vec![b'B'; 5000]);

    // 2. While engine/server holds metadata.db, `soko verify` exits 1 with lock error.
    let locked_verify = run_soko_cli(&data_dir, &["verify"]);
    assert_eq!(locked_verify.status.code(), Some(1));

    // Drop engine so DB lock is released.
    drop(engine);

    // 3. Clean packed + blob store: `soko verify` exits 0.
    let clean_verify = run_soko_cli(&data_dir, &["verify"]);
    assert_eq!(
        clean_verify.status.code(),
        Some(0),
        "stderr={}",
        String::from_utf8_lossy(&clean_verify.stderr)
    );

    // 4. Restart with packed_threshold_bytes = 0: previously packed objects readable, new small writes use blobs.
    {
        let mut sc0 = StorageConfig::new(data_dir.clone());
        sc0.packed_threshold_bytes = 0;
        let engine0 = Arc::new(StorageEngine::open(sc0).expect("reopen threshold 0"));
        let surv = engine0
            .get_pinned("pack", "survivor")
            .expect("get survivor")
            .expect("exists");
        assert!(matches!(surv.meta.location, ObjectLocation::Packed { .. }));
        let r = engine0.open_reader_async(&surv).await.expect("open surv");
        let got = engine0
            .read_slice_single_block_with_reader(&r, 0, keep_bytes.len() as u64)
            .expect("read surv");
        assert_eq!(got.as_ref(), keep_bytes.as_slice());

        // New small write via blob path (as server does when packed_threshold == 0).
        let tiny = put_blob_direct(&engine0, "pack", "tiny-blob", b"tiny");
        assert!(matches!(tiny.location, ObjectLocation::Blob { .. }));
    }

    // 5. Offline `soko compact --force` reclaims dead packed bytes and exits 0, followed by `soko verify` exiting 0.
    {
        let mut sc2 = StorageConfig::new(data_dir.clone());
        sc2.packed_threshold_bytes = 4096;
        let engine2 = StorageEngine::open(sc2).expect("reopen packed");
        engine2
            .put_packed(
                "pack",
                "ephemeral",
                &vec![b'E'; 400],
                "application/octet-stream".into(),
                BTreeMap::new(),
                None,
                |_| Ok(()),
            )
            .expect("put ephemeral");
        engine2
            .delete_object("pack", "ephemeral", |_| Ok(()))
            .expect("delete ephemeral");
    }
    let compact_out = run_soko_cli(&data_dir, &["compact", "--force"]);
    assert_eq!(
        compact_out.status.code(),
        Some(0),
        "stderr={}",
        String::from_utf8_lossy(&compact_out.stderr)
    );
    let post_compact_verify = run_soko_cli(&data_dir, &["verify"]);
    assert_eq!(
        post_compact_verify.status.code(),
        Some(0),
        "stderr={}",
        String::from_utf8_lossy(&post_compact_verify.stderr)
    );

    // 6. Trailing-tail segment: `soko verify` exits 1 WITHOUT mutating/truncating the segment file.
    let seg_file = fs::read_dir(data_dir.join("segments"))
        .expect("read segments dir")
        .filter_map(Result::ok)
        .map(|e| e.path())
        .find(|p| p.extension().is_some_and(|e| e == "dat"))
        .expect("at least one segment file");
    let mut f = OpenOptions::new()
        .append(true)
        .open(&seg_file)
        .expect("open seg");
    f.write_all(&[0xAB; 32]).expect("append tail");
    drop(f);
    let len_with_tail = fs::metadata(&seg_file).expect("meta").len();

    let tail_verify = run_soko_cli(&data_dir, &["verify"]);
    assert_eq!(tail_verify.status.code(), Some(1));
    assert_eq!(
        fs::metadata(&seg_file).expect("meta after verify").len(),
        len_with_tail,
        "soko verify must not mutate or truncate trailing-tail segment"
    );
}

#[tokio::test]
async fn copy_object_fast_clone_and_streaming_fallback() {
    let dir = tempfile::tempdir().expect("tempdir");
    let mut sc = StorageConfig::new(dir.path().to_path_buf());
    sc.packed_threshold_bytes = 1024;
    let engine = Arc::new(StorageEngine::open(sc).expect("open"));

    let mut config = ServerConfig {
        listen: SocketAddr::from(([127, 0, 0, 1], 0)),
        data_dir: dir.path().to_path_buf(),
        packed_threshold: 1024,
        compact_interval_secs: 0,
        ..ServerConfig::default()
    };
    config.keys.insert("test-key".into(), admin_key());
    let server = start_server(config, Arc::clone(&engine))
        .await
        .expect("server");
    let client = build_client(server.addr);

    let bucket = BucketName::new("cp-bucket").expect("bucket");
    client.create_bucket(&bucket).await.expect("create bucket");

    // 1. Large single-part blob -> fast CopyObject clone.
    let large_data: Vec<u8> = (0..4096).map(|i| (i % 251) as u8).collect();
    let k_blob = ObjectKey::new("src-blob").expect("k");
    let k_blob_copy = ObjectKey::new("dst-blob").expect("k");
    client
        .put_object(&bucket, &k_blob, Bytes::from(large_data.clone()))
        .await
        .expect("put blob");
    assert!(matches!(
        engine
            .get_pinned("cp-bucket", "src-blob")
            .unwrap()
            .unwrap()
            .meta
            .location,
        ObjectLocation::Blob { .. }
    ));
    client
        .copy_object(&bucket, &k_blob, &bucket, &k_blob_copy)
        .await
        .expect("copy blob");
    assert_eq!(
        client.get_object(&bucket, &k_blob_copy).await.expect("get"),
        large_data
    );

    // 2. Small packed source -> CopyObject streaming fallback.
    let small_data = Bytes::from_static(b"small-packed-source-bytes");
    let k_packed = ObjectKey::new("src-packed").expect("k");
    let k_packed_copy = ObjectKey::new("dst-packed").expect("k");
    client
        .put_object(&bucket, &k_packed, small_data.clone())
        .await
        .expect("put packed");
    assert!(matches!(
        engine
            .get_pinned("cp-bucket", "src-packed")
            .unwrap()
            .unwrap()
            .meta
            .location,
        ObjectLocation::Packed { .. }
    ));
    client
        .copy_object(&bucket, &k_packed, &bucket, &k_packed_copy)
        .await
        .expect("copy packed");
    assert_eq!(
        client
            .get_object(&bucket, &k_packed_copy)
            .await
            .expect("get"),
        small_data
    );

    // 3. Multipart source (ETag ends with -2) -> CopyObject streaming fallback (recomputes single-part MD5 ETag).
    let mp_data: Vec<u8> = (0..(5 * 1024 * 1024 + 32))
        .map(|i| (i % 199) as u8)
        .collect();
    let mp_file = dir.path().join("mp.bin");
    tokio::fs::write(&mp_file, &mp_data)
        .await
        .expect("write mp");
    let k_mp = ObjectKey::new("src-mp").expect("k");
    let k_mp_copy = ObjectKey::new("dst-mp").expect("k");
    client
        .upload_file(
            &mp_file,
            &bucket,
            &k_mp,
            &UploadOptions {
                part_size: 5 * 1024 * 1024,
                multipart_threshold: 4 * 1024 * 1024,
                concurrency: 2,
                ..UploadOptions::default()
            },
        )
        .await
        .expect("upload mp");
    assert!(
        client
            .head_object(&bucket, &k_mp)
            .await
            .expect("head mp")
            .etag
            .expect("etag")
            .opaque_tag
            .ends_with("-2")
    );
    client
        .copy_object(&bucket, &k_mp, &bucket, &k_mp_copy)
        .await
        .expect("copy mp");
    let copied_head = client
        .head_object(&bucket, &k_mp_copy)
        .await
        .expect("head mp copy");
    assert!(
        !copied_head
            .etag
            .expect("copy etag")
            .opaque_tag
            .contains('-'),
        "copied multipart object should have single-part ETag"
    );
    assert_eq!(
        client
            .get_object(&bucket, &k_mp_copy)
            .await
            .expect("get mp"),
        mp_data
    );

    server.shutdown().await.expect("shutdown");
}

#[test]
fn p2_fd_pool_progress_server_saturation_regression() {
    for fd_cache_size in [0usize, 1usize] {
        let rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .max_blocking_threads(1)
            .enable_all()
            .build()
            .expect("build 1-blocking-thread runtime");

        rt.block_on(async move {
            let dir = tempfile::tempdir().expect("tempdir");
            let mut sc = StorageConfig::new(dir.path().to_path_buf());
            sc.packed_threshold_bytes = 0;
            sc.fd_cache_size = fd_cache_size;
            sc.max_concurrent_reads = 1;
            sc.inline_read_threshold = 0;
            let engine = Arc::new(StorageEngine::open(sc).expect("open"));
            engine.create_bucket("sat", false).expect("bucket");

            let payload: Vec<u8> = (0..524_288).map(|i| (i % 251) as u8).collect();
            let _ = put_blob_direct(&engine, "sat", "stream.bin", &payload);

            let mut config = ServerConfig {
                listen: SocketAddr::from(([127, 0, 0, 1], 0)),
                data_dir: dir.path().to_path_buf(),
                inline_read_threshold: 0,
                zero_copy: ZeroCopyMode::Off,
                compact_interval_secs: 0,
                ..ServerConfig::default()
            };
            config.keys.insert("test-key".into(), admin_key());
            let server = start_server(config, Arc::clone(&engine))
                .await
                .expect("start server");
            let client = build_client(server.addr);
            let bucket = BucketName::new("sat").expect("bucket");
            let key = ObjectKey::new("stream.bin").expect("key");

            // Start stream 1 and read one frame so it holds the sole read permit.
            let mut resp1 = client
                .get_object_stream(&bucket, &key)
                .await
                .expect("stream 1 start");
            let mut data1 = Vec::with_capacity(payload.len());
            if let Some(frame) = resp1.body.frame().await
                && let Ok(chunk) = frame.expect("frame 1").into_data()
            {
                data1.extend_from_slice(&chunk);
            }

            // Spawn queued stream 2 while stream 1 is still active, then drain both concurrently.
            let client2 = client.clone();
            let b2 = bucket.clone();
            let k2 = key.clone();
            let task2 = tokio::spawn(async move { client2.get_object(&b2, &k2).await });

            // Give stream 2 a moment to enter the read wait queue.
            tokio::time::sleep(Duration::from_millis(50)).await;

            let drain1 = async {
                while let Some(frame) = resp1.body.frame().await {
                    if let Ok(chunk) = frame.expect("frame").into_data() {
                        data1.extend_from_slice(&chunk);
                    }
                }
                data1
            };

            let (got1, got2) = tokio::time::timeout(Duration::from_secs(10), async {
                let d1 = drain1.await;
                let d2 = task2.await.expect("join 2").expect("get 2");
                (d1, d2)
            })
            .await
            .expect("overlapping streaming GETs must not deadlock with 1 blocking thread");

            assert_eq!(got1, payload, "fd_cache_size={fd_cache_size}");
            assert_eq!(got2, payload, "fd_cache_size={fd_cache_size}");

            server.shutdown().await.expect("shutdown");
        });
    }
}
