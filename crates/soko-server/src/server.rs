//! HTTP/1.1 listener and request dispatch.

use std::{
    convert::Infallible,
    net::SocketAddr,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::{SystemTime, UNIX_EPOCH},
};

use bytes::Bytes;
use http::{Request, Response, StatusCode, header};
use http_body_util::{BodyExt, Empty, Full};
use hyper::{body::Incoming, server::conn::http1, service::service_fn};
use hyper_util::rt::TokioIo;
use soko_s3_core::{
    auth::{AuthDecision, ResolvedRoute, authorize_server, resolve_route},
    sigv4::verify_request,
    types::{BucketScope, HttpRequestHead, S3Error, S3Op, Timestamp},
    xml::{BucketItem, encode_list_buckets_xml},
};
use soko_storage::{StorageEngine, StorageError};
use tokio::{
    net::TcpListener,
    sync::oneshot,
    task::{JoinHandle, JoinSet},
};

use crate::{
    config::ServerConfig,
    response::{ResponseBody, error_response},
};

static REQUEST_SEQUENCE: AtomicU64 = AtomicU64::new(1);
type Clock = Arc<dyn Fn() -> Timestamp + Send + Sync>;

/// A running listener that can be stopped cleanly.
pub struct RunningServer {
    pub addr: SocketAddr,
    shutdown_tx: oneshot::Sender<()>,
    handle: JoinHandle<anyhow::Result<()>>,
}

impl RunningServer {
    /// Stops the listener and waits for its tasks.
    pub async fn shutdown(self) -> anyhow::Result<()> {
        let _ = self.shutdown_tx.send(());
        self.handle.await??;
        Ok(())
    }
}

/// Starts the HTTP server using the system clock.
pub async fn start_server(
    config: ServerConfig,
    engine: Arc<StorageEngine>,
) -> anyhow::Result<RunningServer> {
    start_server_with_clock(
        config,
        engine,
        Arc::new(|| {
            let seconds = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map_or(0, |d| d.as_secs());
            Timestamp(i64::try_from(seconds).unwrap_or(i64::MAX))
        }),
    )
    .await
}

/// Starts the HTTP server with an injectable authentication clock.
pub async fn start_server_with_clock(
    config: ServerConfig,
    engine: Arc<StorageEngine>,
    clock: Clock,
) -> anyhow::Result<RunningServer> {
    config.validate()?;
    let listener = TcpListener::bind(config.listen).await?;
    let addr = listener.local_addr()?;
    let config = Arc::new(config);
    let (shutdown_tx, mut shutdown_rx) = oneshot::channel();
    let handle = tokio::spawn(async move {
        let mut connections = JoinSet::new();
        loop {
            tokio::select! {
                _ = &mut shutdown_rx => break,
                accepted = listener.accept() => {
                    let (stream, _) = accepted?;
                    let (config, engine, clock) = (config.clone(), engine.clone(), clock.clone());
                    connections.spawn(async move {
                        let service = service_fn(move |request| {
                            handle_request(request, config.clone(), engine.clone(), clock.clone())
                        });
                        let _ = http1::Builder::new().keep_alive(true).serve_connection(TokioIo::new(stream), service).await;
                    });
                }
                Some(_) = connections.join_next(), if !connections.is_empty() => {}
            }
        }
        connections.abort_all();
        while connections.join_next().await.is_some() {}
        Ok(())
    });
    Ok(RunningServer {
        addr,
        shutdown_tx,
        handle,
    })
}

pub(crate) fn s3_error(status: u16, code: &str) -> S3Error {
    S3Error {
        status,
        code: code.into(),
        message: code.into(),
        resource: None,
        request_id: None,
    }
}

pub(crate) fn empty(status: StatusCode) -> Response<ResponseBody> {
    let body = Empty::<Bytes>::new()
        .map_err(|never| match never {})
        .boxed();
    let mut response = Response::new(body);
    *response.status_mut() = status;
    response
}

pub(crate) fn xml(body: String) -> Response<ResponseBody> {
    let mut response = Response::new(
        Full::new(Bytes::from(body))
            .map_err(|never| match never {})
            .boxed(),
    );
    response.headers_mut().insert(
        header::CONTENT_TYPE,
        http::HeaderValue::from_static("application/xml"),
    );
    response
}

pub(crate) fn storage_error(error: StorageError) -> S3Error {
    match error {
        StorageError::NoSuchBucket => s3_error(404, "NoSuchBucket"),
        StorageError::NoSuchKey => s3_error(404, "NoSuchKey"),
        StorageError::NoSuchUpload => s3_error(404, "NoSuchUpload"),
        StorageError::InvalidPart => s3_error(400, "InvalidPart"),
        StorageError::InvalidPartOrder => s3_error(400, "InvalidPartOrder"),
        StorageError::EntityTooSmall => s3_error(400, "EntityTooSmall"),
        StorageError::PreconditionFailed => s3_error(412, "PreconditionFailed"),
        StorageError::BucketAlreadyExists => s3_error(409, "BucketAlreadyExists"),
        StorageError::BucketNotEmpty => s3_error(409, "BucketNotEmpty"),
        _ => s3_error(500, "InternalError"),
    }
}

async fn handle_request(
    request: Request<Incoming>,
    config: Arc<ServerConfig>,
    engine: Arc<StorageEngine>,
    clock: Clock,
) -> Result<Response<ResponseBody>, Infallible> {
    let request_id = REQUEST_SEQUENCE.fetch_add(1, Ordering::Relaxed).to_string();
    let method = request.method().clone();
    let result = process_request(request, config, engine, clock).await;
    let mut response = match result {
        Ok(response) => response,
        Err(error) => error_response(&method, &error, &request_id),
    };
    if let Ok(value) = http::HeaderValue::from_str(&request_id) {
        response.headers_mut().insert("x-amz-request-id", value);
    }
    Ok(response)
}

async fn process_request(
    request: Request<Incoming>,
    config: Arc<ServerConfig>,
    engine: Arc<StorageEngine>,
    clock: Clock,
) -> Result<Response<ResponseBody>, S3Error> {
    let head = HttpRequestHead {
        method: request.method().clone(),
        uri: request.uri().to_string(),
        headers: request
            .headers()
            .iter()
            .map(|(name, value)| {
                value
                    .to_str()
                    .map(|value| (name.as_str().to_owned(), value.to_owned()))
            })
            .collect::<Result<Vec<_>, _>>()
            .map_err(|_| s3_error(400, "InvalidRequest"))?,
    };
    let route = resolve_route(&head, &config.virtual_host_domains)?;
    let has_body = matches!(
        route,
        ResolvedRoute::PutObject { .. }
            | ResolvedRoute::DeleteObjects { .. }
            | ResolvedRoute::UploadPart { .. }
            | ResolvedRoute::CompleteMultipartUpload { .. }
    );
    let verified = verify_request(
        &head,
        &config.region,
        clock(),
        config.allow_unsigned_payload,
        false,
        has_body,
        |id| config.keys.get(id),
    );
    let read_bucket = match &route {
        ResolvedRoute::HeadBucket { bucket }
        | ResolvedRoute::GetObject { bucket, .. }
        | ResolvedRoute::HeadObject { bucket, .. } => Some(bucket.as_str().to_owned()),
        _ => None,
    };
    let bucket_public = if let Some(bucket) = read_bucket {
        let engine = engine.clone();
        tokio::task::spawn_blocking(move || {
            engine
                .head_bucket(&bucket)
                .is_ok_and(|meta| meta.public_read)
        })
        .await
        .unwrap_or(false)
    } else {
        false
    };
    let public_read = config.public_read || bucket_public;
    let public_operation = public_read
        && matches!(
            route,
            ResolvedRoute::HeadBucket { .. }
                | ResolvedRoute::GetObject { .. }
                | ResolvedRoute::HeadObject { .. }
        );
    let auth = match verified {
        Ok(auth) => Some(auth),
        Err(_) if public_operation => None,
        Err(error) => return Err(error),
    };
    let (bucket, operation) = match &route {
        ResolvedRoute::ListBuckets => ("", S3Op::ListBuckets),
        ResolvedRoute::HeadBucket { bucket } => (bucket.as_str(), S3Op::HeadBucket),
        ResolvedRoute::CreateBucket { bucket } => (bucket.as_str(), S3Op::CreateBucket),
        ResolvedRoute::DeleteBucket { bucket } => (bucket.as_str(), S3Op::DeleteBucket),
        ResolvedRoute::ListObjectsV2 { bucket, .. } => (bucket.as_str(), S3Op::ListObjects),
        ResolvedRoute::DeleteObjects { bucket } => (bucket.as_str(), S3Op::DeleteObject),
        ResolvedRoute::GetObject { bucket, .. } => (bucket.as_str(), S3Op::GetObject),
        ResolvedRoute::HeadObject { bucket, .. } => (bucket.as_str(), S3Op::HeadObject),
        ResolvedRoute::PutObject { bucket, .. } => (bucket.as_str(), S3Op::PutObject),
        ResolvedRoute::CopyObject { dst_bucket, .. } => (dst_bucket.as_str(), S3Op::CopyObject),
        ResolvedRoute::DeleteObject { bucket, .. } => (bucket.as_str(), S3Op::DeleteObject),
        ResolvedRoute::CreateMultipartUpload { bucket, .. }
        | ResolvedRoute::UploadPart { bucket, .. }
        | ResolvedRoute::CompleteMultipartUpload { bucket, .. }
        | ResolvedRoute::AbortMultipartUpload { bucket, .. } => {
            (bucket.as_str(), S3Op::MultipartUpload)
        }
    };
    let key = auth
        .as_ref()
        .and_then(|auth| config.keys.get(&auth.access_key_id));
    if authorize_server(public_read, auth.is_some(), key, bucket, operation) != AuthDecision::Allow
    {
        return Err(s3_error(403, "AccessDenied"));
    }
    if let ResolvedRoute::CopyObject {
        src_bucket,
        src_key,
        dst_bucket,
        dst_key,
        metadata_directive,
    } = &route
    {
        crate::ops_object::validate_copy_conditions(request.headers())?;
        let source_bucket = src_bucket.as_str().to_owned();
        let cloned = engine.clone();
        let source_public =
            match tokio::task::spawn_blocking(move || cloned.head_bucket(&source_bucket))
                .await
                .map_err(|_| s3_error(500, "InternalError"))?
            {
                Ok(meta) => meta.public_read,
                Err(StorageError::NoSuchBucket) => false,
                Err(error) => return Err(storage_error(error)),
            } || config.public_read;
        if soko_s3_core::auth::authorize_copy(
            source_public,
            auth.is_some(),
            key,
            src_bucket.as_str(),
            dst_bucket.as_str(),
        ) != AuthDecision::Allow
        {
            return Err(s3_error(403, "AccessDenied"));
        }
        return crate::ops_object::copy(
            engine,
            src_bucket.as_str().to_owned(),
            src_key.as_str().to_owned(),
            dst_bucket.as_str().to_owned(),
            dst_key.as_str().to_owned(),
            *metadata_directive,
            request.headers().clone(),
        )
        .await;
    }
    match &route {
        ResolvedRoute::ListObjectsV2 {
            bucket,
            prefix,
            delimiter,
            max_keys,
            continuation_token,
            start_after,
        } => {
            let options = soko_storage::ListObjectsOptions {
                prefix: prefix.clone().unwrap_or_default(),
                delimiter: delimiter.clone(),
                start_after: start_after.clone(),
                continuation_token: continuation_token.clone(),
                max_keys: Some(*max_keys as usize),
            };
            return crate::ops_bucket::list(engine, bucket.as_str().to_owned(), options, *max_keys)
                .await;
        }
        ResolvedRoute::DeleteObjects { bucket } => {
            let auth = auth.ok_or_else(|| s3_error(403, "AccessDenied"))?;
            let secret = config
                .keys
                .get(&auth.access_key_id)
                .ok_or_else(|| s3_error(403, "AccessDenied"))?
                .secret_access_key
                .clone();
            return crate::ops_bucket::delete_objects(
                engine,
                bucket.as_str().to_owned(),
                request,
                auth,
                secret,
                config.allow_unsigned_payload,
            )
            .await;
        }
        _ => {}
    }
    match &route {
        ResolvedRoute::CreateMultipartUpload { bucket, key } => {
            return crate::ops_multipart::create(
                engine,
                bucket.as_str().to_owned(),
                key.as_str().to_owned(),
                &request,
            )
            .await;
        }
        ResolvedRoute::AbortMultipartUpload {
            bucket,
            key,
            upload_id,
        } => {
            return crate::ops_multipart::abort(
                engine,
                bucket.as_str().to_owned(),
                key.as_str().to_owned(),
                upload_id.clone(),
            )
            .await;
        }
        ResolvedRoute::UploadPart {
            bucket,
            key,
            upload_id,
            part_number,
        } => {
            let auth = auth.ok_or_else(|| s3_error(403, "AccessDenied"))?;
            let secret = config
                .keys
                .get(&auth.access_key_id)
                .ok_or_else(|| s3_error(403, "AccessDenied"))?
                .secret_access_key
                .clone();
            return crate::ops_multipart::upload(
                engine,
                bucket.as_str().to_owned(),
                key.as_str().to_owned(),
                upload_id.clone(),
                *part_number,
                request,
                crate::ops_multipart::BodyAuth {
                    auth,
                    secret,
                    allow_unsigned: config.allow_unsigned_payload,
                },
            )
            .await;
        }
        ResolvedRoute::CompleteMultipartUpload {
            bucket,
            key,
            upload_id,
        } => {
            let auth = auth.ok_or_else(|| s3_error(403, "AccessDenied"))?;
            let secret = config
                .keys
                .get(&auth.access_key_id)
                .ok_or_else(|| s3_error(403, "AccessDenied"))?
                .secret_access_key
                .clone();
            return crate::ops_multipart::complete(
                engine,
                bucket.as_str().to_owned(),
                key.as_str().to_owned(),
                upload_id.clone(),
                request,
                crate::ops_multipart::BodyAuth {
                    auth,
                    secret,
                    allow_unsigned: config.allow_unsigned_payload,
                },
            )
            .await;
        }
        _ => {}
    }
    match &route {
        ResolvedRoute::PutObject { bucket, key } => {
            let auth = auth.ok_or_else(|| s3_error(403, "AccessDenied"))?;
            let secret = config
                .keys
                .get(&auth.access_key_id)
                .ok_or_else(|| s3_error(403, "AccessDenied"))?
                .secret_access_key
                .clone();
            return crate::ops_object::put(
                engine,
                bucket.as_str().to_owned(),
                key.as_str().to_owned(),
                request,
                auth,
                secret,
                config.allow_unsigned_payload,
            )
            .await;
        }
        ResolvedRoute::DeleteObject { bucket, key } => {
            return crate::ops_object::delete(
                engine,
                bucket.as_str().to_owned(),
                key.as_str().to_owned(),
                request.headers().clone(),
            )
            .await;
        }
        _ => {}
    }
    match &route {
        ResolvedRoute::GetObject { bucket, key } | ResolvedRoute::HeadObject { bucket, key } => {
            return crate::ops_object::get(
                engine,
                bucket.as_str().to_owned(),
                key.as_str().to_owned(),
                request.method().clone(),
                request.headers().clone(),
                config.inline_read_threshold,
            )
            .await;
        }
        _ => {}
    }
    let scope = key.map(|key| key.scope.clone());
    tokio::task::spawn_blocking(move || match route {
        ResolvedRoute::ListBuckets => {
            let buckets = engine.list_buckets().map_err(storage_error)?;
            let mut items = Vec::new();
            for (name, meta) in buckets {
                if matches!(&scope, Some(BucketScope::AllowList(allowed)) if !allowed.contains(&name)) { continue; }
                let date = Timestamp(meta.created_at).format_iso8601().map_err(|_| s3_error(500, "InternalError"))?;
                items.push(BucketItem { name, creation_date: date });
            }
            let body = encode_list_buckets_xml(&items).map_err(|_| s3_error(500, "InternalError"))?;
            Ok(xml(body))
        }
        ResolvedRoute::HeadBucket { bucket } => { engine.head_bucket(bucket.as_str()).map_err(storage_error)?; Ok(empty(StatusCode::OK)) }
        ResolvedRoute::CreateBucket { bucket } => { engine.create_bucket(bucket.as_str(), false).map_err(storage_error)?; Ok(empty(StatusCode::OK)) }
        ResolvedRoute::DeleteBucket { bucket } => { engine.delete_bucket(bucket.as_str()).map_err(storage_error)?; Ok(empty(StatusCode::NO_CONTENT)) }
        _ => Err(s3_error(501, "NotImplemented")),
    }).await.map_err(|_| s3_error(500, "InternalError"))?
}
