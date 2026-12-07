//! Read-only object operations.

use http::{HeaderMap, HeaderValue, Method, StatusCode, header};
use soko_s3_core::{
    conditional::{
        ConditionalMethod, ConditionalOutcome, ETagListCondition, IfRangeOutcome, eval_conditional,
        eval_if_range, parse_etag_list, parse_if_range,
    },
    range::{
        RangeHeaderParse, format_content_range, format_unsatisfiable_range, parse_range_header,
        resolve_range,
    },
    types::{ETag, KeyEntry, S3Error, Timestamp},
};
use soko_storage::{ObjectMeta, StorageEngine};

use crate::{
    derivatives::DerivativeHandle,
    server::{s3_error, storage_error},
};

pub use crate::ops_object_read::get;
pub use crate::ops_object_write::{copy, delete, put};

pub struct ProvenanceAuth {
    pub public_read: bool,
    pub sig_valid: bool,
    pub key: Option<KeyEntry>,
}

pub struct CopyRequestContext {
    pub headers: HeaderMap,
    pub provenance: ProvenanceAuth,
    pub derivatives: Option<DerivativeHandle>,
}

pub(crate) fn check_provenance(
    engine: &StorageEngine,
    bucket: &str,
    meta: &ObjectMeta,
    auth: &ProvenanceAuth,
) -> Result<(), S3Error> {
    let source = meta.derived_source.as_ref();
    let source_meta = match source.filter(|source| source.src_bucket != bucket) {
        Some(source) => match engine.head_bucket(&source.src_bucket) {
            Ok(meta) => Some(meta),
            Err(soko_storage::StorageError::NoSuchBucket) => None,
            Err(error) => return Err(storage_error(error)),
        },
        None => None,
    };
    if crate::derivatives_codec::authorize_cross_bucket_provenance(
        bucket,
        source,
        source_meta.as_ref(),
        auth.public_read,
        auth.sig_valid,
        auth.key.as_ref(),
    ) {
        Ok(())
    } else {
        Err(s3_error(403, "AccessDenied"))
    }
}

fn list(headers: &HeaderMap, name: &str) -> Result<Option<ETagListCondition>, S3Error> {
    let values = headers
        .get_all(name)
        .iter()
        .map(|value| value.to_str().map_err(|_| s3_error(400, "InvalidRequest")))
        .collect::<Result<Vec<_>, _>>()?;
    if values.is_empty() {
        Ok(None)
    } else {
        parse_etag_list(&values.join(","))
            .map(Some)
            .map_err(|_| s3_error(400, "InvalidRequest"))
    }
}

pub(crate) type Conditions = (Option<ETagListCondition>, Option<ETagListCondition>);
pub(crate) fn conditions(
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

pub(crate) fn date(value: Option<&HeaderValue>) -> Option<Timestamp> {
    Timestamp::parse_http_date(value?.to_str().ok()?).ok()
}

pub(crate) fn set(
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

pub(crate) struct ReadPlan {
    pub status: StatusCode,
    pub offset: u64,
    pub length: u64,
    pub headers: Vec<(String, String)>,
}

pub(crate) fn evaluate_get_head(
    method: &Method,
    headers: &HeaderMap,
    meta: &ObjectMeta,
    if_match: Option<&ETagListCondition>,
    if_none_match: Option<&ETagListCondition>,
) -> Result<ReadPlan, S3Error> {
    evaluate_read_plan(
        method,
        headers,
        meta.size,
        &meta.etag,
        meta.last_modified,
        &meta.content_type,
        &meta.user_meta,
        if_match,
        if_none_match,
    )
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn evaluate_read_plan(
    method: &Method,
    headers: &HeaderMap,
    size: u64,
    etag: &str,
    last_modified: i64,
    content_type: &str,
    user_meta: &std::collections::BTreeMap<String, String>,
    if_match: Option<&ETagListCondition>,
    if_none_match: Option<&ETagListCondition>,
) -> Result<ReadPlan, S3Error> {
    let tag = ETag::parse(etag).map_err(|_| s3_error(500, "InternalError"))?;
    let condition = eval_conditional(
        if *method == Method::HEAD {
            ConditionalMethod::Head
        } else {
            ConditionalMethod::Get
        },
        Some(&tag),
        Some(Timestamp(last_modified)),
        if_match,
        date(headers.get(header::IF_UNMODIFIED_SINCE)),
        if_none_match,
        date(headers.get(header::IF_MODIFIED_SINCE)),
    );
    let mut status = match condition {
        ConditionalOutcome::Proceed => StatusCode::OK,
        ConditionalOutcome::NotModified304 => StatusCode::NOT_MODIFIED,
        ConditionalOutcome::PreconditionFailed412 => StatusCode::PRECONDITION_FAILED,
    };
    let mut offset = 0;
    let mut length = size;
    let mut content_range = None;
    if status == StatusCode::OK && *method != Method::HEAD {
        let range_allowed = headers.get(header::IF_RANGE).is_none_or(|value| {
            let Ok(value) = value.to_str() else {
                return false;
            };
            let parsed = parse_if_range(value);
            parsed.is_ok_and(|value| {
                eval_if_range(&value, &tag, Timestamp(last_modified), false)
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
                    if let Some(range) = resolve_range(spec, size) {
                        length = range
                            .length()
                            .ok_or_else(|| s3_error(500, "InternalError"))?;
                        offset = range.first;
                        content_range = Some(format_content_range(range, size));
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
        content_range = Some(format_unsatisfiable_range(size));
    }
    let last_modified = Timestamp(last_modified)
        .format_http_date()
        .map_err(|_| s3_error(500, "InternalError"))?;
    let mut out_headers = Vec::with_capacity(6 + user_meta.len());
    out_headers.push(("etag".into(), etag.to_owned()));
    out_headers.push(("last-modified".into(), last_modified));
    out_headers.push(("accept-ranges".into(), "bytes".into()));
    out_headers.push(("content-type".into(), content_type.to_owned()));
    for (name, value) in user_meta {
        out_headers.push((format!("x-amz-meta-{name}"), value.clone()));
    }
    if let Some(value) = content_range {
        out_headers.push(("content-range".into(), value));
    }
    if status == StatusCode::OK || status == StatusCode::PARTIAL_CONTENT {
        out_headers.push(("content-length".into(), length.to_string()));
    }
    Ok(ReadPlan {
        status,
        offset,
        length,
        headers: out_headers,
    })
}

pub(crate) fn parse_read_conditions(headers: &HeaderMap) -> Result<Conditions, S3Error> {
    conditions(headers, "if-match", "if-none-match")
}

#[cfg(test)]
mod tests {
    use super::*;
    use bytes::Bytes;
    use http_body_util::BodyExt;
    use std::sync::Arc;

    fn anonymous() -> ProvenanceAuth {
        ProvenanceAuth {
            public_read: false,
            sig_valid: false,
            key: None,
        }
    }

    #[tokio::test]
    async fn packed_reads_and_derivative_provenance() {
        let dir = tempfile::tempdir().unwrap();
        let engine = Arc::new(
            StorageEngine::open(soko_storage::StorageConfig::new(dir.path().into())).unwrap(),
        );
        engine.create_bucket("source", false).unwrap();
        engine.create_bucket("dest", false).unwrap();
        let source_id = engine.head_bucket("source").unwrap().bucket_id;
        engine
            .put_packed(
                "dest",
                "ordinary",
                b"hello",
                "text/plain".into(),
                Default::default(),
                None,
                |_| Ok(()),
            )
            .unwrap();
        let meta = engine
            .put_packed(
                "dest",
                "derived",
                b"secret",
                "text/plain".into(),
                Default::default(),
                Some(soko_storage::DerivedSource {
                    src_bucket: "source".into(),
                    src_bucket_id: source_id,
                    src_key: "source-key".into(),
                    src_generation: 1,
                }),
                |_| Ok(()),
            )
            .unwrap();
        for threshold in [0, 100] {
            let response = get(
                engine.clone(),
                engine.get_pinned("dest", "ordinary").unwrap().unwrap(),
                "dest".into(),
                "ordinary".into(),
                Method::GET,
                HeaderMap::new(),
                threshold,
                anonymous(),
                "test-request",
            )
            .await
            .unwrap();
            assert_eq!(
                response.into_body().collect().await.unwrap().to_bytes(),
                Bytes::from_static(b"hello")
            );
        }
        let mut headers = HeaderMap::new();
        headers.insert(
            header::IF_NONE_MATCH,
            HeaderValue::from_str(&meta.etag).unwrap(),
        );
        for method in [Method::GET, Method::HEAD] {
            let error = get(
                engine.clone(),
                engine.get_pinned("dest", "derived").unwrap().unwrap(),
                "dest".into(),
                "derived".into(),
                method,
                headers.clone(),
                100,
                anonymous(),
                "test-request",
            )
            .await
            .err()
            .unwrap();
            assert_eq!(error.code, "AccessDenied");
        }
        let error = copy(
            engine.clone(),
            engine.get_pinned("dest", "derived").unwrap().unwrap(),
            "dest".into(),
            "derived".into(),
            "dest".into(),
            "copy".into(),
            soko_s3_core::auth::MetadataDirective::Copy,
            CopyRequestContext {
                headers: HeaderMap::new(),
                provenance: anonymous(),
                derivatives: None,
            },
        )
        .await
        .err()
        .unwrap();
        assert_eq!(error.code, "AccessDenied");
        engine.delete_bucket("source").unwrap();
        engine.create_bucket("source", true).unwrap();
        let error = get(
            engine.clone(),
            engine.get_pinned("dest", "derived").unwrap().unwrap(),
            "dest".into(),
            "derived".into(),
            Method::HEAD,
            HeaderMap::new(),
            100,
            anonymous(),
            "test-request",
        )
        .await
        .err()
        .unwrap();
        assert_eq!(error.code, "AccessDenied");
    }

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
