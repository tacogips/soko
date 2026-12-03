//! Background derivative worker for thumbnails and PDF linearization.

use std::{collections::BTreeMap, io::Write, sync::Arc, time::Duration};

use soko_storage::{BucketReadSnapshot, DerivedSource, StorageEngine, StorageError};
use tokio::{
    sync::{Semaphore, mpsc, oneshot},
    task::{JoinHandle, JoinSet},
};

use crate::{
    config::ServerConfig,
    derivatives_codec::{
        DerivativeMediaKind, GeneratedArtifact, LinearizeOutcome,
        check_dedicated_bucket_audience_containment, derivative_target, detect_media_kind,
        generate_webp_thumbnails, is_recursive_source, linearize_pdf,
    },
};

/// A background job requesting derivative generation for a published object.
#[derive(Debug, Clone)]
pub struct DerivativeJob {
    pub bucket: String,
    pub key: String,
    pub generation: u64,
    pub content_type: String,
}

/// Non-blocking handle for enqueueing derivative jobs.
#[derive(Clone)]
pub struct DerivativeHandle {
    tx: mpsc::Sender<DerivativeJob>,
    target_bucket: Option<String>,
    prefix: String,
}

impl DerivativeHandle {
    /// Enqueues a job without blocking the caller, logging a warning if the queue is full.
    pub fn try_enqueue(&self, job: DerivativeJob) {
        if let Err(err) = self.tx.try_send(job) {
            tracing::warn!(%err, "derivative queue full or closed; dropping job");
        }
    }

    /// Enqueues a job only when the object is non-recursive and has a supported media type.
    pub fn enqueue_if_eligible(
        &self,
        bucket: String,
        key: String,
        generation: u64,
        content_type: String,
    ) {
        if is_recursive_source(
            &bucket,
            &key,
            self.target_bucket.as_deref(),
            &self.prefix,
            false,
        ) {
            return;
        }
        if detect_media_kind(&content_type, &key).is_none() {
            return;
        }
        self.try_enqueue(DerivativeJob {
            bucket,
            key,
            generation,
            content_type,
        });
    }
}

/// Spawns the bounded background derivative worker.
pub fn spawn_derivative_worker(
    config: Arc<ServerConfig>,
    engine: Arc<StorageEngine>,
    mut shutdown: oneshot::Receiver<()>,
) -> (DerivativeHandle, JoinHandle<()>) {
    let (tx, mut rx) = mpsc::channel(config.derivatives.queue_capacity);
    let handle = DerivativeHandle {
        tx,
        target_bucket: config.derivatives.target_bucket.clone(),
        prefix: config.derivatives.prefix.clone(),
    };
    let semaphore = Arc::new(Semaphore::new(config.derivatives.max_concurrency));
    let worker = tokio::spawn(async move {
        let mut tasks = JoinSet::new();
        loop {
            let job = tokio::select! {
                _ = &mut shutdown => break,
                Some(_) = tasks.join_next(), if !tasks.is_empty() => continue,
                maybe = rx.recv() => match maybe {
                    Some(job) => job,
                    None => break,
                },
            };
            let permit = tokio::select! {
                _ = &mut shutdown => break,
                acquired = semaphore.clone().acquire_owned() => match acquired {
                    Ok(permit) => permit,
                    Err(_) => break,
                },
            };
            let config = Arc::clone(&config);
            let engine = Arc::clone(&engine);
            tasks.spawn(async move {
                let _permit = permit;
                process_job(config, engine, job).await;
            });
        }
        tasks.abort_all();
        while tasks.join_next().await.is_some() {}
    });
    (handle, worker)
}

async fn process_job(config: Arc<ServerConfig>, engine: Arc<StorageEngine>, job: DerivativeJob) {
    let derivatives = &config.derivatives;
    let Some(kind) = detect_media_kind(&job.content_type, &job.key) else {
        return;
    };

    // 1. Bind the source bucket metadata and object to the same snapshot.
    let engine_pin = Arc::clone(&engine);
    let bucket_pin = job.bucket.clone();
    let key_pin = job.key.clone();
    let (src_meta, pinned) = match tokio::task::spawn_blocking(move || {
        match engine_pin.ensure_bucket_id(&bucket_pin) {
            Ok(_) => engine_pin.get_pinned_with_bucket(&bucket_pin, &key_pin),
            Err(StorageError::NoSuchBucket) => Ok(BucketReadSnapshot::MissingBucket),
            Err(err) => Err(err),
        }
    })
    .await
    {
        Ok(Ok(BucketReadSnapshot::Present {
            bucket,
            object: Some(pinned),
        })) => (bucket, pinned),
        Ok(Ok(_)) => return,
        Ok(Err(err)) => {
            tracing::warn!(?err, bucket = %job.bucket, key = %job.key, "derivative re-pin failed");
            return;
        }
        Err(err) => {
            tracing::warn!(?err, "derivative re-pin task failed");
            return;
        }
    };

    if pinned.meta.generation != job.generation || pinned.meta.size > derivatives.max_source_bytes {
        return;
    }
    if is_recursive_source(
        &job.bucket,
        &job.key,
        derivatives.target_bucket.as_deref(),
        &derivatives.prefix,
        pinned.meta.derived_source.is_some(),
    ) {
        return;
    }

    // 2. Resolve destination identity and check dedicated-bucket audience containment.
    let engine_meta = Arc::clone(&engine);
    let dst_bucket_opt = derivatives.target_bucket.clone();
    let bucket_check = tokio::task::spawn_blocking(move || {
        dst_bucket_opt
            .as_deref()
            .map(|dst| engine_meta.ensure_bucket_id(dst))
            .transpose()
    })
    .await;

    let dst_meta = match bucket_check {
        Ok(Ok(meta)) => meta,
        Ok(Err(err)) => {
            tracing::warn!(?err, bucket = %job.bucket, "derivative bucket check failed");
            return;
        }
        Err(err) => {
            tracing::warn!(?err, "derivative bucket check task failed");
            return;
        }
    };

    if src_meta.bucket_id == [0; 16] {
        tracing::warn!(bucket = %job.bucket, "derivative source bucket has zero bucket_id");
        return;
    }
    let expected_dst_bucket_id = dst_meta
        .as_ref()
        .map_or(src_meta.bucket_id, |meta| meta.bucket_id);
    if expected_dst_bucket_id == [0; 16] {
        tracing::warn!(bucket = %job.bucket, "derivative destination bucket has zero bucket_id");
        return;
    }
    if let (Some(dst_bucket), Some(dst_meta)) =
        (derivatives.target_bucket.as_deref(), dst_meta.as_ref())
        && !check_dedicated_bucket_audience_containment(
            config.public_read,
            &config.keys,
            &job.bucket,
            src_meta.public_read,
            dst_bucket,
            dst_meta.public_read,
        )
    {
        tracing::warn!(
            src_bucket = %job.bucket,
            dst_bucket = %dst_bucket,
            "skipping derivative: dedicated target bucket widens read audience"
        );
        return;
    }

    // 3. Read source bytes via off-pool open_reader_async + blocking read.
    let src_size = pinned.meta.size;
    let src_bytes = if src_size == 0 {
        Vec::new()
    } else {
        let reader = match engine.open_reader_async(&pinned).await {
            Ok(reader) => reader,
            Err(err) => {
                tracing::warn!(?err, bucket = %job.bucket, key = %job.key, "derivative open_reader failed");
                return;
            }
        };
        let engine_read = Arc::clone(&engine);
        match tokio::task::spawn_blocking(move || {
            let _pinned = pinned;
            engine_read.read_slice_single_block_with_reader(&reader, 0, src_size)
        })
        .await
        {
            Ok(Ok(bytes)) => bytes.to_vec(),
            Ok(Err(err)) => {
                tracing::warn!(?err, bucket = %job.bucket, key = %job.key, "derivative source read failed");
                return;
            }
            Err(err) => {
                tracing::warn!(?err, "derivative read task failed");
                return;
            }
        }
    };

    // 4. Acquire WriteMaintenancePool batch permits off-pool before running generation.
    let permit_count = match kind {
        DerivativeMediaKind::Image => 1,
        DerivativeMediaKind::Pdf => 4,
    };
    let gen_permit = match engine
        .write_maintenance_pool()
        .acquire_batch(permit_count, engine.fd_wait_timeout())
        .await
    {
        Ok(permit) => permit,
        Err(err) => {
            tracing::warn!(?err, bucket = %job.bucket, key = %job.key, "derivative generation permit unavailable");
            return;
        }
    };

    // 5. Run codec generation on blocking pool.
    let max_source_bytes = derivatives.max_source_bytes;
    let sizes = derivatives.thumbnail_sizes.clone();
    let qpdf_bin = derivatives.qpdf_bin.clone();
    let qpdf_timeout = Duration::from_secs(derivatives.qpdf_timeout_secs);
    let artifacts = match tokio::task::spawn_blocking(move || {
        let _permit = gen_permit;
        match kind {
            DerivativeMediaKind::Image => {
                generate_webp_thumbnails(&src_bytes, &sizes, max_source_bytes)
            }
            DerivativeMediaKind::Pdf => {
                match linearize_pdf(&src_bytes, &qpdf_bin, qpdf_timeout, max_source_bytes) {
                    LinearizeOutcome::Produced(artifact) => Ok(vec![artifact]),
                    LinearizeOutcome::Unavailable(msg) => Err(format!("qpdf unavailable: {msg}")),
                    LinearizeOutcome::Failed(msg) => Err(format!("qpdf failed: {msg}")),
                }
            }
        }
    })
    .await
    {
        Ok(Ok(artifacts)) => artifacts,
        Ok(Err(msg)) => {
            tracing::warn!(reason = %msg, bucket = %job.bucket, key = %job.key, "derivative generation skipped");
            return;
        }
        Err(err) => {
            tracing::warn!(?err, "derivative generation task failed");
            return;
        }
    };

    // 6. Publish each generated artifact with provenance and collision protection.
    for artifact in artifacts {
        let Some((dst_bucket, dst_key)) = derivative_target(
            &job.bucket,
            &job.key,
            &artifact.artifact_name,
            derivatives.target_bucket.as_deref(),
            &derivatives.prefix,
        ) else {
            tracing::warn!(
                bucket = %job.bucket,
                key = %job.key,
                artifact = %artifact.artifact_name,
                "skipping derivative with invalid or overlong target key"
            );
            continue;
        };
        let derived = DerivedSource {
            src_bucket: job.bucket.clone(),
            src_bucket_id: src_meta.bucket_id,
            src_key: job.key.clone(),
            src_generation: job.generation,
        };
        publish_artifact(
            &engine,
            dst_bucket,
            dst_key,
            artifact,
            derived,
            expected_dst_bucket_id,
        )
        .await;
    }
}

async fn publish_artifact(
    engine: &Arc<StorageEngine>,
    dst_bucket: String,
    dst_key: String,
    artifact: GeneratedArtifact,
    derived: DerivedSource,
    expected_dst_bucket_id: [u8; 16],
) {
    let packed_threshold = engine.packed_threshold_bytes();
    let len = artifact.bytes.len() as u64;
    let engine_pub = Arc::clone(engine);

    let result = if packed_threshold > 0 && len < packed_threshold {
        let write_permit = match engine
            .write_maintenance_pool()
            .acquire_batch(1, engine.fd_wait_timeout())
            .await
        {
            Ok(permit) => permit,
            Err(err) => {
                tracing::warn!(?err, bucket = %dst_bucket, key = %dst_key, "derivative publish permit unavailable");
                return;
            }
        };
        let dst_bucket_ref = dst_bucket.clone();
        let dst_key_ref = dst_key.clone();
        tokio::task::spawn_blocking(move || {
            let _permit = write_permit;
            engine_pub.put_packed_for_destination_instance(
                &dst_bucket_ref,
                &dst_key_ref,
                &artifact.bytes,
                artifact.content_type,
                BTreeMap::new(),
                derived,
                expected_dst_bucket_id,
                |_| Ok(()),
            )
        })
        .await
    } else {
        let write_permit = match engine
            .write_maintenance_pool()
            .acquire_batch(1, engine.fd_wait_timeout())
            .await
        {
            Ok(permit) => permit,
            Err(err) => {
                tracing::warn!(?err, bucket = %dst_bucket, key = %dst_key, "derivative publish permit unavailable");
                return;
            }
        };
        let dst_bucket_ref = dst_bucket.clone();
        let dst_key_ref = dst_key.clone();
        tokio::task::spawn_blocking(move || {
            let mut writer =
                engine_pub.begin_blob_write_with_permit(Some(len), Some(write_permit))?;
            writer.write_all(&artifact.bytes)?;
            let staged = writer.finish()?;
            engine_pub.publish_blob_for_destination_instance(
                &dst_bucket_ref,
                &dst_key_ref,
                staged,
                artifact.content_type,
                BTreeMap::new(),
                derived,
                expected_dst_bucket_id,
                |_| Ok(()),
            )
        })
        .await
    };

    match result {
        Ok(Ok(_)) => {}
        Ok(Err(StorageError::PreconditionFailed)) => {
            tracing::warn!(
                bucket = %dst_bucket,
                key = %dst_key,
                "derivative publish skipped due to destination collision or stale generation"
            );
        }
        Ok(Err(err)) => {
            tracing::warn!(?err, bucket = %dst_bucket, key = %dst_key, "derivative publish failed");
        }
        Err(err) => {
            tracing::warn!(?err, "derivative publish task failed");
        }
    }
}

#[cfg(test)]
mod tests {
    use std::io::Cursor;

    use image::{ImageBuffer, ImageFormat, Rgba};
    use soko_storage::StorageConfig;

    use super::*;

    fn sample_png() -> Vec<u8> {
        let img: ImageBuffer<Rgba<u8>, Vec<u8>> =
            ImageBuffer::from_pixel(32, 16, Rgba([20, 120, 220, 255]));
        let mut out = Cursor::new(Vec::new());
        img.write_to(&mut out, ImageFormat::Png)
            .expect("encode png");
        out.into_inner()
    }

    #[tokio::test]
    async fn worker_generates_thumbnails_and_protects_ordinary_objects() {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut sc = StorageConfig::new(dir.path().to_path_buf());
        sc.derivatives_enabled = true;
        let engine = Arc::new(StorageEngine::open(sc).expect("open"));
        engine.create_bucket("photos", false).expect("bucket");

        // Pre-create an ordinary object at one of the thumbnail target paths.
        engine
            .put_packed(
                "photos",
                "_soko_derived/cat.png/thumb_16.webp",
                b"user-owned",
                "application/octet-stream".into(),
                BTreeMap::new(),
                None,
                |_| Ok(()),
            )
            .expect("ordinary object");

        let png = sample_png();
        let meta = engine
            .put_packed(
                "photos",
                "cat.png",
                &png,
                "image/png".into(),
                BTreeMap::new(),
                None,
                |_| Ok(()),
            )
            .expect("put png");

        let mut config = ServerConfig::default();
        config.derivatives.enabled = true;
        config.derivatives.thumbnail_sizes = vec![16, 32];
        let (tx, rx) = oneshot::channel();
        let (handle, worker) = spawn_derivative_worker(Arc::new(config), Arc::clone(&engine), rx);

        handle.enqueue_if_eligible(
            "photos".into(),
            "cat.png".into(),
            meta.generation,
            "image/png".into(),
        );

        // Wait for the non-colliding thumbnail to appear.
        let mut produced = None;
        for _ in 0..50 {
            if let Some(pinned) = engine
                .get_pinned("photos", "_soko_derived/cat.png/thumb_32.webp")
                .expect("get")
            {
                produced = Some(pinned);
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let produced = produced.expect("thumb_32 should be generated");
        assert_eq!(produced.meta.content_type, "image/webp");
        let src = produced
            .meta
            .derived_source
            .as_ref()
            .expect("derived_source");
        assert_eq!(src.src_bucket, "photos");
        assert_eq!(src.src_key, "cat.png");
        assert_eq!(src.src_generation, meta.generation);

        // Ordinary object at thumb_16 must remain untouched.
        let ordinary = engine
            .get_pinned("photos", "_soko_derived/cat.png/thumb_16.webp")
            .expect("get")
            .expect("ordinary");
        assert!(ordinary.meta.derived_source.is_none());
        assert_eq!(ordinary.meta.size, b"user-owned".len() as u64);

        let _ = tx.send(());
        worker.await.expect("worker shutdown");
    }

    #[tokio::test]
    async fn worker_skips_dedicated_bucket_that_widens_audience() {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut sc = StorageConfig::new(dir.path().to_path_buf());
        sc.derivatives_enabled = true;
        let engine = Arc::new(StorageEngine::open(sc).expect("open"));
        engine.create_bucket("private", false).expect("src");
        engine.create_bucket("public-derived", true).expect("dst");

        let png = sample_png();
        let meta = engine
            .put_packed(
                "private",
                "pic.png",
                &png,
                "image/png".into(),
                BTreeMap::new(),
                None,
                |_| Ok(()),
            )
            .expect("put");

        let mut config = ServerConfig::default();
        config.derivatives.enabled = true;
        config.derivatives.target_bucket = Some("public-derived".into());
        config.derivatives.thumbnail_sizes = vec![16];

        process_job(
            Arc::new(config),
            Arc::clone(&engine),
            DerivativeJob {
                bucket: "private".into(),
                key: "pic.png".into(),
                generation: meta.generation,
                content_type: "image/png".into(),
            },
        )
        .await;

        assert!(
            engine
                .get_pinned("public-derived", "private/pic.png/thumb_16.webp")
                .expect("get")
                .is_none()
        );
    }
}
