//! HTTP/1.1 listener and request dispatch.

use std::{
    convert::Infallible,
    net::SocketAddr,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use bytes::Bytes;
use http::{Request, Response, StatusCode, header};
use http_body_util::{BodyExt, Empty, Full};
use hyper::{body::Incoming, server::conn::http1, service::service_fn};
use hyper_util::rt::{TokioExecutor, TokioIo};
use soko_s3_core::{
    auth::{AuthDecision, ResolvedRoute, authorize_server, resolve_route},
    sigv4::verify_request,
    types::{BucketScope, HttpRequestHead, S3Error, S3Op, Timestamp},
    xml::{BucketItem, encode_list_buckets_xml},
};
use soko_storage::{BucketReadSnapshot, CompactOptions, StorageEngine, StorageError};
use tokio::{
    net::TcpListener,
    sync::{Semaphore, oneshot},
    task::{JoinHandle, JoinSet},
};

use crate::{
    config::{ServerConfig, ZeroCopyMode},
    derivatives::{DerivativeHandle, spawn_derivative_worker},
    ops_object::ProvenanceAuth,
    response::{ResponseBody, error_response},
};

static REQUEST_SEQUENCE: AtomicU64 = AtomicU64::new(1);
pub(crate) type Clock = Arc<dyn Fn() -> Timestamp + Send + Sync>;

pub(crate) fn next_request_id() -> String {
    REQUEST_SEQUENCE.fetch_add(1, Ordering::Relaxed).to_string()
}

/// A running listener that can be stopped cleanly.
pub struct RunningServer {
    pub addr: SocketAddr,
    shutdown_tx: oneshot::Sender<()>,
    pub(crate) handle: JoinHandle<anyhow::Result<()>>,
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
    let tls = match (&config.tls_cert, &config.tls_key) {
        (Some(cert), Some(key)) => Some(crate::tls::build_tls_acceptor(cert, key)?),
        _ => None,
    };
    let listener = TcpListener::bind(config.listen).await?;
    let addr = listener.local_addr()?;
    let config = Arc::new(config);

    let (derivatives, deriv_shutdown, deriv_task) = if config.derivatives.enabled {
        let (tx, rx) = oneshot::channel();
        let (handle, task) = spawn_derivative_worker(config.clone(), engine.clone(), rx);
        (Some(handle), Some(tx), Some(task))
    } else {
        (None, None, None)
    };

    let (compact_shutdown, compact_task) = if config.compact_interval_secs > 0 {
        let (tx, rx) = oneshot::channel();
        let task = spawn_compaction_timer(
            engine.clone(),
            config.compact_interval_secs,
            config.compact_dead_ratio,
            rx,
        );
        (Some(tx), Some(task))
    } else {
        (None, None)
    };

    let conn_sem = Arc::new(Semaphore::new(engine.max_connections()));
    let (shutdown_tx, mut shutdown_rx) = oneshot::channel();
    let handle = tokio::spawn(async move {
        let mut connections = JoinSet::new();
        'accept: loop {
            let permit = tokio::select! {
                _ = &mut shutdown_rx => break 'accept,
                Some(_) = connections.join_next(), if !connections.is_empty() => continue,
                acquired = conn_sem.clone().acquire_owned() => match acquired {
                    Ok(permit) => permit,
                    Err(_) => break 'accept,
                },
            };
            let (stream, _) = loop {
                tokio::select! {
                    _ = &mut shutdown_rx => {
                        drop(permit);
                        break 'accept;
                    }
                    accepted = listener.accept() => match accepted {
                        Ok(connection) => break connection,
                        Err(error) if matches!(error.raw_os_error(), Some(libc::ECONNABORTED | libc::ECONNRESET | libc::EMFILE | libc::ENFILE)) => {
                            tokio::time::sleep(Duration::from_millis(50)).await;
                        }
                        Err(error) => return Err(error.into()),
                    },
                    Some(_) = connections.join_next(), if !connections.is_empty() => {}
                }
            };
            let (config, engine, clock) = (config.clone(), engine.clone(), clock.clone());
            let tls = tls.clone();
            let derivatives = derivatives.clone();
            connections.spawn(async move {
                {
                    if let Some(acceptor) = tls {
                        let _permit = permit;
                        let service = service_fn(move |request| {
                            handle_request(
                                request,
                                config.clone(),
                                engine.clone(),
                                clock.clone(),
                                true,
                                derivatives.clone(),
                            )
                        });
                        if let Ok(Ok(stream)) = tokio::time::timeout(
                            std::time::Duration::from_secs(10),
                            acceptor.accept(stream),
                        )
                        .await
                        {
                            let builder =
                                hyper_util::server::conn::auto::Builder::new(TokioExecutor::new());
                            let _ = builder
                                .serve_connection(TokioIo::new(stream), service)
                                .await;
                        }
                    } else if config.zero_copy == ZeroCopyMode::Auto {
                        crate::fast_read::serve_plaintext_connection(
                            stream,
                            permit,
                            config,
                            engine,
                            clock,
                            derivatives,
                        )
                        .await;
                    } else {
                        let _permit = permit;
                        let service = service_fn(move |request| {
                            handle_request(
                                request,
                                config.clone(),
                                engine.clone(),
                                clock.clone(),
                                false,
                                derivatives.clone(),
                            )
                        });
                        let _ = http1::Builder::new()
                            .keep_alive(true)
                            .serve_connection(TokioIo::new(stream), service)
                            .await;
                    }
                }
            });
        }
        connections.abort_all();
        while connections.join_next().await.is_some() {}
        if let Some(tx) = compact_shutdown {
            let _ = tx.send(());
        }
        if let Some(task) = compact_task {
            let _ = task.await;
        }
        if let Some(tx) = deriv_shutdown {
            let _ = tx.send(());
        }
        if let Some(task) = deriv_task {
            let _ = task.await;
        }
        Ok(())
    });
    Ok(RunningServer {
        addr,
        shutdown_tx,
        handle,
    })
}

fn spawn_compaction_timer(
    engine: Arc<StorageEngine>,
    interval_secs: u64,
    min_dead_ratio: f64,
    mut shutdown: oneshot::Receiver<()>,
) -> JoinHandle<()> {
    tokio::spawn(async move {
        let mut interval = tokio::time::interval(Duration::from_secs(interval_secs));
        interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        // Skip the immediate initial tick at startup.
        interval.tick().await;
        loop {
            tokio::select! {
                _ = &mut shutdown => break,
                _ = interval.tick() => {
                    let permit = tokio::select! {
                        _ = &mut shutdown => break,
                        acquired = engine
                            .write_maintenance_pool()
                            .acquire_batch(2, engine.fd_wait_timeout()) => match acquired {
                                Ok(permit) => permit,
                                Err(err) => {
                                    tracing::warn!(?err, "background compaction skipped: permit unavailable");
                                    continue;
                                }
                            },
                    };
                    let engine_clone = Arc::clone(&engine);
                    let result = tokio::task::spawn_blocking(move || {
                        engine_clone.run_compaction(
                            &CompactOptions {
                                min_dead_ratio,
                                force: false,
                                seal_active: false,
                            },
                            Some(permit),
                        )
                    })
                    .await;
                    match result {
                        Ok(Ok(_)) => {}
                        Ok(Err(err)) => tracing::warn!(?err, "background compaction failed"),
                        Err(err) => tracing::warn!(?err, "background compaction task failed"),
                    }
                }
            }
        }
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
        StorageError::BucketAlreadyExists => s3_error(409, "BucketAlreadyOwnedByYou"),
        StorageError::BucketInstanceChanged => s3_error(503, "SlowDown"),
        StorageError::BucketNotEmpty => s3_error(409, "BucketNotEmpty"),
        StorageError::SlowDown => s3_error(503, "SlowDown"),
        _ => s3_error(500, "InternalError"),
    }
}

pub(crate) async fn authorize_read_request(
    head: &HttpRequestHead,
    bucket: &str,
    operation: S3Op,
    config: &ServerConfig,
    bucket_public: bool,
    clock: &Clock,
    is_tls: bool,
) -> Result<ProvenanceAuth, S3Error> {
    let verified = verify_request(
        head,
        &config.region,
        clock(),
        config.allow_unsigned_payload,
        is_tls,
        false,
        |id| config.keys.get(id),
    );
    let public_read = config.public_read || bucket_public;
    let auth = match verified {
        Ok(auth) => Some(auth),
        Err(_) if public_read => None,
        Err(error) => return Err(error),
    };
    let key = auth
        .as_ref()
        .and_then(|auth| config.keys.get(&auth.access_key_id));
    if authorize_server(public_read, auth.is_some(), key, bucket, operation) != AuthDecision::Allow
    {
        return Err(s3_error(403, "AccessDenied"));
    }
    Ok(ProvenanceAuth {
        public_read: config.public_read,
        sig_valid: auth.is_some(),
        key: key.cloned(),
    })
}

pub(crate) async fn handle_request(
    request: Request<Incoming>,
    config: Arc<ServerConfig>,
    engine: Arc<StorageEngine>,
    clock: Clock,
    is_tls: bool,
    derivatives: Option<DerivativeHandle>,
) -> Result<Response<ResponseBody>, Infallible> {
    let request_id = next_request_id();
    let method = request.method().clone();
    let result = process_request(
        request,
        config,
        engine,
        clock,
        is_tls,
        derivatives,
        &request_id,
    )
    .await;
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
    is_tls: bool,
    derivatives: Option<DerivativeHandle>,
    request_id: &str,
) -> Result<Response<ResponseBody>, S3Error> {
    let mut head = HttpRequestHead {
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
    crate::tls::validate_and_normalize_request_host(
        request.version(),
        request.uri(),
        &mut head.headers,
    )?;
    let effective_allow_unsigned = is_tls || config.allow_unsigned_payload;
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
        is_tls,
        has_body,
        |id| config.keys.get(id),
    );
    let read_object = match &route {
        ResolvedRoute::GetObject { bucket, key } | ResolvedRoute::HeadObject { bucket, key } => {
            Some((bucket.as_str().to_owned(), key.as_str().to_owned()))
        }
        _ => None,
    };
    let read_snapshot = if let Some((bucket, key)) = read_object {
        let engine = engine.clone();
        Some(
            tokio::task::spawn_blocking(move || engine.get_pinned_with_bucket(&bucket, &key))
                .await
                .map_err(|_| s3_error(500, "InternalError"))?
                .map_err(storage_error)?,
        )
    } else {
        None
    };
    let bucket_public = if let Some(snapshot) = &read_snapshot {
        matches!(snapshot, BucketReadSnapshot::Present { bucket, .. } if bucket.public_read)
    } else if let ResolvedRoute::HeadBucket { bucket } = &route {
        let bucket = bucket.as_str().to_owned();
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
    let provenance = crate::ops_object::ProvenanceAuth {
        public_read: config.public_read,
        sig_valid: auth.is_some(),
        key: key.cloned(),
    };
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
        let source_key = src_key.as_str().to_owned();
        let cloned = engine.clone();
        let source_snapshot = tokio::task::spawn_blocking(move || {
            cloned.get_pinned_with_bucket(&source_bucket, &source_key)
        })
        .await
        .map_err(|_| s3_error(500, "InternalError"))?
        .map_err(storage_error)?;
        let source_public = config.public_read
            || matches!(&source_snapshot, BucketReadSnapshot::Present { bucket, .. } if bucket.public_read);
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
        let source = match source_snapshot {
            BucketReadSnapshot::MissingBucket => return Err(s3_error(404, "NoSuchBucket")),
            BucketReadSnapshot::Present { object: None, .. } => {
                return Err(s3_error(404, "NoSuchKey"));
            }
            BucketReadSnapshot::Present {
                object: Some(object),
                ..
            } => object,
        };
        return crate::ops_object::copy(
            engine,
            source,
            src_bucket.as_str().to_owned(),
            src_key.as_str().to_owned(),
            dst_bucket.as_str().to_owned(),
            dst_key.as_str().to_owned(),
            *metadata_directive,
            crate::ops_object::CopyRequestContext {
                headers: request.headers().clone(),
                provenance,
                derivatives,
            },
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
            return crate::ops_bucket::list(
                engine,
                bucket.as_str().to_owned(),
                options,
                *max_keys,
                config.public_read,
                auth.is_some(),
                key.cloned(),
            )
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
                effective_allow_unsigned,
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
                    allow_unsigned: effective_allow_unsigned,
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
                    allow_unsigned: effective_allow_unsigned,
                },
                derivatives,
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
                effective_allow_unsigned,
                derivatives,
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
            let pinned = match read_snapshot.expect("object route has a snapshot") {
                BucketReadSnapshot::MissingBucket => return Err(s3_error(404, "NoSuchBucket")),
                BucketReadSnapshot::Present { object: None, .. } => {
                    return Err(s3_error(404, "NoSuchKey"));
                }
                BucketReadSnapshot::Present {
                    object: Some(object),
                    ..
                } => object,
            };
            return crate::ops_object::get(
                engine,
                pinned,
                bucket.as_str().to_owned(),
                key.as_str().to_owned(),
                request.method().clone(),
                request.headers().clone(),
                config.inline_read_threshold,
                provenance,
                request_id,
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
