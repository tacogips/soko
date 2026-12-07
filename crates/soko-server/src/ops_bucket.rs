//! Bucket management, listing, and batch deletion operations.

use std::{collections::BTreeMap, sync::Arc};

use http::{Request, Response, StatusCode};
use hyper::body::Incoming;
use soko_adapters::MountRegistry;
use soko_auth::AuthStore;
use soko_s3_core::{
    sigv4::VerifiedAuth,
    types::{BucketScope, KeyEntry, ObjectKey, S3Error, Timestamp},
    xml::{
        BucketItem, DeleteError, DeleteObjectsResult, ListObjectsV2Result, ObjectItem,
        encode_delete_objects_result_xml, encode_list_buckets_xml, encode_list_objects_v2_xml,
        parse_delete_objects_request_xml,
    },
};
use soko_storage::{ListObjectsOptions, StorageEngine};

use crate::{
    ops_multipart::verified_xml,
    response::ResponseBody,
    server::{empty, s3_error, storage_error, xml},
};

/// Merges native buckets and mounted adapter buckets (deduplicated and sorted).
pub async fn list_buckets(
    engine: Arc<StorageEngine>,
    mounts: MountRegistry,
    auth_store: Option<Arc<AuthStore>>,
    scope: Option<BucketScope>,
) -> Result<Response<ResponseBody>, S3Error> {
    tokio::task::spawn_blocking(move || {
        let mut by_name: BTreeMap<String, i64> = BTreeMap::new();
        for (name, meta) in engine.list_buckets().map_err(storage_error)? {
            by_name.insert(name, meta.created_at);
        }
        let mount_timestamps: BTreeMap<String, i64> = auth_store
            .as_ref()
            .and_then(|store| store.list_mounts().ok())
            .map(|records| {
                records
                    .into_iter()
                    .map(|rec| (rec.bucket, rec.created_at))
                    .collect()
            })
            .unwrap_or_default();
        for mounted in mounts.list() {
            let created_at = mount_timestamps.get(&mounted.bucket).copied().unwrap_or(0);
            by_name.entry(mounted.bucket).or_insert(created_at);
        }

        let mut items = Vec::with_capacity(by_name.len());
        for (name, created_at) in by_name {
            if matches!(&scope, Some(BucketScope::AllowList(allowed)) if !allowed.contains(&name)) {
                continue;
            }
            let creation_date = Timestamp(created_at)
                .format_iso8601()
                .map_err(|_| s3_error(500, "InternalError"))?;
            items.push(BucketItem {
                name,
                creation_date,
            });
        }
        let body = encode_list_buckets_xml(&items).map_err(|_| s3_error(500, "InternalError"))?;
        Ok(xml(body))
    })
    .await
    .map_err(|_| s3_error(500, "InternalError"))?
}

/// Handles `HeadBucket`, succeeding for both mounted adapter buckets and native buckets.
pub async fn head_bucket(
    engine: Arc<StorageEngine>,
    mounts: MountRegistry,
    bucket: String,
) -> Result<Response<ResponseBody>, S3Error> {
    if mounts.contains(&bucket) {
        return Ok(empty(StatusCode::OK));
    }
    tokio::task::spawn_blocking(move || {
        engine.head_bucket(&bucket).map_err(storage_error)?;
        Ok(empty(StatusCode::OK))
    })
    .await
    .map_err(|_| s3_error(500, "InternalError"))?
}

/// Handles `CreateBucket`, rejecting names colliding with mounted adapter buckets.
pub async fn create_bucket(
    engine: Arc<StorageEngine>,
    mounts: MountRegistry,
    bucket: String,
) -> Result<Response<ResponseBody>, S3Error> {
    if mounts.contains(&bucket) {
        return Err(s3_error(409, "BucketAlreadyOwnedByYou"));
    }
    tokio::task::spawn_blocking(move || {
        engine
            .create_bucket(&bucket, false)
            .map_err(storage_error)?;
        Ok(empty(StatusCode::OK))
    })
    .await
    .map_err(|_| s3_error(500, "InternalError"))?
}

/// Handles `DeleteBucket`, rejecting deletion of mounted adapter buckets.
pub async fn delete_bucket(
    engine: Arc<StorageEngine>,
    mounts: MountRegistry,
    bucket: String,
) -> Result<Response<ResponseBody>, S3Error> {
    if mounts.contains(&bucket) {
        return Err(s3_error(409, "Conflict"));
    }
    tokio::task::spawn_blocking(move || {
        engine.delete_bucket(&bucket).map_err(storage_error)?;
        Ok(empty(StatusCode::NO_CONTENT))
    })
    .await
    .map_err(|_| s3_error(500, "InternalError"))?
}

pub async fn list(
    engine: Arc<StorageEngine>,
    bucket: String,
    options: ListObjectsOptions,
    max_keys: u32,
    config_public_read: bool,
    sig_valid: bool,
    key: Option<KeyEntry>,
) -> Result<Response<ResponseBody>, S3Error> {
    let prefix = options.prefix.clone();
    let start_after = options.start_after.clone();
    let continuation_token = options.continuation_token.clone();
    let bucket_copy = bucket.clone();
    let page = tokio::task::spawn_blocking(move || {
        engine.list_objects_v2_filtered(&bucket_copy, &options, |meta, lookup| {
            let source = meta.derived_source.as_ref();
            let source_meta = source
                .map(|source| lookup(&source.src_bucket))
                .transpose()?
                .flatten();
            Ok(crate::derivatives_codec::authorize_cross_bucket_provenance(
                &bucket_copy,
                source,
                source_meta.as_ref(),
                config_public_read,
                sig_valid,
                key.as_ref(),
            ))
        })
    })
    .await
    .map_err(|_| s3_error(500, "InternalError"))?
    .map_err(storage_error)?;
    let mut contents = Vec::new();
    for (key, meta) in page.objects {
        contents.push(ObjectItem {
            key,
            last_modified: Timestamp(meta.last_modified)
                .format_iso8601()
                .map_err(|_| s3_error(500, "InternalError"))?,
            etag: meta.etag,
            size: meta.size,
        });
    }
    let result = ListObjectsV2Result {
        name: bucket,
        prefix,
        start_after,
        continuation_token,
        max_keys,
        is_truncated: page.next_continuation_token.is_some(),
        next_continuation_token: page.next_continuation_token,
        contents,
        common_prefixes: page.common_prefixes,
    };
    Ok(xml(
        encode_list_objects_v2_xml(&result).map_err(|_| s3_error(500, "InternalError"))?
    ))
}

pub async fn delete_objects(
    engine: Arc<StorageEngine>,
    bucket: String,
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
    let result = tokio::task::spawn_blocking(move || {
        engine.head_bucket(&bucket).map_err(storage_error)?;
        let mut result = DeleteObjectsResult {
            deleted: Vec::new(),
            errors: Vec::new(),
        };
        for key in parsed.keys {
            match engine.delete_object(&bucket, &key, |_| Ok(())) {
                Ok(_) if !parsed.quiet => result.deleted.push(key),
                Ok(_) => {}
                Err(error) => {
                    let error = storage_error(error);
                    result.errors.push(DeleteError {
                        key,
                        code: error.code,
                        message: error.message,
                    });
                }
            }
        }
        Ok::<_, S3Error>(result)
    })
    .await
    .map_err(|_| s3_error(500, "InternalError"))??;
    Ok(xml(
        encode_delete_objects_result_xml(&result).map_err(|_| s3_error(500, "InternalError"))?
    ))
}
