//! GraphQL storage resolver primitives.

use std::collections::BTreeMap;

use serde_json::{Value, json};
use soko_s3_core::{
    auth::{AuthDecision, authorize_server},
    types::{BucketName, BucketScope, S3Op, Timestamp},
};
use soko_storage::{BucketMeta, StorageError};

use super::{GraphQlErrorItem, GraphQlPrincipal, budget::ExecutionBudget};
use crate::server::ServerContext;

fn error(code: &'static str, message: &'static str) -> GraphQlErrorItem {
    GraphQlErrorItem {
        message: message.into(),
        path: Vec::new(),
        extensions: json!({"code": code}),
    }
}

fn authorize(
    ctx: &ServerContext,
    principal: &GraphQlPrincipal,
    bucket: &str,
    public: bool,
    op: S3Op,
) -> Result<(), GraphQlErrorItem> {
    if authorize_server(
        ctx.config.public_read || public,
        principal.sig_valid,
        principal.key.as_ref(),
        bucket,
        op,
    ) == AuthDecision::Allow
    {
        Ok(())
    } else {
        Err(error("FORBIDDEN", "Access denied"))
    }
}

fn timestamp(seconds: i64) -> Result<String, GraphQlErrorItem> {
    Timestamp(seconds)
        .format_iso8601()
        .map_err(|_| error("INTERNAL_ERROR", "Invalid timestamp"))
}

fn native_bucket(name: &str, meta: &BucketMeta) -> Result<Value, GraphQlErrorItem> {
    Ok(json!({"name":name, "kind":"native", "readOnly":false,
        "publicRead":meta.public_read, "createdAt":timestamp(meta.created_at)?}))
}

fn mount_bucket(
    mount: &soko_adapters::MountedBucket,
    created_at: i64,
) -> Result<Value, GraphQlErrorItem> {
    Ok(
        json!({"name":mount.bucket, "kind":mount.config.kind().as_str(),
        "readOnly":mount.config.is_read_only(), "publicRead":mount.public_read,
        "createdAt":timestamp(created_at)?}),
    )
}

fn validate_bucket(name: &str) -> Result<(), GraphQlErrorItem> {
    BucketName::new(name)
        .map(|_| ())
        .map_err(|_| error("BAD_USER_INPUT", "Invalid bucket name"))
}

pub(crate) async fn buckets(
    ctx: &ServerContext,
    principal: &GraphQlPrincipal,
    budget: &mut ExecutionBudget,
) -> Result<Value, GraphQlErrorItem> {
    authorize(ctx, principal, "", false, S3Op::ListBuckets)?;
    let allowed = |name: &str| {
        !matches!(principal.key.as_ref().map(|key| &key.scope),
        Some(BucketScope::AllowList(names)) if !names.iter().any(|candidate| candidate == name))
    };
    let engine = ctx.engine.clone();
    let key = principal.key.clone();
    let remaining = budget.remaining_list_items();
    let native = tokio::task::spawn_blocking(move || {
        engine.list_buckets_bounded(remaining, |name| {
            !matches!(key.as_ref().map(|key| &key.scope),
                Some(BucketScope::AllowList(names)) if !names.iter().any(|candidate| candidate == name))
        })
    })
    .await
    .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?
    .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?
    .ok_or_else(|| error("PAYLOAD_TOO_LARGE", "List limit exceeded"))?;
    let mounts = ctx
        .mounts
        .list_bounded(remaining.saturating_sub(native.len()), |name| {
            allowed(name) && !native.iter().any(|(native_name, _)| native_name == name)
        })
        .ok_or_else(|| error("PAYLOAD_TOO_LARGE", "List limit exceeded"))?;
    let timestamps: BTreeMap<String, i64> = if let Some(store) = ctx.auth_store.clone() {
        let names: Vec<String> = mounts.iter().map(|mount| mount.bucket.clone()).collect();
        tokio::task::spawn_blocking(move || {
            names
                .into_iter()
                .map(|name| {
                    store
                        .get_mount(&name)
                        .map(|record| (name, record.map_or(0, |item| item.created_at)))
                })
                .collect::<Result<BTreeMap<_, _>, _>>()
        })
        .await
        .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?
        .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?
    } else {
        BTreeMap::new()
    };
    let mut items = BTreeMap::new();
    for (name, meta) in native {
        budget
            .reserve_bucket_item()
            .map_err(|_| error("PAYLOAD_TOO_LARGE", "List limit exceeded"))?;
        items.insert(name.clone(), native_bucket(&name, &meta)?);
    }
    for mount in mounts {
        budget
            .reserve_bucket_item()
            .map_err(|_| error("PAYLOAD_TOO_LARGE", "List limit exceeded"))?;
        let value = mount_bucket(&mount, timestamps.get(&mount.bucket).copied().unwrap_or(0))?;
        items.insert(mount.bucket, value);
    }
    let result = items.into_values().collect();
    Ok(Value::Array(result))
}

pub(crate) async fn bucket(
    ctx: &ServerContext,
    principal: &GraphQlPrincipal,
    name: &str,
) -> Result<Value, GraphQlErrorItem> {
    validate_bucket(name)?;
    let mount = ctx.mounts.get(name);
    let engine = ctx.engine.clone();
    let bucket_name = name.to_owned();
    let meta = tokio::task::spawn_blocking(move || engine.head_bucket(&bucket_name))
        .await
        .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?;
    let meta = match meta {
        Ok(meta) => Some(meta),
        Err(StorageError::NoSuchBucket) => None,
        Err(_) => return Err(error("INTERNAL_ERROR", "Storage failure")),
    };
    let public = mount
        .as_ref()
        .map(|m| m.public_read)
        .or_else(|| meta.as_ref().map(|m| m.public_read))
        .unwrap_or(false);
    authorize(ctx, principal, name, public, S3Op::HeadBucket)?;
    if let Some(mount) = mount {
        let created = match &ctx.auth_store {
            Some(store) => store
                .get_mount(name)
                .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?
                .map_or(0, |item| item.created_at),
            None => 0,
        };
        mount_bucket(&mount, created)
    } else if let Some(meta) = meta {
        native_bucket(name, &meta)
    } else {
        Ok(Value::Null)
    }
}

pub(crate) async fn create_bucket(
    ctx: &ServerContext,
    principal: &GraphQlPrincipal,
    name: &str,
    public: bool,
) -> Result<Value, GraphQlErrorItem> {
    authorize(ctx, principal, name, false, S3Op::CreateBucket)?;
    validate_bucket(name)?;
    if ctx.mounts.contains(name) {
        return Err(error("CONFLICT", "Bucket already exists"));
    }
    let engine = ctx.engine.clone();
    let name_owned = name.to_owned();
    let meta = tokio::task::spawn_blocking(move || {
        engine.create_bucket(&name_owned, public)?;
        engine.head_bucket(&name_owned)
    })
    .await
    .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?
    .map_err(|_| error("CONFLICT", "Bucket creation failed"))?;
    native_bucket(name, &meta)
}

pub(crate) async fn delete_bucket(
    ctx: &ServerContext,
    principal: &GraphQlPrincipal,
    name: &str,
) -> Result<Value, GraphQlErrorItem> {
    authorize(ctx, principal, name, false, S3Op::DeleteBucket)?;
    validate_bucket(name)?;
    if ctx.mounts.contains(name) {
        return Err(error("CONFLICT", "Mounted bucket cannot be deleted"));
    }
    let engine = ctx.engine.clone();
    let name = name.to_owned();
    let result = tokio::task::spawn_blocking(move || engine.delete_bucket(&name))
        .await
        .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?;
    match result {
        Ok(()) => Ok(Value::Bool(true)),
        Err(StorageError::NoSuchBucket) => Ok(Value::Bool(false)),
        Err(_) => Err(error("CONFLICT", "Bucket deletion failed")),
    }
}

/// Parameters for a metadata-only or bounded inline object read.
pub(crate) struct ObjectRead<'a> {
    pub bucket: &'a str,
    pub key: &'a str,
    pub offset: u64,
    pub length: Option<u64>,
    pub base64: bool,
    pub include_content: bool,
    pub head_only: bool,
}

enum ObjectLocation {
    Native(std::sync::Arc<soko_storage::PinnedObject>),
    Mounted(Box<soko_adapters::MountedBucket>),
}

pub(crate) async fn object(
    ctx: &ServerContext,
    principal: &GraphQlPrincipal,
    input: &ObjectRead<'_>,
    budget: &mut ExecutionBudget,
) -> Result<Value, GraphQlErrorItem> {
    use base64::Engine as _;
    let mount = ctx.mounts.get(input.bucket);
    let engine = ctx.engine.clone();
    let bucket = input.bucket.to_owned();
    let key = input.key.to_owned();
    let snapshot = if mount.is_none() {
        Some(
            tokio::task::spawn_blocking(move || engine.get_pinned_with_bucket(&bucket, &key))
                .await
                .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?
                .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?,
        )
    } else {
        None
    };
    let public = mount
        .as_ref()
        .map(|m| m.public_read)
        .or(match &snapshot {
            Some(soko_storage::BucketReadSnapshot::Present { bucket, .. }) => {
                Some(bucket.public_read)
            }
            _ => None,
        })
        .unwrap_or(false);
    authorize(
        ctx,
        principal,
        input.bucket,
        public,
        if input.head_only {
            S3Op::HeadObject
        } else {
            S3Op::GetObject
        },
    )?;
    validate_bucket(input.bucket)?;
    soko_s3_core::graphql::validate_s3_object_key_literal(input.key)
        .map_err(|_| error("BAD_USER_INPUT", "Invalid object key"))?;
    let (location, size, etag, modified, content_type, metadata) = if let Some(mount) = mount {
        let meta = match mount.adapter.head_object(input.key).await {
            Ok(meta) => meta,
            Err(soko_adapters::AdapterError::NotFound) => return Ok(Value::Null),
            Err(_) => return Err(error("INTERNAL_ERROR", "Storage failure")),
        };
        let stored = if let Some(store) = ctx.auth_store.clone() {
            let bucket = input.bucket.to_owned();
            let key = input.key.to_owned();
            tokio::task::spawn_blocking(move || store.get_object_meta(&bucket, &key))
                .await
                .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?
                .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?
        } else {
            None
        };
        let (content_type, metadata) = stored.map_or_else(
            || (meta.content_type.clone(), BTreeMap::new()),
            |record| {
                (
                    record.content_type.unwrap_or(meta.content_type.clone()),
                    record.user_meta,
                )
            },
        );
        (
            ObjectLocation::Mounted(Box::new(mount)),
            meta.size,
            meta.etag,
            meta.last_modified,
            content_type,
            metadata,
        )
    } else {
        let object = match snapshot {
            Some(soko_storage::BucketReadSnapshot::Present {
                object: Some(object),
                ..
            }) => object,
            _ => return Ok(Value::Null),
        };
        let provenance = crate::ops_object::ProvenanceAuth {
            public_read: ctx.config.public_read,
            sig_valid: principal.sig_valid,
            key: principal.key.clone(),
        };
        crate::ops_object::check_provenance(&ctx.engine, input.bucket, &object.meta, &provenance)
            .map_err(|_| error("FORBIDDEN", "Access denied"))?;
        let meta = &object.meta;
        let details = (
            meta.size,
            meta.etag.clone(),
            meta.last_modified,
            meta.content_type.clone(),
            meta.user_meta.clone(),
        );
        (
            ObjectLocation::Native(std::sync::Arc::new(object)),
            details.0,
            details.1,
            details.2,
            details.3,
            details.4,
        )
    };
    let length = input
        .length
        .unwrap_or_else(|| size.saturating_sub(input.offset));
    if input.offset > size
        || input
            .offset
            .checked_add(length)
            .is_none_or(|end| end > size)
    {
        return Err(error("RANGE_NOT_SATISFIABLE", "Invalid object range"));
    }
    let entries: Vec<_> = metadata
        .into_iter()
        .map(|(key, value)| json!({"key":key,"value":value}))
        .collect();
    let mut result = json!({"bucket":input.bucket, "key":input.key, "size":size, "etag":etag,
        "lastModified":timestamp(modified)?, "contentType":content_type, "userMeta":entries,
        "encoding":if input.base64 { "BASE64" } else { "UTF8" }, "byteLength":length});
    if !input.include_content {
        return Ok(result);
    }
    let raw_len =
        usize::try_from(length).map_err(|_| error("PAYLOAD_TOO_LARGE", "Object too large"))?;
    let min_encoded = if input.base64 {
        raw_len
            .checked_add(2)
            .and_then(|n| n.checked_div(3))
            .and_then(|n| n.checked_mul(4))
            .and_then(|n| n.checked_add(2))
    } else {
        raw_len.checked_add(2)
    }
    .ok_or_else(|| error("PAYLOAD_TOO_LARGE", "Object too large"))?;
    let overhead = serde_json::to_vec(&result)
        .map_err(|_| error("INTERNAL_ERROR", "Serialization failed"))?
        .len();
    budget
        .admit_raw_read(length, min_encoded, overhead)
        .map_err(|_| error("PAYLOAD_TOO_LARGE", "Response limit exceeded"))?;
    let data = if length == 0 {
        bytes::Bytes::new()
    } else {
        match location {
            ObjectLocation::Mounted(mount) => {
                mount
                    .adapter
                    .get_object(input.key, Some((input.offset, input.offset + length - 1)))
                    .await
                    .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?
                    .1
            }
            ObjectLocation::Native(object) => {
                let reader = ctx
                    .engine
                    .open_reader_async(&object)
                    .await
                    .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?;
                let engine = ctx.engine.clone();
                let offset = input.offset;
                tokio::task::spawn_blocking(move || {
                    engine.read_slice_owned_with_reader(&object, &reader, offset, length, true)
                })
                .await
                .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?
                .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?
            }
        }
    };
    let encoded_len = if input.base64 {
        min_encoded
    } else {
        let text = std::str::from_utf8(&data)
            .map_err(|_| error("BAD_USER_INPUT", "Content is not UTF-8; use BASE64"))?;
        super::budget::json_escaped_str_len(text)
    };
    let total = encoded_len
        .checked_add(overhead)
        .ok_or_else(|| error("PAYLOAD_TOO_LARGE", "Response limit exceeded"))?;
    budget
        .ensure_response_bytes(total)
        .map_err(|_| error("PAYLOAD_TOO_LARGE", "Response limit exceeded"))?;
    let content = if input.base64 {
        base64::engine::general_purpose::STANDARD.encode(&data)
    } else {
        std::str::from_utf8(&data)
            .map_err(|_| error("BAD_USER_INPUT", "Content is not UTF-8"))?
            .to_owned()
    };
    result["content"] = Value::String(content);
    Ok(result)
}

/// Validated parameters for a GraphQL object write.
pub(crate) struct ObjectWrite<'a> {
    pub bucket: &'a str,
    pub key: &'a str,
    pub content: &'a str,
    pub base64: bool,
    pub content_type: Option<&'a str>,
    pub user_meta: &'a [(String, String)],
}

pub(crate) async fn put_object(
    ctx: &ServerContext,
    principal: &GraphQlPrincipal,
    input: &ObjectWrite<'_>,
) -> Result<Value, GraphQlErrorItem> {
    use base64::Engine as _;
    use std::io::Write;
    authorize(ctx, principal, input.bucket, false, S3Op::PutObject)?;
    validate_bucket(input.bucket)?;
    soko_s3_core::graphql::validate_s3_object_key_literal(input.key)
        .map_err(|_| error("BAD_USER_INPUT", "Invalid object key"))?;
    let content_type = super::validate::validate_content_type(input.content_type)?;
    let user_meta = super::validate::validate_user_meta(input.user_meta)?;
    let max = usize::try_from(ctx.config.graphql_max_object_bytes)
        .map_err(|_| error("PAYLOAD_TOO_LARGE", "Object too large"))?;
    let max_encoded = max.saturating_add(2) / 3 * 4;
    if (input.base64 && input.content.len() > max_encoded)
        || (!input.base64 && input.content.len() > max)
    {
        return Err(error("PAYLOAD_TOO_LARGE", "Object too large"));
    }
    let bytes = if input.base64 {
        base64::engine::general_purpose::STANDARD
            .decode(input.content)
            .map_err(|_| error("BAD_USER_INPUT", "Invalid base64"))?
    } else {
        input.content.as_bytes().to_vec()
    };
    if bytes.len() > max {
        return Err(error("PAYLOAD_TOO_LARGE", "Object too large"));
    }
    let mount = ctx.mounts.get(input.bucket);
    if let Some(mount) = mount {
        if mount.adapter.is_read_only() {
            return Err(error("FORBIDDEN", "Mount is read only"));
        }
        let meta = mount
            .adapter
            .put_object(input.key, bytes::Bytes::from(bytes), Some(&content_type))
            .await
            .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?;
        if let Some(store) = ctx.auth_store.clone() {
            let bucket = input.bucket.to_owned();
            let key = input.key.to_owned();
            let ct = content_type.clone();
            let values = user_meta.clone();
            tokio::task::spawn_blocking(move || {
                store.put_object_meta(&bucket, &key, Some(&ct), &values)
            })
            .await
            .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?
            .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?;
        }
        return object_meta(
            input.bucket,
            input.key,
            meta.size,
            &meta.etag,
            meta.last_modified,
            &content_type,
            &user_meta,
        );
    }
    let permit = ctx
        .engine
        .write_maintenance_pool()
        .acquire_batch(1, ctx.engine.fd_wait_timeout())
        .await
        .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?;
    let engine = ctx.engine.clone();
    let bucket = input.bucket.to_owned();
    let key = input.key.to_owned();
    let ct = content_type.clone();
    let values = user_meta.clone();
    let meta = tokio::task::spawn_blocking(move || {
        if engine.packed_threshold_bytes() > 0
            && (bytes.len() as u64) < engine.packed_threshold_bytes()
        {
            let _permit = permit;
            engine.put_packed(&bucket, &key, &bytes, ct, values, None, |_| Ok(()))
        } else {
            let mut writer =
                engine.begin_blob_write_with_permit(Some(bytes.len() as u64), Some(permit))?;
            writer
                .write_all(&bytes)
                .map_err(soko_storage::StorageError::from)?;
            engine.publish_blob(&bucket, &key, writer.finish()?, ct, values, |_| Ok(()))
        }
    })
    .await
    .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?
    .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?;
    if let Some(derivatives) = &ctx.derivatives {
        derivatives.enqueue_if_eligible(
            input.bucket.to_owned(),
            input.key.to_owned(),
            meta.generation,
            meta.content_type.clone(),
        );
    }
    object_meta(
        input.bucket,
        input.key,
        meta.size,
        &meta.etag,
        meta.last_modified,
        &meta.content_type,
        &meta.user_meta,
    )
}

fn object_meta(
    bucket: &str,
    key: &str,
    size: u64,
    etag: &str,
    modified: i64,
    content_type: &str,
    metadata: &BTreeMap<String, String>,
) -> Result<Value, GraphQlErrorItem> {
    let entries: Vec<_> = metadata
        .iter()
        .map(|(key, value)| json!({"key":key,"value":value}))
        .collect();
    Ok(
        json!({"bucket":bucket,"key":key,"size":size,"etag":etag,"lastModified":timestamp(modified)?,
        "contentType":content_type,"userMeta":entries}),
    )
}

pub(crate) async fn delete_object(
    ctx: &ServerContext,
    principal: &GraphQlPrincipal,
    bucket: &str,
    key: &str,
) -> Result<Value, GraphQlErrorItem> {
    authorize(ctx, principal, bucket, false, S3Op::DeleteObject)?;
    validate_bucket(bucket)?;
    soko_s3_core::graphql::validate_s3_object_key_literal(key)
        .map_err(|_| error("BAD_USER_INPUT", "Invalid object key"))?;
    if let Some(mount) = ctx.mounts.get(bucket) {
        if mount.adapter.is_read_only() {
            return Err(error("FORBIDDEN", "Mount is read only"));
        }
        match mount.adapter.head_object(key).await {
            Err(soko_adapters::AdapterError::NotFound) => return Ok(Value::Bool(false)),
            Err(_) => return Err(error("INTERNAL_ERROR", "Storage failure")),
            Ok(_) => {}
        }
        mount
            .adapter
            .delete_object(key)
            .await
            .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?;
        if let Some(store) = ctx.auth_store.clone() {
            let bucket = bucket.to_owned();
            let key = key.to_owned();
            tokio::task::spawn_blocking(move || store.delete_object_meta(&bucket, &key))
                .await
                .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?
                .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?;
        }
        return Ok(Value::Bool(true));
    }
    let engine = ctx.engine.clone();
    let bucket = bucket.to_owned();
    let key = key.to_owned();
    let deleted =
        tokio::task::spawn_blocking(move || engine.delete_object(&bucket, &key, |_| Ok(())))
            .await
            .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?
            .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?;
    Ok(Value::Bool(deleted))
}

pub(crate) struct ObjectListInput<'a> {
    pub bucket: &'a str,
    pub prefix: &'a str,
    pub delimiter: Option<&'a str>,
    pub start_after: Option<&'a str>,
    pub continuation_token: Option<&'a str>,
    pub max_keys: u32,
}

pub(crate) async fn objects(
    ctx: &ServerContext,
    principal: &GraphQlPrincipal,
    input: &ObjectListInput<'_>,
    budget: &mut ExecutionBudget,
) -> Result<Value, GraphQlErrorItem> {
    authorize(ctx, principal, input.bucket, false, S3Op::ListObjects)?;
    validate_bucket(input.bucket)?;
    if [
        Some(input.prefix),
        input.delimiter,
        input.start_after,
        input.continuation_token,
    ]
    .into_iter()
    .flatten()
    .any(|value| {
        !value
            .chars()
            .all(soko_s3_core::types::is_valid_xml_1_0_char)
    }) {
        return Err(error("BAD_USER_INPUT", "Invalid listing filter"));
    }
    let max_keys = input.max_keys.clamp(1, 1000);
    let remaining = budget.remaining_list_items();
    let fetch_limit = (max_keys as usize).min(remaining.max(1));
    let (items, prefixes, next) = if let Some(mount) = ctx.mounts.get(input.bucket) {
        let request = soko_adapters::AdapterListRequest {
            prefix: input.prefix.to_owned(),
            delimiter: input.delimiter.map(str::to_owned),
            start_after: input.start_after.map(str::to_owned),
            continuation_token: input.continuation_token.map(str::to_owned),
            max_keys: fetch_limit as u32,
        };
        let page = mount
            .adapter
            .list_objects_v2(&request)
            .await
            .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?;
        let items = page
            .objects
            .into_iter()
            .map(|meta| {
                Ok(json!({"key":meta.key,"size":meta.size,
            "etag":meta.etag,"lastModified":timestamp(meta.last_modified)?}))
            })
            .collect::<Result<Vec<_>, GraphQlErrorItem>>()?;
        (items, page.common_prefixes, page.next_continuation_token)
    } else {
        let options = soko_storage::ListObjectsOptions {
            prefix: input.prefix.to_owned(),
            delimiter: input.delimiter.map(str::to_owned),
            start_after: input.start_after.map(str::to_owned),
            continuation_token: input.continuation_token.map(str::to_owned),
            max_keys: Some(fetch_limit),
        };
        let engine = ctx.engine.clone();
        let bucket = input.bucket.to_owned();
        let public = ctx.config.public_read;
        let sig_valid = principal.sig_valid;
        let key = principal.key.clone();
        let page = tokio::task::spawn_blocking(move || {
            engine.list_objects_v2_filtered(&bucket, &options, |meta, lookup| {
                let source = meta.derived_source.as_ref();
                let source_meta = source
                    .map(|source| lookup(&source.src_bucket))
                    .transpose()?
                    .flatten();
                Ok(crate::derivatives_codec::authorize_cross_bucket_provenance(
                    &bucket,
                    source,
                    source_meta.as_ref(),
                    public,
                    sig_valid,
                    key.as_ref(),
                ))
            })
        })
        .await
        .map_err(|_| error("INTERNAL_ERROR", "Storage failure"))?
        .map_err(|err| {
            if matches!(err, StorageError::NoSuchBucket) {
                error("NOT_FOUND", "Bucket not found")
            } else {
                error("INTERNAL_ERROR", "Storage failure")
            }
        })?;
        let items = page
            .objects
            .into_iter()
            .map(|(key, meta)| {
                Ok(json!({"key":key,"size":meta.size,
            "etag":meta.etag,"lastModified":timestamp(meta.last_modified)?}))
            })
            .collect::<Result<Vec<_>, GraphQlErrorItem>>()?;
        (items, page.common_prefixes, page.next_continuation_token)
    };
    let count = items.len() + prefixes.len();
    if (remaining == 0 && count > 0)
        || (remaining < max_keys as usize && count == remaining && next.is_some())
    {
        return Err(error("PAYLOAD_TOO_LARGE", "List limit exceeded"));
    }
    for _ in &items {
        budget
            .reserve_object_item()
            .map_err(|_| error("PAYLOAD_TOO_LARGE", "List limit exceeded"))?;
    }
    for _ in &prefixes {
        budget
            .charge_list_item(0)
            .map_err(|_| error("PAYLOAD_TOO_LARGE", "List limit exceeded"))?;
    }
    Ok(
        json!({"bucket":input.bucket,"prefix":input.prefix,"delimiter":input.delimiter,"maxKeys":max_keys,
        "isTruncated":next.is_some(),"nextContinuationToken":next,"objects":items,"commonPrefixes":prefixes}),
    )
}
