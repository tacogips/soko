//! Plaintext HTTP/1.1 zero-copy fast path with seamless Hyper handoff.

use std::{
    ops::{Deref, DerefMut},
    os::fd::{AsFd, BorrowedFd},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};

use bytes::{Buf, Bytes, BytesMut};
use http::{HeaderMap, HeaderName, HeaderValue, Method, StatusCode};
use hyper::{server::conn::http1, service::service_fn};
use hyper_util::rt::TokioIo;
use soko_s3_core::{
    auth::{ResolvedRoute, resolve_route},
    types::{S3Error, S3Op},
    xml::encode_error_xml,
};
use soko_storage::{BucketReadSnapshot, StorageEngine};
use tokio::{io::AsyncReadExt, net::TcpStream};

use crate::{
    config::ServerConfig,
    derivatives::DerivativeHandle,
    ops_object,
    sendfile::{
        PrefixedIo, RawParseOutcome, SendControl, SendOutcome, format_http1_headers,
        sendfile_response_with_control, try_parse_eligible_request,
        write_all_raw_response_with_control,
    },
    server::{
        Clock, authorize_read_request, handle_request, next_request_id, s3_error, storage_error,
    },
};

const MAX_HEADER_BYTES: usize = 65_536;

struct FastConnection {
    stream: TcpStream,
    _permit: tokio::sync::OwnedSemaphorePermit,
    control: SendControl,
}
impl Deref for FastConnection {
    type Target = TcpStream;
    fn deref(&self) -> &Self::Target {
        &self.stream
    }
}
impl DerefMut for FastConnection {
    fn deref_mut(&mut self) -> &mut Self::Target {
        &mut self.stream
    }
}
impl AsFd for FastConnection {
    fn as_fd(&self) -> BorrowedFd<'_> {
        self.stream.as_fd()
    }
}
struct CancelOnDrop(Arc<AtomicBool>);
impl Drop for CancelOnDrop {
    fn drop(&mut self) {
        self.0.store(true, Ordering::Release);
    }
}

/// Serves a plaintext HTTP/1.1 connection using zero-copy `sendfile` for eligible reads
/// and handing off all other requests to Hyper before emitting any raw bytes.
pub(crate) async fn serve_plaintext_connection(
    stream: TcpStream,
    permit: tokio::sync::OwnedSemaphorePermit,
    config: Arc<ServerConfig>,
    engine: Arc<StorageEngine>,
    clock: Clock,
    derivatives: Option<DerivativeHandle>,
) {
    let cancelled = Arc::new(AtomicBool::new(false));
    let _cancel_on_drop = CancelOnDrop(cancelled.clone());
    let mut stream = FastConnection {
        stream,
        _permit: permit,
        control: SendControl::new(cancelled, Duration::from_secs(30)),
    };
    let mut read_buf = BytesMut::with_capacity(4096);
    loop {
        match try_parse_eligible_request(&read_buf, MAX_HEADER_BYTES) {
            RawParseOutcome::NeedMoreBytes => match stream.read_buf(&mut read_buf).await {
                Ok(0) => {
                    if !read_buf.is_empty() {
                        handoff_to_hyper(read_buf, stream, config, engine, clock, derivatives)
                            .await;
                    }
                    return;
                }
                Ok(_) => continue,
                Err(_) => return,
            },
            RawParseOutcome::Eof => return,
            RawParseOutcome::HandoffToHyper => {
                handoff_to_hyper(read_buf, stream, config, engine, clock, derivatives).await;
                return;
            }
            RawParseOutcome::Eligible {
                mut head,
                keep_alive,
                consumed,
            } => {
                let Ok(uri) = head.uri.parse::<http::Uri>() else {
                    handoff_to_hyper(read_buf, stream, config, engine, clock, derivatives).await;
                    return;
                };
                if crate::tls::normalize_request_host(&uri, &mut head.headers).is_err() {
                    handoff_to_hyper(read_buf, stream, config, engine, clock, derivatives).await;
                    return;
                }
                let (bucket, key, op) = match resolve_route(&head, &config.virtual_host_domains) {
                    Ok(ResolvedRoute::GetObject { bucket, key }) => (bucket, key, S3Op::GetObject),
                    Ok(ResolvedRoute::HeadObject { bucket, key }) => {
                        (bucket, key, S3Op::HeadObject)
                    }
                    _ => {
                        handoff_to_hyper(read_buf, stream, config, engine, clock, derivatives)
                            .await;
                        return;
                    }
                };

                // Committed to fast path: consume only this request's header bytes,
                // preserving any pipelined next-request bytes in `read_buf`.
                read_buf.advance(consumed);
                let request_id = next_request_id();
                let next = handle_fast_object_read(
                    stream,
                    &head,
                    bucket.as_str(),
                    key.as_str(),
                    op,
                    keep_alive,
                    &request_id,
                    &config,
                    &engine,
                    &clock,
                )
                .await;
                match next {
                    Some(returned_stream) if keep_alive => stream = returned_stream,
                    _ => return,
                }
            }
        }
    }
}

async fn handoff_to_hyper(
    read_buf: BytesMut,
    stream: FastConnection,
    config: Arc<ServerConfig>,
    engine: Arc<StorageEngine>,
    clock: Clock,
    derivatives: Option<DerivativeHandle>,
) {
    let FastConnection {
        stream,
        _permit,
        control: _,
    } = stream;
    let prefixed = PrefixedIo::new(read_buf.freeze(), stream);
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
        .serve_connection(TokioIo::new(prefixed), service)
        .await;
}

#[allow(clippy::too_many_arguments)]
async fn handle_fast_object_read(
    stream: FastConnection,
    head: &soko_s3_core::types::HttpRequestHead,
    bucket: &str,
    key: &str,
    op: S3Op,
    keep_alive: bool,
    request_id: &str,
    config: &Arc<ServerConfig>,
    engine: &Arc<StorageEngine>,
    clock: &Clock,
) -> Option<FastConnection> {
    let engine_pin = Arc::clone(engine);
    let b = bucket.to_owned();
    let k = key.to_owned();
    let snapshot = match tokio::task::spawn_blocking(move || {
        engine_pin.get_pinned_with_bucket(&b, &k)
    })
    .await
    {
        Ok(Ok(snapshot)) => snapshot,
        Ok(Err(error)) => {
            return send_raw_error(
                stream,
                &head.method,
                &storage_error(error),
                &[],
                request_id,
                keep_alive,
            )
            .await;
        }
        Err(_) => {
            return send_raw_error(
                stream,
                &head.method,
                &s3_error(500, "InternalError"),
                &[],
                request_id,
                keep_alive,
            )
            .await;
        }
    };
    let public =
        matches!(&snapshot, BucketReadSnapshot::Present { bucket, .. } if bucket.public_read);
    let provenance = match authorize_read_request(head, bucket, op, config, public, clock, false)
        .await
    {
        Ok(provenance) => provenance,
        Err(err) => {
            return send_raw_error(stream, &head.method, &err, &[], request_id, keep_alive).await;
        }
    };

    let header_map = match build_header_map(&head.headers) {
        Ok(map) => map,
        Err(err) => {
            return send_raw_error(stream, &head.method, &err, &[], request_id, keep_alive).await;
        }
    };

    let (if_match, if_none_match) = match ops_object::parse_read_conditions(&header_map) {
        Ok(conds) => conds,
        Err(err) => {
            return send_raw_error(stream, &head.method, &err, &[], request_id, keep_alive).await;
        }
    };

    let pinned = match snapshot {
        BucketReadSnapshot::MissingBucket => {
            return send_raw_error(
                stream,
                &head.method,
                &s3_error(404, "NoSuchBucket"),
                &[],
                request_id,
                keep_alive,
            )
            .await;
        }
        BucketReadSnapshot::Present { object: None, .. } => {
            return send_raw_error(
                stream,
                &head.method,
                &s3_error(404, "NoSuchKey"),
                &[],
                request_id,
                keep_alive,
            )
            .await;
        }
        BucketReadSnapshot::Present {
            object: Some(object),
            ..
        } => object,
    };
    if let Err(err) = ops_object::check_provenance(engine, bucket, &pinned.meta, &provenance) {
        return send_raw_error(stream, &head.method, &err, &[], request_id, keep_alive).await;
    }

    let mut plan = match ops_object::evaluate_get_head(
        &head.method,
        &header_map,
        &pinned.meta,
        if_match.as_ref(),
        if_none_match.as_ref(),
    ) {
        Ok(plan) => plan,
        Err(err) => {
            return send_raw_error(stream, &head.method, &err, &[], request_id, keep_alive).await;
        }
    };

    if plan.status == StatusCode::PRECONDITION_FAILED {
        let err = s3_error(412, "PreconditionFailed");
        return send_raw_error(
            stream,
            &head.method,
            &err,
            &plan.headers,
            request_id,
            keep_alive,
        )
        .await;
    }
    if plan.status == StatusCode::RANGE_NOT_SATISFIABLE {
        let err = s3_error(416, "InvalidRange");
        return send_raw_error(
            stream,
            &head.method,
            &err,
            &plan.headers,
            request_id,
            keep_alive,
        )
        .await;
    }

    plan.headers
        .push(("x-amz-request-id".into(), request_id.to_owned()));
    let header_bytes = format_http1_headers(plan.status, &plan.headers, keep_alive);

    // HEAD, 304 Not Modified, and 0-byte GET bypass sendfile and write headers only.
    if head.method == Method::HEAD || plan.status == StatusCode::NOT_MODIFIED || plan.length == 0 {
        return write_raw_blocking(stream, header_bytes, Vec::new()).await;
    }

    let pinned = Arc::new(pinned);
    let is_partial_range = plan.status == StatusCode::PARTIAL_CONTENT;
    let is_packed = matches!(
        pinned.meta.location,
        soko_storage::ObjectLocation::Packed { .. }
    );

    if let Some(cached) = engine.try_get_tail_cached(&pinned, plan.offset, plan.length) {
        return write_raw_blocking_bytes(stream, header_bytes, cached).await;
    }

    if engine.is_tail_cache_eligible(&pinned, plan.offset, plan.length) {
        match engine
            .try_read_and_cache_tail_async(&pinned, plan.offset, plan.length, is_partial_range)
            .await
        {
            Ok(Some(bytes)) => {
                return write_raw_blocking_bytes(stream, header_bytes, bytes).await;
            }
            Ok(None) => {}
            Err(err) => {
                let err = storage_error(err);
                return send_raw_error(stream, &head.method, &err, &[], request_id, keep_alive)
                    .await;
            }
        }
    }

    let reader = match engine.open_reader_async(&pinned).await {
        Ok(reader) => reader,
        Err(err) => {
            let err = storage_error(err);
            return send_raw_error(stream, &head.method, &err, &[], request_id, keep_alive).await;
        }
    };

    let Some(physical_offset) = reader.base_offset.checked_add(plan.offset) else {
        let err = s3_error(500, "InternalError");
        return send_raw_error(stream, &head.method, &err, &[], request_id, keep_alive).await;
    };

    let length = plan.length;
    let engine_advise = Arc::clone(engine);
    let outcome = tokio::task::spawn_blocking(move || {
        let _pinned = pinned;
        engine_advise.advise_read(
            &reader,
            is_packed,
            is_partial_range,
            physical_offset,
            length,
        );
        let result = sendfile_response_with_control(
            stream.as_fd(),
            &header_bytes,
            reader.cached_fd.fd.as_fd(),
            physical_offset,
            length,
            &stream.control,
        );
        (stream, result)
    })
    .await;

    match outcome {
        Ok((stream, SendOutcome::Complete)) => Some(stream),
        Ok((_, SendOutcome::FatalClose(_))) | Err(_) => None,
    }
}

fn build_header_map(headers: &[(String, String)]) -> Result<HeaderMap, S3Error> {
    let mut map = HeaderMap::with_capacity(headers.len());
    for (name, value) in headers {
        let name =
            HeaderName::from_bytes(name.as_bytes()).map_err(|_| s3_error(400, "InvalidRequest"))?;
        let value = HeaderValue::from_str(value).map_err(|_| s3_error(400, "InvalidRequest"))?;
        map.append(name, value);
    }
    Ok(map)
}

async fn send_raw_error(
    stream: FastConnection,
    method: &Method,
    err: &S3Error,
    extra_headers: &[(String, String)],
    request_id: &str,
    keep_alive: bool,
) -> Option<FastConnection> {
    let status = StatusCode::from_u16(err.status).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
    let mut error = err.clone();
    error.request_id = Some(request_id.to_owned());
    let body = if *method == Method::HEAD {
        Vec::new()
    } else {
        encode_error_xml(&error).into_bytes()
    };
    let mut headers = Vec::with_capacity(extra_headers.len() + 3);
    for (name, value) in extra_headers {
        if *method != Method::HEAD
            && (name.eq_ignore_ascii_case("content-type")
                || name.eq_ignore_ascii_case("content-length"))
        {
            continue;
        }
        headers.push((name.clone(), value.clone()));
    }
    headers.push(("x-amz-request-id".into(), request_id.to_owned()));
    if *method != Method::HEAD {
        headers.push(("content-type".into(), "application/xml".into()));
        headers.push(("content-length".into(), body.len().to_string()));
    }
    let header_bytes = format_http1_headers(status, &headers, keep_alive);
    write_raw_blocking(stream, header_bytes, body).await
}

async fn write_raw_blocking(
    stream: FastConnection,
    header_bytes: Vec<u8>,
    body_bytes: Vec<u8>,
) -> Option<FastConnection> {
    let outcome = tokio::task::spawn_blocking(move || {
        let result = write_all_raw_response_with_control(
            stream.as_fd(),
            &header_bytes,
            &body_bytes,
            &stream.control,
        );
        (stream, result)
    })
    .await;
    match outcome {
        Ok((stream, SendOutcome::Complete)) => Some(stream),
        Ok((_, SendOutcome::FatalClose(_))) | Err(_) => None,
    }
}

async fn write_raw_blocking_bytes(
    stream: FastConnection,
    header_bytes: Vec<u8>,
    body_bytes: Bytes,
) -> Option<FastConnection> {
    let outcome = tokio::task::spawn_blocking(move || {
        let result = write_all_raw_response_with_control(
            stream.as_fd(),
            &header_bytes,
            &body_bytes,
            &stream.control,
        );
        (stream, result)
    })
    .await;
    match outcome {
        Ok((stream, SendOutcome::Complete)) => Some(stream),
        Ok((_, SendOutcome::FatalClose(_))) | Err(_) => None,
    }
}
