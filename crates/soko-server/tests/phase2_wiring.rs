use std::{collections::BTreeMap, io::Cursor, net::SocketAddr, sync::Arc, time::Duration};

use image::{ImageBuffer, ImageFormat, Rgba};
use soko_server::{
    config::{ServerConfig, ZeroCopyMode},
    server::start_server,
};
use soko_storage::{DerivedSource, ObjectLocation, StorageConfig, StorageEngine};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
};

async fn read_http_response(stream: &mut TcpStream, buf: &mut Vec<u8>) -> (u16, String, Vec<u8>) {
    let header_end = loop {
        if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break pos + 4;
        }
        let mut tmp = [0u8; 4096];
        let n = stream.read(&mut tmp).await.expect("read");
        assert!(n > 0, "unexpected EOF waiting for headers");
        buf.extend_from_slice(&tmp[..n]);
    };
    let head_str = std::str::from_utf8(&buf[..header_end - 4])
        .expect("utf8 headers")
        .to_owned();
    let status: u16 = head_str
        .lines()
        .next()
        .expect("status line")
        .split_whitespace()
        .nth(1)
        .expect("status code")
        .parse()
        .expect("u16 status");
    let content_length: usize = head_str
        .lines()
        .skip(1)
        .find_map(|line| {
            let (name, value) = line.split_once(':')?;
            name.eq_ignore_ascii_case("content-length")
                .then(|| value.trim().parse().ok())
                .flatten()
        })
        .unwrap_or(0);
    buf.drain(..header_end);
    while buf.len() < content_length {
        let mut tmp = [0u8; 4096];
        let n = stream.read(&mut tmp).await.expect("read body");
        assert!(n > 0, "unexpected EOF waiting for body");
        buf.extend_from_slice(&tmp[..n]);
    }
    let body = buf.drain(..content_length).collect();
    (status, head_str, body)
}

#[tokio::test]
async fn fast_read_pipelining_keepalive_and_provenance() {
    let dir = tempfile::tempdir().expect("tempdir");
    let mut sc = StorageConfig::new(dir.path().to_path_buf());
    sc.packed_threshold_bytes = 64;
    let engine = Arc::new(StorageEngine::open(sc).expect("open"));
    engine.create_bucket("public", true).expect("public bucket");
    engine
        .create_bucket("private", false)
        .expect("private bucket");
    let private_id = engine.head_bucket("private").expect("head").bucket_id;

    // Small packed object, 0-byte object, and cross-bucket derived object in public bucket.
    let small = engine
        .put_packed(
            "public",
            "hello.txt",
            b"0123456789",
            "text/plain".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .expect("put small");
    assert!(matches!(small.location, ObjectLocation::Packed { .. }));

    engine
        .put_packed(
            "public",
            "empty.txt",
            b"",
            "text/plain".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .expect("put empty");

    let derived = engine
        .put_packed(
            "public",
            "derived.txt",
            b"secret-thumb",
            "text/plain".into(),
            BTreeMap::new(),
            Some(DerivedSource {
                src_bucket: "private".into(),
                src_bucket_id: private_id,
                src_key: "doc.txt".into(),
                src_generation: 1,
            }),
            |_| Ok(()),
        )
        .expect("put derived");

    let mut config = ServerConfig {
        listen: SocketAddr::from(([127, 0, 0, 1], 0)),
        data_dir: dir.path().to_path_buf(),
        zero_copy: ZeroCopyMode::Auto,
        compact_interval_secs: 0,
        ..ServerConfig::default()
    };
    config.derivatives.enabled = false;
    let server = start_server(config, Arc::clone(&engine))
        .await
        .expect("start server");

    let mut stream = TcpStream::connect(server.addr).await.expect("connect");
    let mut buf = Vec::new();

    // Send 4 pipelined requests in one write: full GET, Range GET, 0-byte GET, 304 GET.
    let pipelined = format!(
        "GET /public/hello.txt HTTP/1.1\r\nHost: localhost\r\n\r\n\
         GET /public/hello.txt HTTP/1.1\r\nHost: localhost\r\nRange: bytes=2-5\r\n\r\n\
         GET /public/empty.txt HTTP/1.1\r\nHost: localhost\r\n\r\n\
         GET /public/hello.txt HTTP/1.1\r\nHost: localhost\r\nIf-None-Match: {}\r\n\r\n",
        small.etag
    );
    stream
        .write_all(pipelined.as_bytes())
        .await
        .expect("write pipelined");

    let (status, _, body) = read_http_response(&mut stream, &mut buf).await;
    assert_eq!(status, 200);
    assert_eq!(body, b"0123456789");

    let (status, _, body) = read_http_response(&mut stream, &mut buf).await;
    assert_eq!(status, 206);
    assert_eq!(body, b"2345");

    let (status, _, body) = read_http_response(&mut stream, &mut buf).await;
    assert_eq!(status, 200);
    assert!(body.is_empty());

    let (status, _, body) = read_http_response(&mut stream, &mut buf).await;
    assert_eq!(status, 304);
    assert!(body.is_empty());

    // Unconditional cross-bucket provenance check on fast path (even with matching If-None-Match).
    let req = format!(
        "GET /public/derived.txt HTTP/1.1\r\nHost: localhost\r\nIf-None-Match: {}\r\n\r\n",
        derived.etag
    );
    stream.write_all(req.as_bytes()).await.expect("write");
    let (status, _, body) = read_http_response(&mut stream, &mut buf).await;
    assert_eq!(status, 403);
    assert!(
        std::str::from_utf8(&body)
            .expect("utf8")
            .contains("AccessDenied")
    );

    // Same keep-alive connection seamlessly hands off a non-object route (HEAD bucket) to Hyper.
    stream
        .write_all(b"HEAD /public HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
        .await
        .expect("write handoff");
    let (status, _, body) = read_http_response(&mut stream, &mut buf).await;
    assert_eq!(status, 200);
    assert!(body.is_empty());

    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn packed_put_and_derivative_worker_end_to_end() {
    let dir = tempfile::tempdir().expect("tempdir");
    let mut sc = StorageConfig::new(dir.path().to_path_buf());
    sc.packed_threshold_bytes = 2048;
    sc.derivatives_enabled = true;
    let engine = Arc::new(StorageEngine::open(sc).expect("open"));
    engine.create_bucket("media", false).expect("bucket");

    let mut config = ServerConfig {
        listen: SocketAddr::from(([127, 0, 0, 1], 0)),
        data_dir: dir.path().to_path_buf(),
        packed_threshold: 2048,
        compact_interval_secs: 0,
        allow_unsigned_payload: true,
        ..ServerConfig::default()
    };
    config.add_bootstrap_key("testkey".into(), "testsecret".into());
    config.derivatives.enabled = true;
    config.derivatives.thumbnail_sizes = vec![16];

    let server = start_server(config, Arc::clone(&engine))
        .await
        .expect("start server");

    let endpoint = soko_s3_core::types::EndpointConfig {
        endpoint_url: format!("http://{}", server.addr),
        region: "us-east-1".into(),
        addressing: soko_s3_core::types::AddressingMode::PathStyle,
    };
    let client = soko_client::SokoClientBuilder::new(endpoint)
        .credentials(soko_s3_core::types::Credentials {
            access_key_id: "testkey".into(),
            secret_access_key: "testsecret".into(),
            session_token: None,
        })
        .build()
        .expect("client");

    // 1. Small PNG (< packed_threshold) stored packed and triggers derivative worker.
    let img: ImageBuffer<Rgba<u8>, Vec<u8>> =
        ImageBuffer::from_pixel(24, 24, Rgba([10, 200, 100, 255]));
    let mut png = Cursor::new(Vec::new());
    img.write_to(&mut png, ImageFormat::Png).expect("png");
    let png_bytes = png.into_inner();
    assert!(png_bytes.len() < 2048);

    let bucket = soko_s3_core::types::BucketName::new("media").expect("bucket");
    let small_key = soko_s3_core::types::ObjectKey::new("small.png").expect("key");
    client
        .put_object(&bucket, &small_key, png_bytes.into())
        .await
        .expect("put small png");
    let pinned_small = engine
        .get_pinned("media", "small.png")
        .expect("get")
        .expect("exists");
    assert!(matches!(
        pinned_small.meta.location,
        ObjectLocation::Packed { .. }
    ));

    // 2. Large object (>= packed_threshold) stored as blob.
    let big = vec![b'x'; 4096];
    let big_key = soko_s3_core::types::ObjectKey::new("big.bin").expect("key");
    client
        .put_object(&bucket, &big_key, big.into())
        .await
        .expect("put big");
    let pinned_big = engine
        .get_pinned("media", "big.bin")
        .expect("get")
        .expect("exists");
    assert!(matches!(
        pinned_big.meta.location,
        ObjectLocation::Blob { .. }
    ));

    // 3. Wait for background derivative worker to publish WebP thumbnail.
    let mut found = false;
    for _ in 0..50 {
        if engine
            .get_pinned("media", "_soko_derived/small.png/thumb_16.webp")
            .expect("get")
            .is_some()
        {
            found = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(found, "expected derivative thumbnail to be generated");

    server.shutdown().await.expect("shutdown");
}
