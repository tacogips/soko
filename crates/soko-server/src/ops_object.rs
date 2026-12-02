//! Read-only object operations.

use std::{
    convert::Infallible,
    io,
    os::fd::AsFd,
    pin::Pin,
    sync::Arc,
    task::{Context, Poll},
};

use bytes::Bytes;
use http::{HeaderMap, HeaderValue, Method, Response, StatusCode, header};
use http_body_util::{BodyExt, Empty, Full};
use hyper::body::{Body, Frame, SizeHint};
use soko_s3_core::{
    conditional::{
        ConditionalMethod, ConditionalOutcome, ETagListCondition, IfRangeHeader, IfRangeOutcome,
        eval_conditional, eval_if_range,
    },
    range::{
        RangeHeaderParse, format_content_range, format_unsatisfiable_range, parse_range_header,
        resolve_range,
    },
    types::{ETag, S3Error, Timestamp},
};
use soko_storage::{ObjectMeta, StorageEngine};
use tokio::sync::mpsc;

use crate::{
    response::ResponseBody,
    server::{s3_error, storage_error},
};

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

fn list(headers: &HeaderMap, name: &str) -> Result<Option<ETagListCondition>, S3Error> {
    let mut tags = Vec::new();
    let mut wildcard = false;
    let mut present = false;
    for header in headers.get_all(name) {
        present = true;
        let value = header
            .to_str()
            .map_err(|_| s3_error(400, "InvalidRequest"))?;
        let mut quoted = false;
        let mut start = 0;
        for (index, character) in value.char_indices() {
            match character {
                '"' => quoted = !quoted,
                ',' if !quoted => {
                    let token = value[start..index].trim();
                    if token == "*" {
                        wildcard = true;
                    } else {
                        tags.push(ETag::parse(token).map_err(|_| s3_error(400, "InvalidRequest"))?);
                    }
                    start = index + 1;
                }
                _ => {}
            }
        }
        if quoted {
            return Err(s3_error(400, "InvalidRequest"));
        }
        let token = value[start..].trim();
        if token == "*" {
            if wildcard {
                return Err(s3_error(400, "InvalidRequest"));
            }
            wildcard = true;
        } else {
            tags.push(ETag::parse(token).map_err(|_| s3_error(400, "InvalidRequest"))?);
        }
    }
    if !present {
        Ok(None)
    } else if wildcard && tags.is_empty() {
        Ok(Some(ETagListCondition::Wildcard))
    } else if !wildcard && !tags.is_empty() {
        Ok(Some(ETagListCondition::Tags(tags)))
    } else {
        Err(s3_error(400, "InvalidRequest"))
    }
}

type Conditions = (Option<ETagListCondition>, Option<ETagListCondition>);
fn conditions(
    headers: &HeaderMap,
    if_match: &str,
    if_none_match: &str,
) -> Result<Conditions, S3Error> {
    Ok((list(headers, if_match)?, list(headers, if_none_match)?))
}

pub(crate) fn validate_copy_conditions(headers: &HeaderMap) -> Result<(), S3Error> {
    conditions(headers, "if-match", "if-none-match")?;
    conditions(
        headers,
        "x-amz-copy-source-if-match",
        "x-amz-copy-source-if-none-match",
    )?;
    Ok(())
}

fn date(value: Option<&HeaderValue>) -> Option<Timestamp> {
    Timestamp::parse_http_date(value?.to_str().ok()?).ok()
}

fn set(
    headers: &mut HeaderMap,
    name: http::header::HeaderName,
    value: &str,
) -> Result<(), S3Error> {
    headers.insert(
        name,
        HeaderValue::from_str(value).map_err(|_| s3_error(500, "InternalError"))?,
    );
    Ok(())
}

fn metadata_headers(headers: &mut HeaderMap, meta: &ObjectMeta) -> Result<(), S3Error> {
    set(headers, header::ETAG, &meta.etag)?;
    set(
        headers,
        header::LAST_MODIFIED,
        &Timestamp(meta.last_modified)
            .format_http_date()
            .map_err(|_| s3_error(500, "InternalError"))?,
    )?;
    set(headers, header::ACCEPT_RANGES, "bytes")?;
    set(headers, header::CONTENT_TYPE, &meta.content_type)?;
    for (name, value) in &meta.user_meta {
        let name = http::header::HeaderName::from_bytes(format!("x-amz-meta-{name}").as_bytes())
            .map_err(|_| s3_error(500, "InternalError"))?;
        set(headers, name, value)?;
    }
    Ok(())
}

/// Reads a single pinned object using conditional and range request semantics.
pub async fn get(
    engine: Arc<StorageEngine>,
    bucket: String,
    key: String,
    method: Method,
    headers: HeaderMap,
    inline_threshold: u64,
) -> Result<Response<ResponseBody>, S3Error> {
    let (if_match, if_none_match) = conditions(&headers, "if-match", "if-none-match")?;
    let cloned = engine.clone();
    let pinned = tokio::task::spawn_blocking(move || cloned.get_pinned(&bucket, &key))
        .await
        .map_err(|_| s3_error(500, "InternalError"))?
        .map_err(storage_error)?
        .ok_or_else(|| s3_error(404, "NoSuchKey"))?;
    let meta = &pinned.meta;
    let tag = ETag::parse(&meta.etag).map_err(|_| s3_error(500, "InternalError"))?;
    let condition = eval_conditional(
        if method == Method::HEAD {
            ConditionalMethod::Head
        } else {
            ConditionalMethod::Get
        },
        Some(&tag),
        Some(Timestamp(meta.last_modified)),
        if_match.as_ref(),
        date(headers.get(header::IF_UNMODIFIED_SINCE)),
        if_none_match.as_ref(),
        date(headers.get(header::IF_MODIFIED_SINCE)),
    );
    let mut status = match condition {
        ConditionalOutcome::Proceed => StatusCode::OK,
        ConditionalOutcome::NotModified304 => StatusCode::NOT_MODIFIED,
        ConditionalOutcome::PreconditionFailed412 => StatusCode::PRECONDITION_FAILED,
    };
    let mut offset = 0;
    let mut length = meta.size;
    let mut content_range = None;
    if status == StatusCode::OK && method != Method::HEAD {
        let range_allowed = headers.get(header::IF_RANGE).is_none_or(|value| {
            let Ok(value) = value.to_str() else {
                return false;
            };
            let parsed = ETag::parse(value)
                .map(IfRangeHeader::ETag)
                .or_else(|_| Timestamp::parse_http_date(value).map(IfRangeHeader::HttpDate));
            parsed.is_ok_and(|value| {
                eval_if_range(&value, &tag, Timestamp(meta.last_modified), false)
                    == IfRangeOutcome::ApplyRange
            })
        });
        if range_allowed
            && let Some(value) = headers
                .get(header::RANGE)
                .and_then(|value| value.to_str().ok())
        {
            match parse_range_header(value) {
                RangeHeaderParse::Valid(spec) => {
                    if let Some(range) = resolve_range(spec, meta.size) {
                        length = range
                            .length()
                            .ok_or_else(|| s3_error(500, "InternalError"))?;
                        offset = range.first;
                        content_range = Some(format_content_range(range, meta.size));
                        status = StatusCode::PARTIAL_CONTENT;
                    } else {
                        status = StatusCode::RANGE_NOT_SATISFIABLE;
                    }
                }
                RangeHeaderParse::UnsatisfiableSyntax => status = StatusCode::RANGE_NOT_SATISFIABLE,
                RangeHeaderParse::IgnoreMalformedOrUnit | RangeHeaderParse::IgnoreMultiRange => {}
            }
        }
    }
    if status == StatusCode::RANGE_NOT_SATISFIABLE {
        content_range = Some(format_unsatisfiable_range(meta.size));
    }
    let mut response = match status {
        StatusCode::PRECONDITION_FAILED => {
            crate::response::error_response(&method, &s3_error(412, "PreconditionFailed"), "")
        }
        StatusCode::RANGE_NOT_SATISFIABLE => {
            crate::response::error_response(&method, &s3_error(416, "InvalidRange"), "")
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
    metadata_headers(response.headers_mut(), meta)?;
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
    if let Some(value) = content_range {
        set(response.headers_mut(), header::CONTENT_RANGE, &value)?;
    }
    if status == StatusCode::OK || status == StatusCode::PARTIAL_CONTENT {
        set(
            response.headers_mut(),
            header::CONTENT_LENGTH,
            &length.to_string(),
        )?;
        if method != Method::HEAD && length > 0 {
            if length <= inline_threshold {
                let cloned = engine.clone();
                let data = tokio::task::spawn_blocking(move || {
                    cloned.read_slice_single_block(&pinned, offset, length)
                })
                .await
                .map_err(|_| s3_error(500, "InternalError"))?
                .map_err(storage_error)?;
                *response.body_mut() = Full::new(data)
                    .map_err(|never: Infallible| match never {})
                    .boxed();
            } else {
                let cloned = engine.clone();
                let pinned = tokio::task::spawn_blocking(move || {
                    cloned.open_blob_reader(&pinned).map(|fd| (pinned, fd))
                })
                .await
                .map_err(|_| s3_error(500, "InternalError"))?
                .map_err(storage_error)?;
                let end = offset
                    .checked_add(length)
                    .ok_or_else(|| s3_error(500, "InternalError"))?;
                let (sender, receiver) = mpsc::channel(2);
                tokio::task::spawn_blocking(move || {
                    let (_pinned, fd) = pinned;
                    let mut position = offset;
                    while position < end {
                        let count = (end - position).min(65_536);
                        match engine.read_slice_chunk(fd.fd.as_fd(), position, count as usize) {
                            Ok(bytes) => {
                                if sender.blocking_send(Ok(bytes)).is_err() {
                                    break;
                                }
                            }
                            Err(error) => {
                                let _ = sender.blocking_send(Err(io::Error::other(error)));
                                break;
                            }
                        }
                        position += count;
                    }
                });
                *response.body_mut() = StreamBody { receiver }.boxed();
            }
        }
    }
    Ok(response)
}

fn write_precondition(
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
pub async fn put(
    engine: Arc<StorageEngine>,
    bucket: String,
    key: String,
    request: http::Request<hyper::body::Incoming>,
    auth: soko_s3_core::sigv4::VerifiedAuth,
    secret: String,
    allow_unsigned: bool,
) -> Result<Response<ResponseBody>, S3Error> {
    use std::io::Write;
    let headers = request.headers().clone();
    let conditions = conditions(&headers, "if-match", "if-none-match")?;
    let md5 = headers
        .get("content-md5")
        .map(|v| v.to_str().map_err(|_| s3_error(400, "InvalidDigest")))
        .transpose()?;
    let mut verifier = crate::payload::PayloadVerifier::new(&auth, &secret, md5, allow_unsigned)?;
    let size = headers
        .get(header::CONTENT_LENGTH)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.parse::<u64>().ok());
    let cloned = engine.clone();
    let mut writer = tokio::task::spawn_blocking(move || cloned.begin_blob_write(size))
        .await
        .map_err(|_| s3_error(500, "InternalError"))?
        .map_err(storage_error)?;
    let mut body = request.into_body();
    while let Some(frame) = body.frame().await {
        let frame = frame.map_err(|_| s3_error(400, "IncompleteBody"))?;
        if let Ok(bytes) = frame.into_data() {
            let decoded = verifier.feed(&bytes)?;
            writer = tokio::task::spawn_blocking(move || {
                writer.write_all(&decoded)?;
                Ok::<_, io::Error>(writer)
            })
            .await
            .map_err(|_| s3_error(500, "InternalError"))?
            .map_err(|_| s3_error(500, "InternalError"))?;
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
    let meta = tokio::task::spawn_blocking(move || {
        let staged = writer.finish()?;
        engine.publish_blob(&bucket, &key, staged, content_type, user_meta, |current| {
            write_precondition(current, &headers, ConditionalMethod::Put, &conditions)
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
pub async fn copy(
    engine: Arc<StorageEngine>,
    src_bucket: String,
    src_key: String,
    dst_bucket: String,
    dst_key: String,
    directive: soko_s3_core::auth::MetadataDirective,
    headers: HeaderMap,
) -> Result<Response<ResponseBody>, S3Error> {
    let source_tag_conditions = conditions(
        &headers,
        "x-amz-copy-source-if-match",
        "x-amz-copy-source-if-none-match",
    )?;
    let conditions = conditions(&headers, "if-match", "if-none-match")?;
    let result = tokio::task::spawn_blocking(move || {
        let source = engine
            .get_pinned(&src_bucket, &src_key)
            .map_err(storage_error)?
            .ok_or_else(|| s3_error(404, "NoSuchKey"))?;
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
            .copy_object(
                &source,
                &dst_bucket,
                &dst_key,
                content_type,
                metadata,
                |current| {
                    write_precondition(current, &headers, ConditionalMethod::Put, &conditions)
                },
            )
            .map_err(storage_error)
    })
    .await
    .map_err(|_| s3_error(500, "InternalError"))??;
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn etag_condition_parser_rejects_invalid_and_preserves_quoted_commas() {
        let mut headers = HeaderMap::new();
        for value in ["", "bad", "\"unclosed", "\"one\",", "*,\"other\""] {
            headers.insert(
                header::IF_MATCH,
                HeaderValue::from_str(value).expect("header"),
            );
            assert_eq!(
                list(&headers, "if-match").expect_err("invalid").code,
                "InvalidRequest"
            );
        }
        headers.insert(
            header::IF_MATCH,
            HeaderValue::from_bytes(&[0xff]).expect("header"),
        );
        assert_eq!(
            list(&headers, "if-match").expect_err("non-UTF8").code,
            "InvalidRequest"
        );
        headers.insert(
            header::IF_MATCH,
            HeaderValue::from_static("\"one,two\", W/\"three\""),
        );
        let Some(ETagListCondition::Tags(tags)) = list(&headers, "if-match").expect("tags") else {
            panic!("expected tags");
        };
        assert_eq!(tags.len(), 2);
        assert_eq!(tags[0].opaque_tag, "one,two");
        assert!(tags[1].weak);
        headers.insert(header::IF_MATCH, HeaderValue::from_static("*"));
        assert_eq!(
            list(&headers, "if-match").expect("wildcard"),
            Some(ETagListCondition::Wildcard)
        );
    }
}
