//! Object reads and streaming response bodies.
use crate::{
    ops_object::{ProvenanceAuth, check_provenance, conditions, evaluate_get_head, set},
    response::ResponseBody,
    server::{s3_error, storage_error},
};
use bytes::Bytes;
use http::{HeaderMap, Method, Response, StatusCode, header};
use http_body_util::{BodyExt, Empty, Full};
use hyper::body::{Body, Frame, SizeHint};
use soko_s3_core::types::S3Error;
use soko_storage::StorageEngine;
use std::{
    convert::Infallible,
    io,
    pin::Pin,
    sync::Arc,
    task::{Context, Poll},
};
use tokio::sync::mpsc;

struct StreamBody {
    receiver: mpsc::Receiver<Result<Bytes, io::Error>>,
}
impl Body for StreamBody {
    type Data = Bytes;
    type Error = io::Error;
    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, io::Error>>> {
        self.receiver
            .poll_recv(cx)
            .map(|item| item.map(|result| result.map(Frame::data)))
    }
    fn size_hint(&self) -> SizeHint {
        SizeHint::default()
    }
}

/// Reads a single pinned object using conditional and range request semantics.
#[allow(clippy::too_many_arguments)]
pub async fn get(
    engine: Arc<StorageEngine>,
    pinned: soko_storage::PinnedObject,
    bucket: String,
    _key: String,
    method: Method,
    headers: HeaderMap,
    inline_threshold: u64,
    provenance: ProvenanceAuth,
    request_id: &str,
) -> Result<Response<ResponseBody>, S3Error> {
    let (if_match, if_none_match) = conditions(&headers, "if-match", "if-none-match")?;
    let cloned = engine.clone();
    let pinned = tokio::task::spawn_blocking(move || {
        check_provenance(&cloned, &bucket, &pinned.meta, &provenance)?;
        Ok::<_, S3Error>(pinned)
    })
    .await
    .map_err(|_| s3_error(500, "InternalError"))??;
    let plan = evaluate_get_head(
        &method,
        &headers,
        &pinned.meta,
        if_match.as_ref(),
        if_none_match.as_ref(),
    )?;
    let status = plan.status;
    let offset = plan.offset;
    let length = plan.length;
    let mut response = match status {
        StatusCode::PRECONDITION_FAILED => crate::response::error_response(
            &method,
            &s3_error(412, "PreconditionFailed"),
            request_id,
        ),
        StatusCode::RANGE_NOT_SATISFIABLE => {
            crate::response::error_response(&method, &s3_error(416, "InvalidRange"), request_id)
        }
        _ => {
            let mut response = Response::new(
                Empty::<Bytes>::new()
                    .map_err(|never: Infallible| match never {})
                    .boxed(),
            );
            *response.status_mut() = status;
            response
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
    let pinned = Arc::new(pinned);
    let is_partial_range = status == StatusCode::PARTIAL_CONTENT;
    let is_packed = matches!(
        pinned.meta.location,
        soko_storage::ObjectLocation::Packed { .. }
    );
    if (status == StatusCode::OK || status == StatusCode::PARTIAL_CONTENT)
        && method != Method::HEAD
        && length > 0
    {
        if let Some(data) = engine.try_get_tail_cached(&pinned, offset, length) {
            *response.body_mut() = Full::new(data)
                .map_err(|never: Infallible| match never {})
                .boxed();
            return Ok(response);
        }
        if engine.is_tail_cache_eligible(&pinned, offset, length)
            && let Some(data) = engine
                .try_read_and_cache_tail_async(&pinned, offset, length, is_partial_range)
                .await
                .map_err(storage_error)?
        {
            *response.body_mut() = Full::new(data)
                .map_err(|never: Infallible| match never {})
                .boxed();
            return Ok(response);
        }
        let reader = engine
            .open_reader_async(&pinned)
            .await
            .map_err(storage_error)?;
        if length <= inline_threshold {
            let cloned = engine.clone();
            let data = tokio::task::spawn_blocking(move || {
                cloned.read_slice_owned_with_reader(
                    &pinned,
                    &reader,
                    offset,
                    length,
                    is_partial_range,
                )
            })
            .await
            .map_err(|_| s3_error(500, "InternalError"))?
            .map_err(storage_error)?;
            *response.body_mut() = Full::new(data)
                .map_err(|never: Infallible| match never {})
                .boxed();
        } else {
            let end = offset
                .checked_add(length)
                .ok_or_else(|| s3_error(500, "InternalError"))?;
            let physical_end = reader
                .base_offset
                .checked_add(end)
                .ok_or_else(|| s3_error(500, "InternalError"))?;
            let physical_start = reader
                .base_offset
                .checked_add(offset)
                .ok_or_else(|| s3_error(500, "InternalError"))?;
            let (sender, receiver) = mpsc::channel(4);
            tokio::task::spawn_blocking(move || {
                engine.advise_read(&reader, is_packed, is_partial_range, physical_start, length);
                let mut position = physical_start;
                while position < physical_end {
                    match engine.read_streaming_batch(&pinned, &reader, position, physical_end) {
                        Ok(chunks) => {
                            if chunks.is_empty() {
                                let _ = sender.blocking_send(Err(io::Error::new(
                                    io::ErrorKind::UnexpectedEof,
                                    "empty streaming batch before physical_end",
                                )));
                                break;
                            }
                            for chunk in chunks {
                                position += chunk.len() as u64;
                                if sender.blocking_send(Ok(chunk)).is_err() {
                                    return;
                                }
                            }
                        }
                        Err(error) => {
                            let _ = sender.blocking_send(Err(io::Error::other(error)));
                            break;
                        }
                    }
                }
            });
            *response.body_mut() = StreamBody { receiver }.boxed();
        }
    }
    Ok(response)
}
