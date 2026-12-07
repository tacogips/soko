//! S3 protocol handlers for mounted storage adapter buckets (`LocalDir`, `SFTP`).

use std::{collections::BTreeMap, convert::Infallible, io::Write, sync::Arc};

use bytes::Bytes;
use http::{HeaderMap, Method, Request, Response, StatusCode, header};
use http_body_util::{BodyExt, Empty, Full};
use hyper::body::Incoming;
use soko_adapters::{AdapterError, AdapterListRequest, AdapterObjectMeta, MountedBucket};
use soko_auth::AuthStore;
use soko_s3_core::{
    auth::{AuthDecision, MetadataDirective, authorize_copy},
    conditional::{ConditionalMethod, ConditionalOutcome, eval_conditional},
    sigv4::VerifiedAuth,
    types::{ETag, KeyEntry, ObjectKey, S3Error, Timestamp},
    xml::{
        CopyObjectResult, DeleteError, DeleteObjectsResult, ListObjectsV2Result, ObjectItem,
        encode_copy_object_result_xml, encode_delete_objects_result_xml,
        encode_list_objects_v2_xml, parse_delete_objects_request_xml,
    },
};
use soko_storage::{BucketReadSnapshot, StorageEngine};

use crate::{
    derivatives::DerivativeHandle,
    ops_multipart::verified_xml,
    ops_object::{
        Conditions, ProvenanceAuth, check_provenance, conditions, date, evaluate_read_plan,
        parse_read_conditions, set, validate_copy_conditions,
    },
    ops_object_write::write_precondition,
    payload::PayloadVerifier,
    response::{ResponseBody, error_response},
    server::{s3_error, storage_error, xml},
};

/// Maps a [`soko_adapters::AdapterError`] to an S3 protocol error.
pub(crate) fn adapter_error(err: AdapterError) -> S3Error {
    match err {
        AdapterError::NotFound => s3_error(404, "NoSuchKey"),
        AdapterError::AccessDenied(_) | AdapterError::ReadOnly => s3_error(403, "AccessDenied"),
        AdapterError::InvalidKey(_) => s3_error(400, "InvalidArgument"),
        AdapterError::RangeNotSatisfiable => s3_error(416, "InvalidRange"),
        AdapterError::Connection(_) => s3_error(503, "ServiceUnavailable"),
        AdapterError::Io(_) => s3_error(500, "InternalError"),
    }
}

async fn load_sqlite_meta(
    auth_store: Option<Arc<AuthStore>>,
    bucket: String,
    key: String,
) -> Result<(Option<String>, BTreeMap<String, String>), S3Error> {
    let Some(store) = auth_store else {
        return Ok((None, BTreeMap::new()));
    };
    let record = tokio::task::spawn_blocking(move || store.get_object_meta(&bucket, &key))
        .await
        .map_err(|_| s3_error(500, "InternalError"))?
        .map_err(|_| s3_error(500, "InternalError"))?;
    Ok(match record {
        Some(rec) => (rec.content_type, rec.user_meta),
        None => (None, BTreeMap::new()),
    })
}

async fn persist_sqlite_meta(
    auth_store: Option<Arc<AuthStore>>,
    bucket: String,
    key: String,
    content_type: Option<String>,
    user_meta: BTreeMap<String, String>,
) -> Result<(), S3Error> {
    let Some(store) = auth_store else {
        return Ok(());
    };
    tokio::task::spawn_blocking(move || {
        if content_type.is_some() || !user_meta.is_empty() {
            store.put_object_meta(&bucket, &key, content_type.as_deref(), &user_meta)?;
        } else {
            store.delete_object_meta(&bucket, &key)?;
        }
        Ok::<(), soko_auth::AuthError>(())
    })
    .await
    .map_err(|_| s3_error(500, "InternalError"))?
    .map_err(|_| s3_error(500, "InternalError"))
}

async fn clear_sqlite_meta(
    auth_store: Option<Arc<AuthStore>>,
    bucket: String,
    key: String,
) -> Result<(), S3Error> {
    let Some(store) = auth_store else {
        return Ok(());
    };
    tokio::task::spawn_blocking(move || store.delete_object_meta(&bucket, &key))
        .await
        .map_err(|_| s3_error(500, "InternalError"))?
        .map_err(|_| s3_error(500, "InternalError"))?;
    Ok(())
}

fn extract_user_meta(headers: &HeaderMap) -> Result<BTreeMap<String, String>, S3Error> {
    let mut user_meta = BTreeMap::new();
    for (name, value) in headers {
        if let Some(meta_key) = name.as_str().strip_prefix("x-amz-meta-") {
            user_meta.insert(
                meta_key.to_owned(),
                value
                    .to_str()
                    .map_err(|_| s3_error(400, "InvalidRequest"))?
                    .to_owned(),
            );
        }
    }
    Ok(user_meta)
}

fn has_write_preconditions(headers: &HeaderMap, conds: &Conditions) -> bool {
    conds.0.is_some() || conds.1.is_some() || headers.contains_key(header::IF_UNMODIFIED_SINCE)
}

fn check_adapter_write_precondition(
    current: Option<&AdapterObjectMeta>,
    headers: &HeaderMap,
    method: ConditionalMethod,
    conds: &Conditions,
) -> Result<(), S3Error> {
    let parsed = current
        .map(|meta| ETag::parse(&meta.etag))
        .transpose()
        .map_err(|_| s3_error(500, "InternalError"))?;
    match eval_conditional(
        method,
        parsed.as_ref(),
        current.map(|meta| Timestamp(meta.last_modified)),
        conds.0.as_ref(),
        date(headers.get(header::IF_UNMODIFIED_SINCE)),
        conds.1.as_ref(),
        None,
    ) {
        ConditionalOutcome::Proceed => Ok(()),
        _ => Err(s3_error(412, "PreconditionFailed")),
    }
}

/// Handles `HEAD` and `GET` (including RFC 9110 conditionals and single-range `Range`)
/// for a mounted storage adapter bucket.
pub(crate) async fn head_or_get(
    mounted: MountedBucket,
    auth_store: Option<Arc<AuthStore>>,
    key: String,
    method: Method,
    headers: HeaderMap,
    request_id: &str,
) -> Result<Response<ResponseBody>, S3Error> {
    let (if_match, if_none_match) = parse_read_conditions(&headers)?;
    let meta = mounted
        .adapter
        .head_object(&key)
        .await
        .map_err(adapter_error)?;
    let (custom_ct, user_meta) =
        load_sqlite_meta(auth_store, mounted.bucket.clone(), key.clone()).await?;
    let content_type = custom_ct
        .filter(|ct| !ct.is_empty())
        .unwrap_or_else(|| meta.content_type.clone());

    let plan = evaluate_read_plan(
        &method,
        &headers,
        meta.size,
        &meta.etag,
        meta.last_modified,
        &content_type,
        &user_meta,
        if_match.as_ref(),
        if_none_match.as_ref(),
    )?;

    let status = plan.status;
    let mut response = match status {
        StatusCode::PRECONDITION_FAILED => {
            error_response(&method, &s3_error(412, "PreconditionFailed"), request_id)
        }
        StatusCode::RANGE_NOT_SATISFIABLE => {
            error_response(&method, &s3_error(416, "InvalidRange"), request_id)
        }
        _ => {
            let mut resp = Response::new(
                Empty::<Bytes>::new()
                    .map_err(|never: Infallible| match never {})
                    .boxed(),
            );
            *resp.status_mut() = status;
            resp
        }
    };

    for (name, value) in &plan.headers {
        let header_name = http::header::HeaderName::from_bytes(name.as_bytes())
            .map_err(|_| s3_error(500, "InternalError"))?;
        set(response.headers_mut(), header_name, value)?;
    }
    if method != Method::HEAD
        && matches!(
            status,
            StatusCode::PRECONDITION_FAILED | StatusCode::RANGE_NOT_SATISFIABLE
        )
    {
        set(
            response.headers_mut(),
            header::CONTENT_TYPE,
            "application/xml",
        )?;
    }

    if (status == StatusCode::OK || status == StatusCode::PARTIAL_CONTENT)
        && method != Method::HEAD
        && plan.length > 0
    {
        let range = if status == StatusCode::PARTIAL_CONTENT {
            let end = plan
                .offset
                .checked_add(plan.length)
                .and_then(|v| v.checked_sub(1))
                .ok_or_else(|| s3_error(500, "InternalError"))?;
            Some((plan.offset, end))
        } else {
            None
        };
        let (_, bytes) = mounted
            .adapter
            .get_object(&key, range)
            .await
            .map_err(adapter_error)?;
        *response.body_mut() = Full::new(bytes)
            .map_err(|never: Infallible| match never {})
            .boxed();
    }

    Ok(response)
}

/// Handles `PutObject` for a mounted storage adapter bucket.
#[allow(clippy::too_many_arguments)]
pub(crate) async fn put(
    mounted: MountedBucket,
    auth_store: Option<Arc<AuthStore>>,
    key: String,
    request: Request<Incoming>,
    auth: VerifiedAuth,
    secret: String,
    allow_unsigned: bool,
) -> Result<Response<ResponseBody>, S3Error> {
    if mounted.adapter.is_read_only() {
        return Err(s3_error(403, "AccessDenied"));
    }
    let headers = request.headers().clone();
    let conds = conditions(&headers, "if-match", "if-none-match")?;
    let md5 = headers
        .get("content-md5")
        .map(|v| v.to_str().map_err(|_| s3_error(400, "InvalidDigest")))
        .transpose()?;
    let mut verifier = PayloadVerifier::new(&auth, &secret, md5, allow_unsigned)?;
    let mut buf = Vec::new();
    let mut body = request.into_body();
    while let Some(frame) = body.frame().await {
        let frame = frame.map_err(|_| s3_error(400, "IncompleteBody"))?;
        if let Ok(bytes) = frame.into_data() {
            let decoded = verifier.feed(&bytes)?;
            buf.extend_from_slice(&decoded);
        }
    }
    verifier.finish()?;

    if has_write_preconditions(&headers, &conds) {
        let current = match mounted.adapter.head_object(&key).await {
            Ok(meta) => Some(meta),
            Err(AdapterError::NotFound) => None,
            Err(err) => return Err(adapter_error(err)),
        };
        check_adapter_write_precondition(
            current.as_ref(),
            &headers,
            ConditionalMethod::Put,
            &conds,
        )?;
    }

    let explicit_ct = headers
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .map(str::to_owned);
    let user_meta = extract_user_meta(&headers)?;

    let meta = mounted
        .adapter
        .put_object(&key, Bytes::from(buf), explicit_ct.as_deref())
        .await
        .map_err(adapter_error)?;

    persist_sqlite_meta(auth_store, mounted.bucket, key, explicit_ct, user_meta).await?;

    let mut response = Response::new(
        Empty::<Bytes>::new()
            .map_err(|never: Infallible| match never {})
            .boxed(),
    );
    set(response.headers_mut(), header::ETAG, &meta.etag)?;
    Ok(response)
}

/// Handles `DeleteObject` for a mounted storage adapter bucket.
pub(crate) async fn delete(
    mounted: MountedBucket,
    auth_store: Option<Arc<AuthStore>>,
    key: String,
    headers: HeaderMap,
) -> Result<Response<ResponseBody>, S3Error> {
    if mounted.adapter.is_read_only() {
        return Err(s3_error(403, "AccessDenied"));
    }
    let conds = conditions(&headers, "if-match", "if-none-match")?;
    if has_write_preconditions(&headers, &conds) {
        let current = match mounted.adapter.head_object(&key).await {
            Ok(meta) => Some(meta),
            Err(AdapterError::NotFound) => None,
            Err(err) => return Err(adapter_error(err)),
        };
        check_adapter_write_precondition(
            current.as_ref(),
            &headers,
            ConditionalMethod::Delete,
            &conds,
        )?;
    }
    mounted
        .adapter
        .delete_object(&key)
        .await
        .map_err(adapter_error)?;
    clear_sqlite_meta(auth_store, mounted.bucket, key).await?;
    let mut response = Response::new(
        Empty::<Bytes>::new()
            .map_err(|never: Infallible| match never {})
            .boxed(),
    );
    *response.status_mut() = StatusCode::NO_CONTENT;
    Ok(response)
}

/// Handles `DeleteObjects` batch deletion for a mounted storage adapter bucket.
pub(crate) async fn delete_objects(
    mounted: MountedBucket,
    auth_store: Option<Arc<AuthStore>>,
    request: Request<Incoming>,
    auth: VerifiedAuth,
    secret: String,
    allow_unsigned: bool,
) -> Result<Response<ResponseBody>, S3Error> {
    let data = verified_xml(request, &auth, &secret, allow_unsigned).await?;
    let input = std::str::from_utf8(&data).map_err(|_| s3_error(400, "MalformedXML"))?;
    let parsed =
        parse_delete_objects_request_xml(input).map_err(|_| s3_error(400, "MalformedXML"))?;
    if parsed.keys.len() > 1000 || parsed.keys.iter().any(|key| ObjectKey::new(key).is_err()) {
        return Err(s3_error(400, "MalformedXML"));
    }

    let mut result = DeleteObjectsResult {
        deleted: Vec::new(),
        errors: Vec::new(),
    };
    for key in parsed.keys {
        match mounted.adapter.delete_object(&key).await {
            Ok(()) => {
                let _ = clear_sqlite_meta(auth_store.clone(), mounted.bucket.clone(), key.clone())
                    .await;
                if !parsed.quiet {
                    result.deleted.push(key);
                }
            }
            Err(err) => {
                let err = adapter_error(err);
                result.errors.push(DeleteError {
                    key,
                    code: err.code,
                    message: err.message,
                });
            }
        }
    }

    Ok(xml(
        encode_delete_objects_result_xml(&result).map_err(|_| s3_error(500, "InternalError"))?
    ))
}

/// Handles `ListObjectsV2` for a mounted storage adapter bucket.
pub(crate) async fn list_objects_v2(
    mounted: MountedBucket,
    prefix: String,
    delimiter: Option<String>,
    start_after: Option<String>,
    continuation_token: Option<String>,
    max_keys: u32,
) -> Result<Response<ResponseBody>, S3Error> {
    let req = AdapterListRequest {
        prefix: prefix.clone(),
        delimiter,
        start_after: start_after.clone(),
        continuation_token: continuation_token.clone(),
        max_keys,
    };
    let page = mounted
        .adapter
        .list_objects_v2(&req)
        .await
        .map_err(adapter_error)?;

    let mut contents = Vec::with_capacity(page.objects.len());
    for obj in page.objects {
        contents.push(ObjectItem {
            key: obj.key,
            last_modified: Timestamp(obj.last_modified)
                .format_iso8601()
                .map_err(|_| s3_error(500, "InternalError"))?,
            etag: obj.etag,
            size: obj.size,
        });
    }

    let result = ListObjectsV2Result {
        name: mounted.bucket,
        prefix,
        start_after,
        continuation_token,
        max_keys,
        is_truncated: page.is_truncated,
        next_continuation_token: page.next_continuation_token,
        contents,
        common_prefixes: page.common_prefixes,
    };

    Ok(xml(
        encode_list_objects_v2_xml(&result).map_err(|_| s3_error(500, "InternalError"))?
    ))
}

/// Request context for cross-backend `CopyObject` involving at least one mounted adapter.
pub(crate) struct AdapterCopyRequest {
    pub src_bucket: String,
    pub src_key: String,
    pub src_mount: Option<MountedBucket>,
    pub dst_bucket: String,
    pub dst_key: String,
    pub dst_mount: Option<MountedBucket>,
    pub directive: MetadataDirective,
    pub headers: HeaderMap,
    pub config_public_read: bool,
    pub sig_valid: bool,
    pub key: Option<KeyEntry>,
    pub derivatives: Option<DerivativeHandle>,
}

/// Handles `CopyObject` when either the source or destination (or both) is a mounted adapter.
pub(crate) async fn copy_object(
    engine: Arc<StorageEngine>,
    auth_store: Option<Arc<AuthStore>>,
    req: AdapterCopyRequest,
) -> Result<Response<ResponseBody>, S3Error> {
    validate_copy_conditions(&req.headers)?;

    let source_tag_conditions = conditions(
        &req.headers,
        "x-amz-copy-source-if-match",
        "x-amz-copy-source-if-none-match",
    )?;
    let dst_conditions = conditions(&req.headers, "if-match", "if-none-match")?;

    // 1. Resolve source metadata, enforce dual-bucket SigV4 copy authorization, and read source bytes.
    let (src_bytes, src_etag, src_last_modified, src_ct, src_user_meta) = if let Some(src_mount) =
        req.src_mount
    {
        let source_public = req.config_public_read || src_mount.public_read;
        if authorize_copy(
            source_public,
            req.sig_valid,
            req.key.as_ref(),
            &req.src_bucket,
            &req.dst_bucket,
        ) != AuthDecision::Allow
        {
            return Err(s3_error(403, "AccessDenied"));
        }
        let meta = src_mount
            .adapter
            .head_object(&req.src_key)
            .await
            .map_err(adapter_error)?;
        check_copy_source_conditions(
            &meta.etag,
            meta.last_modified,
            &req.headers,
            &source_tag_conditions,
        )?;
        let (custom_ct, user_meta) = load_sqlite_meta(
            auth_store.clone(),
            req.src_bucket.clone(),
            req.src_key.clone(),
        )
        .await?;
        let (_, bytes) = src_mount
            .adapter
            .get_object(&req.src_key, None)
            .await
            .map_err(adapter_error)?;
        let ct = custom_ct
            .filter(|ct| !ct.is_empty())
            .unwrap_or(meta.content_type);
        (bytes, meta.etag, meta.last_modified, ct, user_meta)
    } else {
        let cloned_engine = engine.clone();
        let sb = req.src_bucket.clone();
        let sk = req.src_key.clone();
        let snapshot =
            tokio::task::spawn_blocking(move || cloned_engine.get_pinned_with_bucket(&sb, &sk))
                .await
                .map_err(|_| s3_error(500, "InternalError"))?
                .map_err(storage_error)?;

        let source_public = req.config_public_read
            || matches!(&snapshot, BucketReadSnapshot::Present { bucket, .. } if bucket.public_read);
        if authorize_copy(
            source_public,
            req.sig_valid,
            req.key.as_ref(),
            &req.src_bucket,
            &req.dst_bucket,
        ) != AuthDecision::Allow
        {
            return Err(s3_error(403, "AccessDenied"));
        }
        let pinned = match snapshot {
            BucketReadSnapshot::MissingBucket => return Err(s3_error(404, "NoSuchBucket")),
            BucketReadSnapshot::Present { object: None, .. } => {
                return Err(s3_error(404, "NoSuchKey"));
            }
            BucketReadSnapshot::Present {
                object: Some(object),
                ..
            } => object,
        };
        let provenance = ProvenanceAuth {
            public_read: req.config_public_read,
            sig_valid: req.sig_valid,
            key: req.key.clone(),
        };
        let cloned_engine = engine.clone();
        let sb = req.src_bucket.clone();
        let pinned = tokio::task::spawn_blocking(move || {
            check_provenance(&cloned_engine, &sb, &pinned.meta, &provenance)?;
            Ok::<_, S3Error>(pinned)
        })
        .await
        .map_err(|_| s3_error(500, "InternalError"))??;

        check_copy_source_conditions(
            &pinned.meta.etag,
            pinned.meta.last_modified,
            &req.headers,
            &source_tag_conditions,
        )?;

        let pinned = Arc::new(pinned);
        let bytes = if pinned.meta.size == 0 {
            Bytes::new()
        } else {
            let reader = engine
                .open_reader_async(&pinned)
                .await
                .map_err(storage_error)?;
            let cloned_engine = engine.clone();
            let size = pinned.meta.size;
            let pinned_read = Arc::clone(&pinned);
            tokio::task::spawn_blocking(move || {
                cloned_engine.read_slice_owned_with_reader(&pinned_read, &reader, 0, size, false)
            })
            .await
            .map_err(|_| s3_error(500, "InternalError"))?
            .map_err(storage_error)?
        };
        (
            bytes,
            pinned.meta.etag.clone(),
            pinned.meta.last_modified,
            pinned.meta.content_type.clone(),
            pinned.meta.user_meta.clone(),
        )
    };
    let _ = (src_etag, src_last_modified);

    // 2. Resolve destination metadata according to MetadataDirective.
    let (dst_ct, dst_user_meta) = if req.directive == MetadataDirective::Copy {
        (src_ct, src_user_meta)
    } else {
        let ct = req
            .headers
            .get(header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("application/octet-stream")
            .to_owned();
        let meta = extract_user_meta(&req.headers)?;
        (ct, meta)
    };

    // 3. Write to destination (adapter or native StorageEngine).
    let (result_etag, result_last_modified) = if let Some(dst_mount) = req.dst_mount {
        if dst_mount.adapter.is_read_only() {
            return Err(s3_error(403, "AccessDenied"));
        }
        if has_write_preconditions(&req.headers, &dst_conditions) {
            let current = match dst_mount.adapter.head_object(&req.dst_key).await {
                Ok(meta) => Some(meta),
                Err(AdapterError::NotFound) => None,
                Err(err) => return Err(adapter_error(err)),
            };
            check_adapter_write_precondition(
                current.as_ref(),
                &req.headers,
                ConditionalMethod::Put,
                &dst_conditions,
            )?;
        }
        let meta = dst_mount
            .adapter
            .put_object(&req.dst_key, src_bytes, Some(&dst_ct))
            .await
            .map_err(adapter_error)?;
        persist_sqlite_meta(
            auth_store,
            dst_mount.bucket,
            req.dst_key,
            Some(dst_ct),
            dst_user_meta,
        )
        .await?;
        (meta.etag, meta.last_modified)
    } else {
        let packed_threshold = engine.packed_threshold_bytes();
        let headers = req.headers.clone();
        let dst_bucket_for_deriv = req.dst_bucket.clone();
        let dst_key_for_deriv = req.dst_key.clone();
        let permit = engine
            .write_maintenance_pool()
            .acquire_batch(1, engine.fd_wait_timeout())
            .await
            .map_err(storage_error)?;
        let meta = if packed_threshold > 0 && (src_bytes.len() as u64) < packed_threshold {
            tokio::task::spawn_blocking(move || {
                let _permit = permit;
                engine.put_packed(
                    &req.dst_bucket,
                    &req.dst_key,
                    &src_bytes,
                    dst_ct,
                    dst_user_meta,
                    None,
                    |current| {
                        write_precondition(
                            current,
                            &headers,
                            ConditionalMethod::Put,
                            &dst_conditions,
                        )
                    },
                )
            })
            .await
            .map_err(|_| s3_error(500, "InternalError"))?
            .map_err(storage_error)?
        } else {
            tokio::task::spawn_blocking(move || {
                let mut writer = engine
                    .begin_blob_write_with_permit(Some(src_bytes.len() as u64), Some(permit))?;
                writer
                    .write_all(&src_bytes)
                    .map_err(soko_storage::StorageError::Io)?;
                let staged = writer.finish()?;
                engine.publish_blob(
                    &req.dst_bucket,
                    &req.dst_key,
                    staged,
                    dst_ct,
                    dst_user_meta,
                    |current| {
                        write_precondition(
                            current,
                            &headers,
                            ConditionalMethod::Put,
                            &dst_conditions,
                        )
                    },
                )
            })
            .await
            .map_err(|_| s3_error(500, "InternalError"))?
            .map_err(storage_error)?
        };
        if let Some(handle) = req.derivatives {
            handle.enqueue_if_eligible(
                dst_bucket_for_deriv,
                dst_key_for_deriv,
                meta.generation,
                meta.content_type.clone(),
            );
        }
        (meta.etag, meta.last_modified)
    };

    let body = encode_copy_object_result_xml(&CopyObjectResult {
        last_modified: Timestamp(result_last_modified)
            .format_iso8601()
            .map_err(|_| s3_error(500, "InternalError"))?,
        etag: result_etag,
    })
    .map_err(|_| s3_error(500, "InternalError"))?;
    Ok(xml(body))
}

fn check_copy_source_conditions(
    etag: &str,
    last_modified: i64,
    headers: &HeaderMap,
    source_tag_conditions: &Conditions,
) -> Result<(), S3Error> {
    let tag = ETag::parse(etag).map_err(|_| s3_error(500, "InternalError"))?;
    if eval_conditional(
        ConditionalMethod::Get,
        Some(&tag),
        Some(Timestamp(last_modified)),
        source_tag_conditions.0.as_ref(),
        date(headers.get("x-amz-copy-source-if-unmodified-since")),
        source_tag_conditions.1.as_ref(),
        date(headers.get("x-amz-copy-source-if-modified-since")),
    ) != ConditionalOutcome::Proceed
    {
        return Err(s3_error(412, "PreconditionFailed"));
    }
    Ok(())
}
