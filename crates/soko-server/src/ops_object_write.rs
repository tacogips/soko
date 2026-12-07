//! Object writes, copies and deletion.
use crate::{
    derivatives::DerivativeHandle,
    ops_object::{Conditions, CopyRequestContext, check_provenance, conditions, date, set},
    response::ResponseBody,
    server::{s3_error, storage_error},
};
use bytes::Bytes;
use http::{HeaderMap, Response, StatusCode, header};
use http_body_util::{BodyExt, Empty};
use soko_s3_core::{
    conditional::{ConditionalMethod, ConditionalOutcome, eval_conditional},
    types::{ETag, S3Error, Timestamp},
};
use soko_storage::{ObjectMeta, StorageEngine};
use std::{convert::Infallible, io, sync::Arc};

pub(crate) fn write_precondition(
    meta: Option<&ObjectMeta>,
    headers: &HeaderMap,
    method: ConditionalMethod,
    conditions: &Conditions,
) -> Result<(), soko_storage::StorageError> {
    let parsed = meta
        .map(|value| ETag::parse(&value.etag))
        .transpose()
        .map_err(|_| soko_storage::StorageError::CorruptedObject)?;
    match eval_conditional(
        method,
        parsed.as_ref(),
        meta.map(|value| Timestamp(value.last_modified)),
        conditions.0.as_ref(),
        date(headers.get(header::IF_UNMODIFIED_SINCE)),
        conditions.1.as_ref(),
        None,
    ) {
        ConditionalOutcome::Proceed => Ok(()),
        _ => Err(soko_storage::StorageError::PreconditionFailed),
    }
}

/// Verifies and stages a PUT body before publishing it atomically.
#[allow(clippy::too_many_arguments)]
pub async fn put(
    engine: Arc<StorageEngine>,
    bucket: String,
    key: String,
    request: http::Request<hyper::body::Incoming>,
    auth: soko_s3_core::sigv4::VerifiedAuth,
    secret: String,
    allow_unsigned: bool,
    derivatives: Option<DerivativeHandle>,
) -> Result<Response<ResponseBody>, S3Error> {
    use std::io::Write;
    let headers = request.headers().clone();
    let conditions = conditions(&headers, "if-match", "if-none-match")?;
    let md5 = headers
        .get("content-md5")
        .map(|v| v.to_str().map_err(|_| s3_error(400, "InvalidDigest")))
        .transpose()?;
    let mut verifier = crate::payload::PayloadVerifier::new(&auth, &secret, md5, allow_unsigned)?;
    let size = match &auth.payload_mode {
        soko_s3_core::sigv4::PayloadHashMode::StreamingAws4HmacSha256 { content_len } => {
            Some(*content_len)
        }
        _ => headers
            .get(header::CONTENT_LENGTH)
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.parse::<u64>().ok()),
    };
    let packed_threshold = engine.packed_threshold_bytes();
    let try_packed = packed_threshold > 0 && size.is_none_or(|len| len < packed_threshold);

    let mut packed_buf = if try_packed {
        Vec::with_capacity(size.map_or(0, |n| (n as usize).min(65_536)))
    } else {
        Vec::new()
    };
    let mut writer: Option<soko_storage::StagedBlobWriter> = if try_packed {
        None
    } else {
        let permit = engine
            .write_maintenance_pool()
            .acquire_batch(1, engine.fd_wait_timeout())
            .await
            .map_err(storage_error)?;
        let cloned = engine.clone();
        let w = tokio::task::spawn_blocking(move || {
            cloned.begin_blob_write_with_permit(size, Some(permit))
        })
        .await
        .map_err(|_| s3_error(500, "InternalError"))?
        .map_err(storage_error)?;
        Some(w)
    };

    let mut body = request.into_body();
    while let Some(frame) = body.frame().await {
        let frame = frame.map_err(|_| s3_error(400, "IncompleteBody"))?;
        if let Ok(bytes) = frame.into_data() {
            let decoded = verifier.feed(&bytes)?;
            if let Some(mut w) = writer.take() {
                let w = tokio::task::spawn_blocking(move || {
                    w.write_all(&decoded)?;
                    Ok::<_, io::Error>(w)
                })
                .await
                .map_err(|_| s3_error(500, "InternalError"))?
                .map_err(|_| s3_error(500, "InternalError"))?;
                writer = Some(w);
            } else {
                let next_len = (packed_buf.len() as u64).saturating_add(decoded.len() as u64);
                if next_len < packed_threshold {
                    packed_buf.extend_from_slice(&decoded);
                } else {
                    let permit = engine
                        .write_maintenance_pool()
                        .acquire_batch(1, engine.fd_wait_timeout())
                        .await
                        .map_err(storage_error)?;
                    let cloned = engine.clone();
                    let spilled = std::mem::take(&mut packed_buf);
                    let w = tokio::task::spawn_blocking(move || {
                        let mut w = cloned
                            .begin_blob_write_with_permit(size, Some(permit))
                            .map_err(storage_error)?;
                        w.write_all(&spilled)
                            .and_then(|()| w.write_all(&decoded))
                            .map_err(|_| s3_error(500, "InternalError"))?;
                        Ok::<_, S3Error>(w)
                    })
                    .await
                    .map_err(|_| s3_error(500, "InternalError"))??;
                    writer = Some(w);
                }
            }
        }
    }
    verifier.finish()?;
    let content_type = headers
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("application/octet-stream")
        .to_owned();
    let mut user_meta = std::collections::BTreeMap::new();
    for (name, value) in &headers {
        if let Some(key) = name.as_str().strip_prefix("x-amz-meta-") {
            user_meta.insert(
                key.to_owned(),
                value
                    .to_str()
                    .map_err(|_| s3_error(400, "InvalidRequest"))?
                    .to_owned(),
            );
        }
    }
    let bucket_for_deriv = bucket.clone();
    let key_for_deriv = key.clone();
    let meta = match writer {
        Some(w) => tokio::task::spawn_blocking(move || {
            let staged = w.finish()?;
            engine.publish_blob(&bucket, &key, staged, content_type, user_meta, |current| {
                write_precondition(current, &headers, ConditionalMethod::Put, &conditions)
            })
        })
        .await
        .map_err(|_| s3_error(500, "InternalError"))?
        .map_err(storage_error)?,
        None => {
            let permit = engine
                .write_maintenance_pool()
                .acquire_batch(1, engine.fd_wait_timeout())
                .await
                .map_err(storage_error)?;
            tokio::task::spawn_blocking(move || {
                let _permit = permit;
                engine.put_packed(
                    &bucket,
                    &key,
                    &packed_buf,
                    content_type,
                    user_meta,
                    None,
                    |current| {
                        write_precondition(current, &headers, ConditionalMethod::Put, &conditions)
                    },
                )
            })
            .await
            .map_err(|_| s3_error(500, "InternalError"))?
            .map_err(storage_error)?
        }
    };
    if let Some(handle) = derivatives {
        handle.enqueue_if_eligible(
            bucket_for_deriv,
            key_for_deriv,
            meta.generation,
            meta.content_type.clone(),
        );
    }
    let mut response = Response::new(
        Empty::<Bytes>::new()
            .map_err(|never: Infallible| match never {})
            .boxed(),
    );
    set(response.headers_mut(), header::ETAG, &meta.etag)?;
    Ok(response)
}

/// Deletes an object after checking preconditions under the publication lock.
pub async fn delete(
    engine: Arc<StorageEngine>,
    bucket: String,
    key: String,
    headers: HeaderMap,
) -> Result<Response<ResponseBody>, S3Error> {
    let conditions = conditions(&headers, "if-match", "if-none-match")?;
    tokio::task::spawn_blocking(move || {
        engine.delete_object(&bucket, &key, |current| {
            write_precondition(current, &headers, ConditionalMethod::Delete, &conditions)
        })
    })
    .await
    .map_err(|_| s3_error(500, "InternalError"))?
    .map_err(storage_error)?;
    let mut response = Response::new(
        Empty::<Bytes>::new()
            .map_err(|never: Infallible| match never {})
            .boxed(),
    );
    *response.status_mut() = StatusCode::NO_CONTENT;
    Ok(response)
}

/// Copies a pinned source to a new immutable destination object.
#[allow(clippy::too_many_arguments)]
pub async fn copy(
    engine: Arc<StorageEngine>,
    source: soko_storage::PinnedObject,
    src_bucket: String,
    _src_key: String,
    dst_bucket: String,
    dst_key: String,
    directive: soko_s3_core::auth::MetadataDirective,
    context: CopyRequestContext,
) -> Result<Response<ResponseBody>, S3Error> {
    let CopyRequestContext {
        headers,
        provenance,
        derivatives,
    } = context;
    let source_tag_conditions = conditions(
        &headers,
        "x-amz-copy-source-if-match",
        "x-amz-copy-source-if-none-match",
    )?;
    let conditions = conditions(&headers, "if-match", "if-none-match")?;
    let permit = engine
        .write_maintenance_pool()
        .acquire_batch(2, engine.fd_wait_timeout())
        .await
        .map_err(storage_error)?;
    let dst_bucket_for_deriv = dst_bucket.clone();
    let dst_key_for_deriv = dst_key.clone();
    let result = tokio::task::spawn_blocking(move || {
        check_provenance(&engine, &src_bucket, &source.meta, &provenance)?;
        let mut source_conditions = HeaderMap::new();
        for (source_name, target_name) in [
            ("x-amz-copy-source-if-match", header::IF_MATCH),
            ("x-amz-copy-source-if-none-match", header::IF_NONE_MATCH),
            (
                "x-amz-copy-source-if-unmodified-since",
                header::IF_UNMODIFIED_SINCE,
            ),
            (
                "x-amz-copy-source-if-modified-since",
                header::IF_MODIFIED_SINCE,
            ),
        ] {
            if let Some(value) = headers.get(source_name) {
                source_conditions.insert(target_name, value.clone());
            }
        }
        let tag = ETag::parse(&source.meta.etag).map_err(|_| s3_error(500, "InternalError"))?;
        if eval_conditional(
            ConditionalMethod::Get,
            Some(&tag),
            Some(Timestamp(source.meta.last_modified)),
            source_tag_conditions.0.as_ref(),
            date(source_conditions.get(header::IF_UNMODIFIED_SINCE)),
            source_tag_conditions.1.as_ref(),
            date(source_conditions.get(header::IF_MODIFIED_SINCE)),
        ) != ConditionalOutcome::Proceed
        {
            return Err(s3_error(412, "PreconditionFailed"));
        }
        let (content_type, metadata) = if directive == soko_s3_core::auth::MetadataDirective::Copy {
            (
                source.meta.content_type.clone(),
                source.meta.user_meta.clone(),
            )
        } else {
            let content_type = headers
                .get(header::CONTENT_TYPE)
                .and_then(|v| v.to_str().ok())
                .unwrap_or("application/octet-stream")
                .to_owned();
            let mut metadata = std::collections::BTreeMap::new();
            for (name, value) in &headers {
                if let Some(key) = name.as_str().strip_prefix("x-amz-meta-") {
                    metadata.insert(
                        key.to_owned(),
                        value
                            .to_str()
                            .map_err(|_| s3_error(400, "InvalidRequest"))?
                            .to_owned(),
                    );
                }
            }
            (content_type, metadata)
        };
        engine
            .copy_object_with_permit(
                &source,
                &dst_bucket,
                &dst_key,
                content_type,
                metadata,
                |current| {
                    write_precondition(current, &headers, ConditionalMethod::Put, &conditions)
                },
                Some(permit),
            )
            .map_err(storage_error)
    })
    .await
    .map_err(|_| s3_error(500, "InternalError"))??;
    if let Some(handle) = derivatives {
        handle.enqueue_if_eligible(
            dst_bucket_for_deriv,
            dst_key_for_deriv,
            result.generation,
            result.content_type.clone(),
        );
    }
    let body =
        soko_s3_core::xml::encode_copy_object_result_xml(&soko_s3_core::xml::CopyObjectResult {
            last_modified: Timestamp(result.last_modified)
                .format_iso8601()
                .map_err(|_| s3_error(500, "InternalError"))?,
            etag: result.etag,
        })
        .map_err(|_| s3_error(500, "InternalError"))?;
    Ok(crate::server::xml(body))
}
