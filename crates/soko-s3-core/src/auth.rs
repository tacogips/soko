//! Coarse capability authorization.
use crate::types::{BucketScope, Capabilities, KeyEntry, S3Op};
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AuthDecision {
    Allow,
    Deny403,
}
#[must_use]
pub fn check_client_guardrail(caps: Capabilities, op: S3Op) -> bool {
    match op {
        S3Op::GetObject | S3Op::HeadObject | S3Op::HeadBucket => caps.can_read,
        S3Op::PutObject | S3Op::CopyObject | S3Op::MultipartUpload => caps.can_write,
        S3Op::DeleteObject => caps.can_delete,
        S3Op::ListObjects | S3Op::ListBuckets => caps.can_list,
        S3Op::CreateBucket | S3Op::DeleteBucket => caps.can_admin,
    }
}
#[must_use]
pub fn authorize_server(
    public_read: bool,
    sig_valid: bool,
    key: Option<&KeyEntry>,
    bucket: &str,
    op: S3Op,
) -> AuthDecision {
    let public_op = matches!(op, S3Op::GetObject | S3Op::HeadObject | S3Op::HeadBucket);
    let allow = (public_read && public_op)
        || (sig_valid
            && key.is_some_and(|key| {
                (op == S3Op::ListBuckets
                    || match &key.scope {
                        BucketScope::All => true,
                        BucketScope::AllowList(buckets) => {
                            buckets.iter().any(|item| item == bucket)
                        }
                    })
                    && check_client_guardrail(key.caps, op)
            }));
    if allow {
        AuthDecision::Allow
    } else {
        AuthDecision::Deny403
    }
}
#[must_use]
pub fn authorize_copy(
    src_public_read: bool,
    sig_valid: bool,
    key: Option<&KeyEntry>,
    src_bucket: &str,
    dst_bucket: &str,
) -> AuthDecision {
    if authorize_server(src_public_read, sig_valid, key, src_bucket, S3Op::GetObject)
        == AuthDecision::Allow
        && authorize_server(false, sig_valid, key, dst_bucket, S3Op::PutObject)
            == AuthDecision::Allow
    {
        AuthDecision::Allow
    } else {
        AuthDecision::Deny403
    }
}

use crate::types::{BucketName, HttpRequestHead, ObjectKey, S3Error, is_valid_xml_1_0_char};
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MetadataDirective {
    Copy,
    Replace,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ResolvedRoute {
    ListBuckets,
    HeadBucket {
        bucket: BucketName,
    },
    CreateBucket {
        bucket: BucketName,
    },
    DeleteBucket {
        bucket: BucketName,
    },
    ListObjectsV2 {
        bucket: BucketName,
        prefix: Option<String>,
        delimiter: Option<String>,
        max_keys: u32,
        continuation_token: Option<String>,
        start_after: Option<String>,
    },
    DeleteObjects {
        bucket: BucketName,
    },
    GetObject {
        bucket: BucketName,
        key: ObjectKey,
    },
    HeadObject {
        bucket: BucketName,
        key: ObjectKey,
    },
    PutObject {
        bucket: BucketName,
        key: ObjectKey,
    },
    CopyObject {
        dst_bucket: BucketName,
        dst_key: ObjectKey,
        src_bucket: BucketName,
        src_key: ObjectKey,
        metadata_directive: MetadataDirective,
    },
    DeleteObject {
        bucket: BucketName,
        key: ObjectKey,
    },
    CreateMultipartUpload {
        bucket: BucketName,
        key: ObjectKey,
    },
    UploadPart {
        bucket: BucketName,
        key: ObjectKey,
        upload_id: String,
        part_number: u16,
    },
    CompleteMultipartUpload {
        bucket: BucketName,
        key: ObjectKey,
        upload_id: String,
    },
    AbortMultipartUpload {
        bucket: BucketName,
        key: ObjectKey,
        upload_id: String,
    },
}
fn bad_route() -> S3Error {
    S3Error {
        status: 400,
        code: "InvalidRequest".into(),
        message: "invalid S3 request".into(),
        resource: None,
        request_id: None,
    }
}
/// Validates a single Host or :authority value and returns its lowercase host without port.
pub fn parse_valid_host_header(raw: &str) -> Result<String, S3Error> {
    let (host, port) = if let Some(rest) = raw.strip_prefix('[') {
        let end = rest.find(']').ok_or_else(bad_route)?;
        let address = &rest[..end];
        address
            .parse::<std::net::Ipv6Addr>()
            .map_err(|_| bad_route())?;
        let suffix = &rest[end + 1..];
        let port = if suffix.is_empty() {
            None
        } else {
            Some(suffix.strip_prefix(':').ok_or_else(bad_route)?)
        };
        (&raw[..end + 2], port)
    } else {
        let (host, port) = raw
            .split_once(':')
            .map_or((raw, None), |(h, p)| (h, Some(p)));
        if host.is_empty()
            || host.len() > 253
            || !host.split('.').all(|label| {
                !label.is_empty()
                    && label.len() <= 63
                    && label.as_bytes()[0].is_ascii_alphanumeric()
                    && label.as_bytes()[label.len() - 1].is_ascii_alphanumeric()
                    && label
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b == b'-')
            })
        {
            return Err(bad_route());
        }
        (host, port)
    };
    if let Some(port) = port
        && (port.is_empty()
            || !port.bytes().all(|b| b.is_ascii_digit())
            || port.parse::<u16>().is_err())
    {
        return Err(bad_route());
    }
    Ok(host.to_ascii_lowercase())
}

fn has_dot_segment(path: &str) -> bool {
    path.split('/').any(|s| s == "." || s == "..")
}

fn unsigned_decimal(value: &str) -> Result<u64, S3Error> {
    if value.is_empty() || !value.bytes().all(|b| b.is_ascii_digit()) {
        return Err(bad_route());
    }
    value.parse().map_err(|_| bad_route())
}

fn unsupported_route() -> S3Error {
    S3Error {
        status: 501,
        code: "NotImplemented".into(),
        message: "unsupported S3 operation".into(),
        resource: None,
        request_id: None,
    }
}
fn decode_path(value: &str) -> Result<String, S3Error> {
    let bytes = value.as_bytes();
    let mut result = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            let hex = bytes.get(i + 1..i + 3).ok_or_else(bad_route)?;
            let text = std::str::from_utf8(hex).map_err(|_| bad_route())?;
            result.push(u8::from_str_radix(text, 16).map_err(|_| bad_route())?);
            i += 3;
        } else {
            result.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(result).map_err(|_| bad_route())
}
pub fn resolve_route(
    head: &HttpRequestHead,
    virtual_host_domains: &[String],
) -> Result<ResolvedRoute, S3Error> {
    let uri: http::Uri = head.uri.parse().map_err(|_| bad_route())?;
    let raw_path = uri.path();
    if has_dot_segment(&decode_path(raw_path)?) {
        return Err(bad_route());
    }
    let header = |name: &str| {
        head.headers
            .iter()
            .find(|(key, _)| key.eq_ignore_ascii_case(name))
            .map(|(_, value)| value.as_str())
    };
    if head
        .headers
        .iter()
        .filter(|(name, _)| name.eq_ignore_ascii_case("host"))
        .count()
        > 1
    {
        return Err(bad_route());
    }
    let uri_host = uri
        .authority()
        .map(|authority| parse_valid_host_header(authority.as_str()))
        .transpose()?;
    let original_host = header("host").or_else(|| uri.authority().map(|value| value.as_str()));
    let host = header("host")
        .map(parse_valid_host_header)
        .transpose()?
        .or(uri_host)
        .unwrap_or_default();
    let host_lower = &host;
    let vhost = virtual_host_domains.iter().find_map(|domain| {
        if domain.is_empty() {
            return None;
        }
        let domain_lower = domain.to_ascii_lowercase();
        host_lower
            .strip_suffix(domain_lower.as_str())
            .and_then(|prefix| prefix.strip_suffix('.'))
            .filter(|prefix| !prefix.is_empty())
            .and_then(|prefix| original_host.and_then(|raw| raw.get(..prefix.len())))
    });
    let path = raw_path.strip_prefix('/').unwrap_or(raw_path);
    let (bucket_raw, key_raw) = if let Some(bucket) = vhost {
        (bucket, path)
    } else {
        path.split_once('/').unwrap_or((path, ""))
    };
    let mut query = Vec::new();
    if let Some(raw) = uri.query() {
        for item in raw.split('&') {
            let (k, v) = item.split_once('=').unwrap_or((item, ""));
            query.push((decode_path(k)?, decode_path(v)?));
        }
    }
    let q = |name: &str| {
        query
            .iter()
            .find(|(k, _)| k == name)
            .map(|(_, v)| v.as_str())
    };
    if query.iter().any(|(name, value)| {
        matches!(
            name.as_str(),
            "prefix" | "delimiter" | "continuation-token" | "start-after"
        ) && !value.chars().all(is_valid_xml_1_0_char)
    }) {
        return Err(bad_route());
    }
    const CONTROL: &[&str] = &[
        "list-type",
        "prefix",
        "delimiter",
        "max-keys",
        "continuation-token",
        "start-after",
        "uploadId",
        "partNumber",
        "uploads",
        "delete",
    ];
    for name in CONTROL {
        if query.iter().filter(|(key, _)| key == name).count() > 1 {
            return Err(bad_route());
        }
    }
    if query.iter().any(|(name, _)| {
        matches!(
            name.as_str(),
            "acl" | "policy" | "lifecycle" | "cors" | "tagging" | "versioning" | "location"
        )
    }) || q("list-type").is_some_and(|v| v != "2")
    {
        return Err(unsupported_route());
    }
    if q("partNumber").is_some() && q("uploadId").is_none()
        || q("uploads").is_some() && q("uploadId").is_some()
    {
        return Err(bad_route());
    }
    if head.method == http::Method::PUT
        && q("uploadId").is_some()
        && header("x-amz-copy-source").is_some()
    {
        return Err(unsupported_route());
    }
    let listing = [
        "list-type",
        "prefix",
        "delimiter",
        "max-keys",
        "continuation-token",
        "start-after",
    ];
    let has_listing = listing.iter().any(|name| q(name).is_some());
    if (has_listing && (head.method != http::Method::GET || !key_raw.is_empty()))
        || (q("delete").is_some() && (head.method != http::Method::POST || !key_raw.is_empty()))
        || (q("uploads").is_some() && (head.method != http::Method::POST || key_raw.is_empty()))
        || (q("uploadId").is_some() && key_raw.is_empty())
        || (q("partNumber").is_some() && head.method != http::Method::PUT)
        || (has_listing && q("delete").is_some())
    {
        return Err(bad_route());
    }
    if bucket_raw.is_empty() {
        return if head.method == http::Method::GET {
            Ok(ResolvedRoute::ListBuckets)
        } else {
            Err(bad_route())
        };
    }
    let bucket_name = if vhost.is_some() {
        bucket_raw.to_string()
    } else {
        decode_path(bucket_raw)?
    };
    let bucket = BucketName::new(bucket_name).map_err(|_| bad_route())?;
    if key_raw.is_empty() {
        return match head.method {
            http::Method::HEAD => Ok(ResolvedRoute::HeadBucket { bucket }),
            http::Method::PUT => Ok(ResolvedRoute::CreateBucket { bucket }),
            http::Method::DELETE => Ok(ResolvedRoute::DeleteBucket { bucket }),
            http::Method::POST if q("delete").is_some() => {
                Ok(ResolvedRoute::DeleteObjects { bucket })
            }
            http::Method::GET => Ok(ResolvedRoute::ListObjectsV2 {
                bucket,
                prefix: q("prefix").map(str::to_owned),
                delimiter: q("delimiter").map(str::to_owned),
                max_keys: q("max-keys")
                    .map(unsigned_decimal)
                    .transpose()?
                    .unwrap_or(1000)
                    .min(1000) as u32,
                continuation_token: q("continuation-token").map(str::to_owned),
                start_after: q("start-after").map(str::to_owned),
            }),
            _ => Err(bad_route()),
        };
    }
    let key = ObjectKey::new(decode_path(key_raw)?).map_err(|_| bad_route())?;
    if let Some(upload_id) = q("uploadId") {
        return match head.method {
            http::Method::PUT => {
                let part_number =
                    u16::try_from(unsigned_decimal(q("partNumber").ok_or_else(bad_route)?)?)
                        .map_err(|_| bad_route())?;
                if !(1..=10000).contains(&part_number) || upload_id.is_empty() {
                    return Err(bad_route());
                }
                Ok(ResolvedRoute::UploadPart {
                    bucket,
                    key,
                    upload_id: upload_id.into(),
                    part_number,
                })
            }
            http::Method::POST if !upload_id.is_empty() => {
                Ok(ResolvedRoute::CompleteMultipartUpload {
                    bucket,
                    key,
                    upload_id: upload_id.into(),
                })
            }
            http::Method::DELETE if !upload_id.is_empty() => {
                Ok(ResolvedRoute::AbortMultipartUpload {
                    bucket,
                    key,
                    upload_id: upload_id.into(),
                })
            }
            _ => Err(bad_route()),
        };
    }
    match head.method {
        http::Method::GET => Ok(ResolvedRoute::GetObject { bucket, key }),
        http::Method::HEAD => Ok(ResolvedRoute::HeadObject { bucket, key }),
        http::Method::DELETE => Ok(ResolvedRoute::DeleteObject { bucket, key }),
        http::Method::POST if q("uploads").is_some() => {
            Ok(ResolvedRoute::CreateMultipartUpload { bucket, key })
        }
        http::Method::PUT => {
            if let Some(source) = header("x-amz-copy-source") {
                let source = source.strip_prefix('/').unwrap_or(source);
                if has_dot_segment(&decode_path(source)?) {
                    return Err(bad_route());
                }
                let (source_bucket, source_key) = source.split_once('/').ok_or_else(bad_route)?;
                let src_bucket =
                    BucketName::new(decode_path(source_bucket)?).map_err(|_| bad_route())?;
                let src_key = ObjectKey::new(decode_path(source_key)?).map_err(|_| bad_route())?;
                let metadata_directive = match header("x-amz-metadata-directive") {
                    None | Some("COPY") => MetadataDirective::Copy,
                    Some("REPLACE") => MetadataDirective::Replace,
                    _ => return Err(bad_route()),
                };
                Ok(ResolvedRoute::CopyObject {
                    dst_bucket: bucket,
                    dst_key: key,
                    src_bucket,
                    src_key,
                    metadata_directive,
                })
            } else {
                Ok(ResolvedRoute::PutObject { bucket, key })
            }
        }
        _ => Err(bad_route()),
    }
}
