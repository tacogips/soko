//! Media generation and authorization policies for derivative objects.
use std::{
    collections::HashMap,
    io::{Cursor, Read},
    os::fd::AsRawFd,
    path::Path,
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};

use image::{ImageFormat, ImageReader, Limits};
use soko_s3_core::{
    auth::{AuthDecision, authorize_server},
    types::{BucketScope, KeyEntry, ObjectKey, S3Op},
};
use soko_storage::{BucketMeta, DerivedSource};

/// Largest allowed input image dimension.
pub const MAX_IMAGE_DIMENSION: u32 = 16_384;

/// Supported derivative source formats.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DerivativeMediaKind {
    Image,
    Pdf,
}

/// Classify by content type, falling back to extension for generic binary data.
pub fn detect_media_kind(content_type: &str, key: &str) -> Option<DerivativeMediaKind> {
    let ct = content_type.split(';').next()?.trim().to_ascii_lowercase();
    match ct.as_str() {
        "image/jpeg" | "image/png" | "image/webp" => Some(DerivativeMediaKind::Image),
        "application/pdf" => Some(DerivativeMediaKind::Pdf),
        "application/octet-stream" => match key.rsplit_once('.')?.1.to_ascii_lowercase().as_str() {
            "jpg" | "jpeg" | "png" | "webp" => Some(DerivativeMediaKind::Image),
            "pdf" => Some(DerivativeMediaKind::Pdf),
            _ => None,
        },
        _ => None,
    }
}

/// Identify sources that must never be reprocessed.
pub fn is_recursive_source(
    src_bucket: &str,
    src_key: &str,
    target_bucket: Option<&str>,
    prefix: &str,
    existing_derived: bool,
) -> bool {
    existing_derived
        || target_bucket == Some(src_bucket)
        || (target_bucket.is_none() && src_key.starts_with(prefix))
}

/// Build a validated destination key.
pub fn derivative_target(
    src_bucket: &str,
    src_key: &str,
    artifact_name: &str,
    target_bucket: Option<&str>,
    prefix: &str,
) -> Option<(String, String)> {
    let (bucket, key) = match target_bucket {
        Some(bucket) => (bucket, format!("{src_bucket}/{src_key}/{artifact_name}")),
        None => (src_bucket, format!("{prefix}{src_key}/{artifact_name}")),
    };
    ObjectKey::new(&key).ok()?;
    Some((bucket.to_owned(), key))
}

/// A generated object and its metadata.
#[derive(Debug)]
pub struct GeneratedArtifact {
    pub artifact_name: String,
    pub content_type: String,
    pub bytes: Vec<u8>,
}

/// Decode and produce bounded, aspect-preserving WebP thumbnails.
pub fn generate_webp_thumbnails(
    src_bytes: &[u8],
    sizes: &[u32],
    max_source_bytes: u64,
) -> Result<Vec<GeneratedArtifact>, String> {
    if src_bytes.len() as u64 > max_source_bytes {
        return Err("source exceeds size limit".into());
    }
    if sizes.contains(&0) {
        return Err("thumbnail size must be nonzero".into());
    }
    let mut reader = ImageReader::new(Cursor::new(src_bytes))
        .with_guessed_format()
        .map_err(|e| e.to_string())?;
    let mut limits = Limits::default();
    limits.max_image_width = Some(MAX_IMAGE_DIMENSION);
    limits.max_image_height = Some(MAX_IMAGE_DIMENSION);
    limits.max_alloc = Some(512 * 1024 * 1024);
    reader.limits(limits);
    let img = reader.decode().map_err(|e| e.to_string())?;
    sizes
        .iter()
        .map(|&size| {
            let mut output = Cursor::new(Vec::new());
            let bound = size.min(img.width().max(img.height()));
            img.thumbnail(bound, bound)
                .write_to(&mut output, ImageFormat::WebP)
                .map_err(|e| e.to_string())?;
            Ok(GeneratedArtifact {
                artifact_name: format!("thumb_{size}.webp"),
                content_type: "image/webp".into(),
                bytes: output.into_inner(),
            })
        })
        .collect()
}

/// Result of the optional qpdf subprocess.
#[derive(Debug)]
pub enum LinearizeOutcome {
    Produced(GeneratedArtifact),
    Unavailable(String),
    Failed(String),
}

/// Run qpdf without a shell, with private temporary files and a bounded wait.
pub fn linearize_pdf(
    src_bytes: &[u8],
    qpdf_bin: &Path,
    timeout: Duration,
    max_source_bytes: u64,
) -> LinearizeOutcome {
    fn run(
        src_bytes: &[u8],
        qpdf_bin: &Path,
        timeout: Duration,
        max_source_bytes: u64,
    ) -> Result<GeneratedArtifact, LinearizeOutcome> {
        if src_bytes.len() as u64 > max_source_bytes {
            return Err(LinearizeOutcome::Failed("source exceeds size limit".into()));
        }
        let dir = tempfile::tempdir().map_err(|e| LinearizeOutcome::Failed(e.to_string()))?;
        let input = dir.path().join("input.pdf");
        let output = dir.path().join("output.pdf");
        std::fs::write(&input, src_bytes).map_err(|e| LinearizeOutcome::Failed(e.to_string()))?;
        let mut child = Command::new(qpdf_bin)
            .arg("--linearize")
            .arg(&input)
            .arg(&output)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| {
                if e.kind() == std::io::ErrorKind::NotFound {
                    LinearizeOutcome::Unavailable(e.to_string())
                } else {
                    LinearizeOutcome::Failed(e.to_string())
                }
            })?;
        let mut stderr = child.stderr.take().ok_or_else(|| {
            let _ = child.kill();
            let _ = child.wait();
            LinearizeOutcome::Failed("missing qpdf stderr".into())
        })?;
        let fd = stderr.as_raw_fd();
        // SAFETY: fd is owned by stderr and remains open throughout both calls.
        let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
        // SAFETY: F_SETFL updates flags on the same live file descriptor.
        if flags < 0 || unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0 {
            let error = std::io::Error::last_os_error();
            let _ = child.kill();
            let _ = child.wait();
            return Err(LinearizeOutcome::Failed(error.to_string()));
        }
        let started = Instant::now();
        let status = loop {
            match child.try_wait() {
                Ok(Some(status)) => break Ok(status),
                Ok(None) if started.elapsed() < timeout => {
                    let mut buffer = [0; 8192];
                    match stderr.read(&mut buffer) {
                        Ok(_) => {}
                        Err(e)
                            if matches!(
                                e.kind(),
                                std::io::ErrorKind::WouldBlock | std::io::ErrorKind::Interrupted
                            ) => {}
                        Err(e) => {
                            let _ = child.kill();
                            let _ = child.wait();
                            break Err(e.to_string());
                        }
                    }
                    thread::sleep(
                        Duration::from_millis(10).min(timeout.saturating_sub(started.elapsed())),
                    );
                }
                Ok(None) => {
                    let _ = child.kill();
                    let _ = child.wait();
                    break Err("timeout".to_owned());
                }
                Err(e) => {
                    let _ = child.kill();
                    let _ = child.wait();
                    break Err(e.to_string());
                }
            }
        };
        let status = status.map_err(LinearizeOutcome::Failed)?;
        if !status.success() {
            return Err(LinearizeOutcome::Failed(format!(
                "qpdf exited with {status}"
            )));
        }
        let output_size = std::fs::metadata(&output)
            .map_err(|e| LinearizeOutcome::Failed(e.to_string()))?
            .len();
        if output_size > max_source_bytes.saturating_mul(2) {
            return Err(LinearizeOutcome::Failed(
                "qpdf output exceeds size limit".into(),
            ));
        }
        let bytes = std::fs::read(output).map_err(|e| LinearizeOutcome::Failed(e.to_string()))?;
        if bytes.is_empty() {
            return Err(LinearizeOutcome::Failed("empty qpdf output".into()));
        }
        Ok(GeneratedArtifact {
            artifact_name: "linearized.pdf".into(),
            content_type: "application/pdf".into(),
            bytes,
        })
    }
    match run(src_bytes, qpdf_bin, timeout, max_source_bytes) {
        Ok(artifact) => LinearizeOutcome::Produced(artifact),
        Err(outcome) => outcome,
    }
}

fn scope_allows(scope: &BucketScope, bucket: &str) -> bool {
    match scope {
        BucketScope::All => true,
        BucketScope::AllowList(buckets) => buckets.iter().any(|b| b == bucket),
    }
}

/// Ensure a dedicated destination cannot expose a broader audience.
pub fn check_dedicated_bucket_audience_containment(
    config_public_read: bool,
    keys: &HashMap<String, KeyEntry>,
    src_bucket: &str,
    src_public_read: bool,
    dst_bucket: &str,
    dst_public_read: bool,
) -> bool {
    if src_bucket == dst_bucket {
        return true;
    }
    if (config_public_read || dst_public_read) && !(config_public_read || src_public_read) {
        return false;
    }
    !keys.values().any(|key| {
        key.caps.can_read
            && scope_allows(&key.scope, dst_bucket)
            && !scope_allows(&key.scope, src_bucket)
    })
}

/// Authorize trusted cross-bucket provenance against the live source instance.
pub fn authorize_cross_bucket_provenance(
    target_bucket: &str,
    derived_source: Option<&DerivedSource>,
    src_bucket_meta: Option<&BucketMeta>,
    config_public_read: bool,
    sig_valid: bool,
    key: Option<&KeyEntry>,
) -> bool {
    let Some(src) = derived_source else {
        return true;
    };
    if src.src_bucket == target_bucket {
        return true;
    }
    let Some(meta) = src_bucket_meta else {
        return false;
    };
    src.src_bucket_id != [0; 16]
        && src.src_bucket_id == meta.bucket_id
        && authorize_server(
            config_public_read || meta.public_read,
            sig_valid,
            key,
            &src.src_bucket,
            S3Op::GetObject,
        ) == AuthDecision::Allow
}
