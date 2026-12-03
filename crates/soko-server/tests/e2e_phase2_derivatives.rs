use std::{
    io::Cursor,
    net::SocketAddr,
    path::PathBuf,
    sync::Arc,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use bytes::Bytes;
use http::Method;
use image::{DynamicImage, GenericImageView, ImageFormat, RgbImage};
use sha2::{Digest, Sha256};
use soko_client::{
    AsyncTransport, SokoClient, SokoClientBuilder, TransportRequest, transport::HyperTransport,
};
use soko_s3_core::{
    sigv4::{PayloadHashMode, sign_request},
    types::{
        AddressingMode, BucketName, BucketScope, Capabilities, Credentials, EndpointConfig,
        HttpRequestHead, HttpResponseHead, KeyEntry, ObjectKey, Timestamp,
    },
};
use soko_server::{
    config::{ServerConfig, ZeroCopyMode},
    server::start_server,
};
use soko_storage::{StorageConfig, StorageEngine};

fn key_entry(id: &str, secret: &str, scope: BucketScope, caps: Capabilities) -> KeyEntry {
    KeyEntry {
        access_key_id: id.into(),
        secret_access_key: secret.into(),
        caps,
        scope,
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

fn build_client(addr: SocketAddr, id: &str, secret: &str) -> SokoClient {
    SokoClientBuilder::new(EndpointConfig {
        endpoint_url: format!("http://{addr}"),
        region: "us-east-1".into(),
        addressing: AddressingMode::PathStyle,
    })
    .credentials(Credentials {
        access_key_id: id.into(),
        secret_access_key: secret.into(),
        session_token: None,
    })
    .build()
    .expect("client")
}

async fn signed_wire(
    addr: SocketAddr,
    id: &str,
    secret: &str,
    method: Method,
    path: &str,
    extra_headers: &[(&str, &str)],
) -> (HttpResponseHead, Bytes) {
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

fn encode_image(format: ImageFormat, w: u32, h: u32) -> Vec<u8> {
    let mut cursor = Cursor::new(Vec::new());
    DynamicImage::ImageRgb8(RgbImage::from_pixel(w, h, image::Rgb([30, 140, 210])))
        .write_to(&mut cursor, format)
        .expect("encode image");
    cursor.into_inner()
}

fn minimal_pdf() -> Vec<u8> {
    let mut data = b"%PDF-1.4\n".to_vec();
    let mut offsets = Vec::new();
    for object in [
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Resources << >> >>",
    ] {
        offsets.push(data.len());
        data.extend_from_slice(format!("{} 0 obj\n{}\nendobj\n", offsets.len(), object).as_bytes());
    }
    let xref = data.len();
    data.extend_from_slice(b"xref\n0 4\n0000000000 65535 f \n");
    for offset in offsets {
        data.extend_from_slice(format!("{offset:010} 00000 n \n").as_bytes());
    }
    data.extend_from_slice(
        format!("trailer\n<< /Size 4 /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n").as_bytes(),
    );
    data
}

async fn wait_for_object(engine: &StorageEngine, bucket: &str, key: &str) -> bool {
    for _ in 0..100 {
        if engine
            .get_pinned(bucket, key)
            .expect("get_pinned")
            .is_some()
        {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    false
}

#[tokio::test]
async fn same_bucket_reserved_prefix_thumbnails_collision_and_recursion() {
    let dir = tempfile::tempdir().expect("tempdir");
    let mut sc = StorageConfig::new(dir.path().to_path_buf());
    sc.derivatives_enabled = true;
    sc.packed_threshold_bytes = 65_536;
    let engine = Arc::new(StorageEngine::open(sc).expect("open"));
    engine.create_bucket("photos", false).expect("bucket");

    let mut config = ServerConfig {
        listen: SocketAddr::from(([127, 0, 0, 1], 0)),
        data_dir: dir.path().to_path_buf(),
        compact_interval_secs: 0,
        ..ServerConfig::default()
    };
    config.add_bootstrap_key("admin".into(), "secret".into());
    config.derivatives.enabled = true;
    config.derivatives.target_bucket = None;
    config.derivatives.prefix = "_soko_derived/".into();
    config.derivatives.thumbnail_sizes = vec![256, 512];

    let server = start_server(config, Arc::clone(&engine))
        .await
        .expect("start server");
    let client = build_client(server.addr, "admin", "secret");
    let bucket = BucketName::new("photos").expect("bucket");

    // Pre-create an ordinary object at the colliding derivative key for pic.png's 256px thumb.
    let colliding_key = ObjectKey::new("_soko_derived/pic.png/thumb_256.webp").expect("key");
    let user_owned = Bytes::from_static(b"ordinary-user-object-must-not-be-overwritten");
    client
        .put_object(&bucket, &colliding_key, user_owned.clone())
        .await
        .expect("put colliding");
    let colliding_etag = client
        .head_object(&bucket, &colliding_key)
        .await
        .expect("head colliding")
        .etag
        .expect("etag");

    // Upload PNG and JPEG sources.
    let png_bytes = Bytes::from(encode_image(ImageFormat::Png, 600, 300));
    let jpg_bytes = Bytes::from(encode_image(ImageFormat::Jpeg, 600, 300));
    let png_key = ObjectKey::new("pic.png").expect("png key");
    let jpg_key = ObjectKey::new("pic.jpg").expect("jpg key");

    client
        .put_object(&bucket, &png_key, png_bytes.clone())
        .await
        .expect("put png");
    client
        .put_object(&bucket, &jpg_key, jpg_bytes.clone())
        .await
        .expect("put jpg");

    let png_etag = client
        .head_object(&bucket, &png_key)
        .await
        .expect("head png")
        .etag
        .expect("png etag");
    let jpg_etag = client
        .head_object(&bucket, &jpg_key)
        .await
        .expect("head jpg")
        .etag
        .expect("jpg etag");

    // Wait for worker outputs.
    assert!(wait_for_object(&engine, "photos", "_soko_derived/pic.png/thumb_512.webp").await);
    assert!(wait_for_object(&engine, "photos", "_soko_derived/pic.jpg/thumb_256.webp").await);
    assert!(wait_for_object(&engine, "photos", "_soko_derived/pic.jpg/thumb_512.webp").await);

    // Originals untouched (bytes & ETag).
    assert_eq!(
        client.get_object(&bucket, &png_key).await.expect("get png"),
        png_bytes
    );
    assert_eq!(
        client
            .head_object(&bucket, &png_key)
            .await
            .unwrap()
            .etag
            .unwrap(),
        png_etag
    );
    assert_eq!(
        client.get_object(&bucket, &jpg_key).await.expect("get jpg"),
        jpg_bytes
    );
    assert_eq!(
        client
            .head_object(&bucket, &jpg_key)
            .await
            .unwrap()
            .etag
            .unwrap(),
        jpg_etag
    );

    // Generated WebP thumbnails have expected dimensions.
    for (k, expected_dims) in [
        ("_soko_derived/pic.jpg/thumb_256.webp", (256, 128)),
        ("_soko_derived/pic.jpg/thumb_512.webp", (512, 256)),
        ("_soko_derived/pic.png/thumb_512.webp", (512, 256)),
    ] {
        let data = client
            .get_object(&bucket, &ObjectKey::new(k).expect("k"))
            .await
            .expect("get thumb");
        let img = image::load_from_memory_with_format(&data, ImageFormat::WebP).expect("webp");
        assert_eq!(img.dimensions(), expected_dims);
    }

    // Pre-existing ordinary object at colliding key was NOT overwritten (bytes & ETag preserved).
    assert_eq!(
        client
            .get_object(&bucket, &colliding_key)
            .await
            .expect("get colliding"),
        user_owned
    );
    assert_eq!(
        client
            .head_object(&bucket, &colliding_key)
            .await
            .unwrap()
            .etag
            .unwrap(),
        colliding_etag
    );

    // Recursion guard: manually uploading an image under _soko_derived/ produces no nested derivative.
    let manual_key = ObjectKey::new("_soko_derived/manual.png").expect("manual");
    client
        .put_object(&bucket, &manual_key, png_bytes)
        .await
        .expect("put manual");
    tokio::time::sleep(Duration::from_millis(200)).await;
    let nested_xml = String::from_utf8(
        client
            .list_objects_v2(&bucket, "_soko_derived/_soko_derived/")
            .await
            .expect("list nested")
            .to_vec(),
    )
    .expect("utf8");
    assert!(
        !nested_xml.contains("<Key>"),
        "recursion guard failed: {nested_xml}"
    );

    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn pdf_linearization_with_qpdf_and_missing_binary() {
    let pdf_bytes = Bytes::from(minimal_pdf());

    // 1. Default `qpdf` on PATH -> produces linearized.pdf if qpdf is installed.
    let qpdf_available = std::process::Command::new("qpdf")
        .arg("--version")
        .output()
        .is_ok_and(|o| o.status.success());
    if qpdf_available {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut sc = StorageConfig::new(dir.path().to_path_buf());
        sc.derivatives_enabled = true;
        let engine = Arc::new(StorageEngine::open(sc).expect("open"));
        engine.create_bucket("docs", false).expect("bucket");

        let mut config = ServerConfig {
            listen: SocketAddr::from(([127, 0, 0, 1], 0)),
            data_dir: dir.path().to_path_buf(),
            compact_interval_secs: 0,
            ..ServerConfig::default()
        };
        config.add_bootstrap_key("admin".into(), "secret".into());
        config.derivatives.enabled = true;
        config.derivatives.qpdf_bin = PathBuf::from("qpdf");

        let server = start_server(config, Arc::clone(&engine))
            .await
            .expect("server");
        let client = build_client(server.addr, "admin", "secret");
        let bucket = BucketName::new("docs").expect("bucket");
        let key = ObjectKey::new("sample.pdf").expect("key");

        client
            .put_object(&bucket, &key, pdf_bytes.clone())
            .await
            .expect("put pdf");
        let orig_etag = client
            .head_object(&bucket, &key)
            .await
            .unwrap()
            .etag
            .unwrap();

        assert!(
            wait_for_object(&engine, "docs", "_soko_derived/sample.pdf/linearized.pdf").await,
            "expected linearized.pdf to be generated by qpdf"
        );
        let lin_key = ObjectKey::new("_soko_derived/sample.pdf/linearized.pdf").expect("lin key");
        let (lin_head, _) = signed_wire(
            server.addr,
            "admin",
            "secret",
            Method::HEAD,
            "/docs/_soko_derived/sample.pdf/linearized.pdf",
            &[],
        )
        .await;
        assert_eq!(lin_head.status, 200);
        assert!(
            lin_head
                .headers
                .iter()
                .any(|(k, v)| k.eq_ignore_ascii_case("content-type") && v == "application/pdf"),
            "expected application/pdf content-type header"
        );
        let lin_bytes = client.get_object(&bucket, &lin_key).await.expect("get lin");
        assert!(lin_bytes.starts_with(b"%PDF-"));

        // Original PDF untouched.
        assert_eq!(client.get_object(&bucket, &key).await.unwrap(), pdf_bytes);
        assert_eq!(
            client
                .head_object(&bucket, &key)
                .await
                .unwrap()
                .etag
                .unwrap(),
            orig_etag
        );

        server.shutdown().await.expect("shutdown");
    }

    // 2. Nonexistent --qpdf-bin -> gracefully skips, original PDF untouched.
    {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut sc = StorageConfig::new(dir.path().to_path_buf());
        sc.derivatives_enabled = true;
        let engine = Arc::new(StorageEngine::open(sc).expect("open"));
        engine.create_bucket("docs", false).expect("bucket");

        let mut config = ServerConfig {
            listen: SocketAddr::from(([127, 0, 0, 1], 0)),
            data_dir: dir.path().to_path_buf(),
            compact_interval_secs: 0,
            ..ServerConfig::default()
        };
        config.add_bootstrap_key("admin".into(), "secret".into());
        config.derivatives.enabled = true;
        config.derivatives.qpdf_bin = PathBuf::from("/nonexistent/soko-no-qpdf");

        let server = start_server(config, Arc::clone(&engine))
            .await
            .expect("server");
        let client = build_client(server.addr, "admin", "secret");
        let bucket = BucketName::new("docs").expect("bucket");
        let key = ObjectKey::new("sample.pdf").expect("key");

        client
            .put_object(&bucket, &key, pdf_bytes.clone())
            .await
            .expect("put pdf");
        tokio::time::sleep(Duration::from_millis(200)).await;
        assert!(
            engine
                .get_pinned("docs", "_soko_derived/sample.pdf/linearized.pdf")
                .expect("get")
                .is_none()
        );
        assert_eq!(client.get_object(&bucket, &key).await.unwrap(), pdf_bytes);

        server.shutdown().await.expect("shutdown");
    }
}

#[tokio::test]
async fn dedicated_bucket_audience_containment_fails_closed() {
    let png = Bytes::from(encode_image(ImageFormat::Png, 300, 300));

    // Case 1: private `src` + public `dst` -> publication fails closed.
    {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut sc = StorageConfig::new(dir.path().to_path_buf());
        sc.derivatives_enabled = true;
        let engine = Arc::new(StorageEngine::open(sc).expect("open"));
        engine.create_bucket("src", false).expect("src");
        engine.create_bucket("dst", true).expect("public dst");

        let mut config = ServerConfig {
            listen: SocketAddr::from(([127, 0, 0, 1], 0)),
            data_dir: dir.path().to_path_buf(),
            compact_interval_secs: 0,
            ..ServerConfig::default()
        };
        config.add_bootstrap_key("admin".into(), "secret".into());
        config.derivatives.enabled = true;
        config.derivatives.target_bucket = Some("dst".into());
        config.derivatives.thumbnail_sizes = vec![128];

        let server = start_server(config, Arc::clone(&engine))
            .await
            .expect("server");
        let client = build_client(server.addr, "admin", "secret");
        client
            .put_object(
                &BucketName::new("src").unwrap(),
                &ObjectKey::new("secret.png").unwrap(),
                png.clone(),
            )
            .await
            .expect("put");
        tokio::time::sleep(Duration::from_millis(250)).await;
        assert!(
            engine
                .get_pinned("dst", "src/secret.png/thumb_128.webp")
                .unwrap()
                .is_none(),
            "derivative must not be published into public dst from private src"
        );
        server.shutdown().await.expect("shutdown");
    }

    // Case 2: private `src` + private `dst`, but a key has read access to `dst` only -> fails closed.
    {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut sc = StorageConfig::new(dir.path().to_path_buf());
        sc.derivatives_enabled = true;
        let engine = Arc::new(StorageEngine::open(sc).expect("open"));
        engine.create_bucket("src", false).expect("src");
        engine.create_bucket("dst", false).expect("dst");

        let mut config = ServerConfig {
            listen: SocketAddr::from(([127, 0, 0, 1], 0)),
            data_dir: dir.path().to_path_buf(),
            compact_interval_secs: 0,
            ..ServerConfig::default()
        };
        config.add_bootstrap_key("admin".into(), "secret".into());
        config.keys.insert(
            "dst-only".into(),
            key_entry(
                "dst-only",
                "dst-secret",
                BucketScope::AllowList(vec!["dst".into()]),
                Capabilities {
                    can_read: true,
                    can_list: true,
                    ..Capabilities::default()
                },
            ),
        );
        config.derivatives.enabled = true;
        config.derivatives.target_bucket = Some("dst".into());
        config.derivatives.thumbnail_sizes = vec![128];

        let server = start_server(config, Arc::clone(&engine))
            .await
            .expect("server");
        let client = build_client(server.addr, "admin", "secret");
        client
            .put_object(
                &BucketName::new("src").unwrap(),
                &ObjectKey::new("secret.png").unwrap(),
                png,
            )
            .await
            .expect("put");
        tokio::time::sleep(Duration::from_millis(250)).await;
        assert!(
            engine
                .get_pinned("dst", "src/secret.png/thumb_128.webp")
                .unwrap()
                .is_none(),
            "derivative must not be published when a key can read dst but not src"
        );
        server.shutdown().await.expect("shutdown");
    }
}

#[tokio::test]
async fn dedicated_bucket_unconditional_provenance_and_bucket_recreation() {
    let dir = tempfile::tempdir().expect("tempdir");
    let mut sc = StorageConfig::new(dir.path().to_path_buf());
    sc.derivatives_enabled = true;
    sc.packed_threshold_bytes = 65_536;
    let engine = Arc::new(StorageEngine::open(sc).expect("open"));
    engine.create_bucket("src", false).expect("src");
    engine.create_bucket("dst", false).expect("dst");

    let png = Bytes::from(encode_image(ImageFormat::Png, 400, 200));

    // Phase 1: Authorized publication into dedicated derived bucket `dst`.
    let deriv_etag = {
        let mut config = ServerConfig {
            listen: SocketAddr::from(([127, 0, 0, 1], 0)),
            data_dir: dir.path().to_path_buf(),
            compact_interval_secs: 0,
            ..ServerConfig::default()
        };
        config.add_bootstrap_key("admin".into(), "secret".into());
        config.derivatives.enabled = true;
        config.derivatives.target_bucket = Some("dst".into());
        config.derivatives.thumbnail_sizes = vec![256];

        let server = start_server(config, Arc::clone(&engine))
            .await
            .expect("server");
        let admin = build_client(server.addr, "admin", "secret");

        // Place an ordinary object in `dst` so ListObjectsV2 can verify ordinary objects stay visible.
        admin
            .put_object(
                &BucketName::new("dst").unwrap(),
                &ObjectKey::new("ordinary.txt").unwrap(),
                Bytes::from_static(b"plain-object"),
            )
            .await
            .expect("put ordinary");

        admin
            .put_object(
                &BucketName::new("src").unwrap(),
                &ObjectKey::new("photo.png").unwrap(),
                png.clone(),
            )
            .await
            .expect("put photo");

        assert!(
            wait_for_object(&engine, "dst", "src/photo.png/thumb_256.webp").await,
            "expected cross-bucket derivative to be published"
        );
        let pinned = engine
            .get_pinned("dst", "src/photo.png/thumb_256.webp")
            .unwrap()
            .unwrap();
        let src_meta = engine.head_bucket("src").unwrap();
        let ds = pinned
            .meta
            .derived_source
            .as_ref()
            .expect("trusted derived_source must be recorded");
        assert_eq!(ds.src_bucket, "src");
        assert_eq!(ds.src_bucket_id, src_meta.bucket_id);
        let etag = pinned.meta.etag.clone();

        server.shutdown().await.expect("shutdown");
        etag
    };

    // Phase 2: Restart with derivatives_enabled = false and test BOTH ZeroCopyMode::Auto and Off.
    for mode in [ZeroCopyMode::Auto, ZeroCopyMode::Off] {
        let mut config = ServerConfig {
            listen: SocketAddr::from(([127, 0, 0, 1], 0)),
            data_dir: dir.path().to_path_buf(),
            zero_copy: mode,
            compact_interval_secs: 0,
            ..ServerConfig::default()
        };
        config.derivatives.enabled = false;
        config.add_bootstrap_key("admin".into(), "secret".into());
        // Revoked caller: READ + LIST + WRITE on `dst`, NO READ on `src`.
        config.keys.insert(
            "revoked".into(),
            key_entry(
                "revoked",
                "rev-secret",
                BucketScope::AllowList(vec!["dst".into()]),
                full_caps(),
            ),
        );

        let server = start_server(config, Arc::clone(&engine))
            .await
            .expect("server restart");

        // Admin still reads cross-bucket derivative cleanly.
        let (head, _) = signed_wire(
            server.addr,
            "admin",
            "secret",
            Method::GET,
            "/dst/src/photo.png/thumb_256.webp",
            &[],
        )
        .await;
        assert_eq!(head.status, 200, "mode={mode:?}");

        // Revoked caller: GET, HEAD (including If-None-Match!), and CopyObject all return 403.
        let (head, body) = signed_wire(
            server.addr,
            "revoked",
            "rev-secret",
            Method::GET,
            "/dst/src/photo.png/thumb_256.webp",
            &[],
        )
        .await;
        assert_eq!(head.status, 403, "mode={mode:?}");
        assert!(String::from_utf8_lossy(&body).contains("AccessDenied"));

        let (head, _) = signed_wire(
            server.addr,
            "revoked",
            "rev-secret",
            Method::GET,
            "/dst/src/photo.png/thumb_256.webp",
            &[("if-none-match", &deriv_etag)],
        )
        .await;
        assert_eq!(
            head.status, 403,
            "If-None-Match GET must return 403, never 304"
        );
        assert!(
            !head
                .headers
                .iter()
                .any(|(k, _)| k.eq_ignore_ascii_case("etag")),
            "403 must never leak ETag"
        );

        let (head, _) = signed_wire(
            server.addr,
            "revoked",
            "rev-secret",
            Method::HEAD,
            "/dst/src/photo.png/thumb_256.webp",
            &[("if-none-match", &deriv_etag)],
        )
        .await;
        assert_eq!(
            head.status, 403,
            "If-None-Match HEAD must return 403, never 304"
        );
        assert!(
            !head
                .headers
                .iter()
                .any(|(k, _)| k.eq_ignore_ascii_case("etag")),
            "403 HEAD must never leak ETag"
        );

        let (head, body) = signed_wire(
            server.addr,
            "revoked",
            "rev-secret",
            Method::PUT,
            "/dst/copied.webp",
            &[("x-amz-copy-source", "/dst/src/photo.png/thumb_256.webp")],
        )
        .await;
        assert_eq!(
            head.status, 403,
            "CopyObject from unauthorized derivative must be 403"
        );
        assert!(String::from_utf8_lossy(&body).contains("AccessDenied"));

        // ListObjectsV2 without delimiter: omits unauthorized derivative, keeps ordinary.txt.
        let (head, body) = signed_wire(
            server.addr,
            "revoked",
            "rev-secret",
            Method::GET,
            "/dst?list-type=2",
            &[],
        )
        .await;
        assert_eq!(head.status, 200);
        let text = String::from_utf8(body.to_vec()).expect("utf8");
        assert!(text.contains("ordinary.txt"));
        assert!(!text.contains("thumb_256.webp"));
        assert!(!text.contains("photo.png"));

        // ListObjectsV2 with delimiter=/: omits derivative-only CommonPrefixes (`src/`).
        let (head, body) = signed_wire(
            server.addr,
            "revoked",
            "rev-secret",
            Method::GET,
            "/dst?list-type=2&delimiter=%2F",
            &[],
        )
        .await;
        assert_eq!(head.status, 200);
        let text = String::from_utf8(body.to_vec()).expect("utf8");
        assert!(text.contains("ordinary.txt"));
        assert!(!text.contains("<Prefix>src/</Prefix>"));

        // ListObjectsV2 with max-keys=1 pagination: never leaks hidden key in NextContinuationToken.
        let (head, body) = signed_wire(
            server.addr,
            "revoked",
            "rev-secret",
            Method::GET,
            "/dst?list-type=2&max-keys=1",
            &[],
        )
        .await;
        assert_eq!(head.status, 200);
        let text = String::from_utf8(body.to_vec()).expect("utf8");
        assert!(text.contains("ordinary.txt"));
        assert!(!text.contains("photo.png"));
        assert!(!text.contains("thumb_256.webp"));
        assert!(text.contains("<IsTruncated>false</IsTruncated>"));
        assert!(!text.contains("<NextContinuationToken>"));

        server.shutdown().await.expect("shutdown");
    }

    // Phase 3: Delete `src` bucket and recreate `src` (new bucket_id).
    engine
        .delete_object("src", "photo.png", |_| Ok(()))
        .expect("del photo");
    engine.delete_bucket("src").expect("del src");
    engine.create_bucket("src", false).expect("recreate src");

    let mut config = ServerConfig {
        listen: SocketAddr::from(([127, 0, 0, 1], 0)),
        data_dir: dir.path().to_path_buf(),
        zero_copy: ZeroCopyMode::Auto,
        compact_interval_secs: 0,
        ..ServerConfig::default()
    };
    config.add_bootstrap_key("admin".into(), "secret".into());
    config.derivatives.enabled = true;
    config.derivatives.target_bucket = Some("dst".into());
    config.derivatives.thumbnail_sizes = vec![256];

    let server = start_server(config, Arc::clone(&engine))
        .await
        .expect("server recreated src");

    // Stale derivative is denied (403) even for admin key and omitted from ListObjectsV2!
    let (head, _) = signed_wire(
        server.addr,
        "admin",
        "secret",
        Method::GET,
        "/dst/src/photo.png/thumb_256.webp",
        &[],
    )
    .await;
    assert_eq!(head.status, 403);

    let (head, _) = signed_wire(
        server.addr,
        "admin",
        "secret",
        Method::HEAD,
        "/dst/src/photo.png/thumb_256.webp",
        &[],
    )
    .await;
    assert_eq!(head.status, 403);

    let (head, _) = signed_wire(
        server.addr,
        "admin",
        "secret",
        Method::PUT,
        "/dst/stale-copy.webp",
        &[("x-amz-copy-source", "/dst/src/photo.png/thumb_256.webp")],
    )
    .await;
    assert_eq!(head.status, 403);

    let (head, body) = signed_wire(
        server.addr,
        "admin",
        "secret",
        Method::GET,
        "/dst?list-type=2",
        &[],
    )
    .await;
    assert_eq!(head.status, 200);
    let text = String::from_utf8(body.to_vec()).expect("utf8");
    assert!(text.contains("ordinary.txt"));
    assert!(!text.contains("thumb_256.webp"));

    // Uploading a new image to recreated `src` refreshes the stale worker artifact cleanly!
    let admin = build_client(server.addr, "admin", "secret");
    admin
        .put_object(
            &BucketName::new("src").unwrap(),
            &ObjectKey::new("photo.png").unwrap(),
            png,
        )
        .await
        .expect("upload to recreated src");

    let mut refreshed = false;
    for _ in 0..100 {
        let (head, _) = signed_wire(
            server.addr,
            "admin",
            "secret",
            Method::GET,
            "/dst/src/photo.png/thumb_256.webp",
            &[],
        )
        .await;
        if head.status == 200 {
            refreshed = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    assert!(
        refreshed,
        "stale derivative should be refreshed for recreated src bucket"
    );

    let (head, body) = signed_wire(
        server.addr,
        "admin",
        "secret",
        Method::GET,
        "/dst?list-type=2",
        &[],
    )
    .await;
    assert_eq!(head.status, 200);
    assert!(String::from_utf8_lossy(&body).contains("src/photo.png/thumb_256.webp"));

    server.shutdown().await.expect("shutdown");
}
