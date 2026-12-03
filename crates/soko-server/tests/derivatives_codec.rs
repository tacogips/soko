use image::{DynamicImage, GenericImageView, ImageFormat, RgbImage};
use soko_s3_core::types::{BucketScope, Capabilities, KeyEntry};
use soko_server::derivatives_codec::*;
use soko_storage::{BucketMeta, DerivedSource};
use std::{collections::HashMap, io::Cursor, path::Path, time::Duration};

fn key(scope: BucketScope, can_read: bool) -> KeyEntry {
    KeyEntry {
        access_key_id: "id".into(),
        secret_access_key: "secret".into(),
        caps: Capabilities {
            can_read,
            ..Capabilities::default()
        },
        scope,
    }
}
fn scoped(names: &[&str]) -> BucketScope {
    BucketScope::AllowList(names.iter().map(|s| (*s).to_owned()).collect())
}

#[test]
fn media_and_thumbnails() {
    assert_eq!(
        detect_media_kind("image/jpeg", "a"),
        Some(DerivativeMediaKind::Image)
    );
    assert_eq!(
        detect_media_kind("application/octet-stream", "a.PDF"),
        Some(DerivativeMediaKind::Pdf)
    );
    assert_eq!(detect_media_kind("text/plain", "a.png"), None);
    for format in [ImageFormat::Png, ImageFormat::Jpeg] {
        let mut src = Cursor::new(Vec::new());
        DynamicImage::ImageRgb8(RgbImage::new(600, 300))
            .write_to(&mut src, format)
            .unwrap();
        let data = src.into_inner();
        let thumbnails = generate_webp_thumbnails(&data, &[256, 512, 1000], 1_048_576).unwrap();
        for (item, (w, h)) in thumbnails.iter().zip([(256, 128), (512, 256), (600, 300)]) {
            assert_eq!(item.content_type, "image/webp");
            assert_eq!(
                image::load_from_memory_with_format(&item.bytes, ImageFormat::WebP)
                    .unwrap()
                    .dimensions(),
                (w, h)
            );
        }
        assert!(generate_webp_thumbnails(&data, &[256], 1).is_err());
        assert!(generate_webp_thumbnails(&data, &[0], 1_048_576).is_err());
    }
}

#[test]
fn target_and_recursion() {
    assert!(is_recursive_source(
        "dst",
        "a",
        Some("dst"),
        "derived/",
        false
    ));
    assert!(is_recursive_source(
        "src",
        "derived/a",
        None,
        "derived/",
        false
    ));
    assert!(is_recursive_source("src", "a", None, "derived/", true));
    assert!(!is_recursive_source(
        "src",
        "a",
        Some("dst"),
        "derived/",
        false
    ));
    assert_eq!(
        derivative_target("src", "a", "thumb.webp", Some("dst"), "derived/"),
        Some(("dst".into(), "src/a/thumb.webp".into()))
    );
    assert_eq!(
        derivative_target("src", "a", "thumb.webp", None, "derived/"),
        Some(("src".into(), "derived/a/thumb.webp".into()))
    );
    assert!(derivative_target("src", &"x".repeat(1024), "thumb", None, "d/").is_none());
    assert!(derivative_target("src", "a\0", "thumb", None, "d/").is_none());
}

#[test]
fn audience_containment() {
    let mut keys = HashMap::new();
    assert!(!check_dedicated_bucket_audience_containment(
        false, &keys, "src", false, "dst", true
    ));
    keys.insert("k".into(), key(scoped(&["dst"]), true));
    assert!(!check_dedicated_bucket_audience_containment(
        false, &keys, "src", false, "dst", false
    ));
    keys.insert("k".into(), key(scoped(&["src", "dst"]), true));
    assert!(check_dedicated_bucket_audience_containment(
        false, &keys, "src", false, "dst", false
    ));
    keys.insert("k".into(), key(BucketScope::All, true));
    assert!(check_dedicated_bucket_audience_containment(
        false, &keys, "src", false, "dst", false
    ));
    keys.insert("k".into(), key(scoped(&["dst"]), false));
    assert!(check_dedicated_bucket_audience_containment(
        false, &keys, "src", false, "dst", false
    ));
}

#[test]
fn provenance_requires_live_authorized_source() {
    let src = DerivedSource {
        src_bucket: "src".into(),
        src_bucket_id: [1; 16],
        src_key: "x".into(),
        src_generation: 1,
    };
    let mut meta = BucketMeta {
        created_at: 0,
        public_read: false,
        bucket_id: [1; 16],
    };
    let allowed = key(scoped(&["src"]), true);
    let revoked = key(scoped(&["dst"]), true);
    assert!(authorize_cross_bucket_provenance(
        "dst", None, None, false, false, None
    ));
    assert!(authorize_cross_bucket_provenance(
        "src",
        Some(&src),
        None,
        false,
        false,
        None
    ));
    assert!(!authorize_cross_bucket_provenance(
        "dst",
        Some(&src),
        None,
        false,
        true,
        Some(&allowed)
    ));
    assert!(!authorize_cross_bucket_provenance(
        "dst",
        Some(&src),
        Some(&meta),
        false,
        true,
        Some(&revoked)
    ));
    assert!(authorize_cross_bucket_provenance(
        "dst",
        Some(&src),
        Some(&meta),
        false,
        true,
        Some(&allowed)
    ));
    meta.public_read = true;
    assert!(authorize_cross_bucket_provenance(
        "dst",
        Some(&src),
        Some(&meta),
        false,
        false,
        None
    ));
    meta.bucket_id = [2; 16];
    assert!(!authorize_cross_bucket_provenance(
        "dst",
        Some(&src),
        Some(&meta),
        false,
        true,
        Some(&allowed)
    ));
    let zero = DerivedSource {
        src_bucket_id: [0; 16],
        ..src
    };
    meta.bucket_id = [0; 16];
    assert!(!authorize_cross_bucket_provenance(
        "dst",
        Some(&zero),
        Some(&meta),
        false,
        true,
        Some(&allowed)
    ));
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

#[test]
fn qpdf_missing_and_available() {
    assert!(matches!(
        linearize_pdf(
            b"pdf",
            Path::new("/nonexistent/soko-no-qpdf"),
            Duration::from_secs(1),
            1024
        ),
        LinearizeOutcome::Unavailable(_)
    ));
    assert!(matches!(
        linearize_pdf(b"pdf", Path::new("qpdf"), Duration::from_secs(1), 1),
        LinearizeOutcome::Failed(_)
    ));
    match linearize_pdf(
        &minimal_pdf(),
        Path::new("qpdf"),
        Duration::from_secs(5),
        4096,
    ) {
        LinearizeOutcome::Produced(artifact) => assert!(artifact.bytes.starts_with(b"%PDF-")),
        LinearizeOutcome::Unavailable(_) => (),
        other => panic!("qpdf failed: {other:?}"),
    }
}

#[cfg(unix)]
#[test]
fn qpdf_noisy_timeout_is_bounded() {
    use std::os::unix::fs::PermissionsExt;
    use std::time::Instant;

    let dir = tempfile::tempdir().unwrap();
    let helper = dir.path().join("qpdf-test");
    std::fs::write(
        &helper,
        "#!/bin/sh\nwhile :; do printf 'diagnostic diagnostic diagnostic\\n' >&2; done\n",
    )
    .unwrap();
    std::fs::set_permissions(&helper, std::fs::Permissions::from_mode(0o700)).unwrap();
    let start = Instant::now();
    let result = linearize_pdf(b"pdf", &helper, Duration::from_millis(100), 1024);
    assert!(matches!(result, LinearizeOutcome::Failed(ref message) if message == "timeout"));
    assert!(start.elapsed() < Duration::from_secs(3));
}
