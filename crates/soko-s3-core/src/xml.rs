//! S3 error codecs.
use crate::types::{CoreError, HttpResponseHead, S3Error, is_valid_xml_1_0_char};
#[must_use]
pub fn parse_head_error(
    head: &HttpResponseHead,
    bucket: Option<&str>,
    key: Option<&str>,
) -> S3Error {
    let code = match head.status {
        304 => "NotModified",
        403 => "AccessDenied",
        404 if key.is_some() => "NoSuchKey",
        404 if bucket.is_some() => "NoSuchBucket",
        404 => "NotFound",
        412 => "PreconditionFailed",
        _ => "UnknownError",
    };
    let resource = match (bucket, key) {
        (Some(bucket), Some(key)) => Some(format!("/{bucket}/{key}")),
        (Some(bucket), None) => Some(format!("/{bucket}")),
        _ => None,
    };
    let request_id = head
        .headers
        .iter()
        .find(|(name, _)| name.eq_ignore_ascii_case("x-amz-request-id"))
        .map(|(_, value)| value.clone());
    S3Error {
        status: head.status,
        code: code.into(),
        message: code.into(),
        resource,
        request_id,
    }
}
fn escape(value: &str) -> String {
    value
        .replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&apos;")
        .replace('\r', "&#13;")
}
fn checked_xml(xml: String) -> Result<String, CoreError> {
    if xml.chars().all(is_valid_xml_1_0_char) {
        Ok(xml)
    } else {
        Err(CoreError::InvalidValue("invalid XML 1.0 character".into()))
    }
}
fn escape_error(value: &str) -> String {
    let sanitized: String = value
        .chars()
        .map(|c| {
            if is_valid_xml_1_0_char(c) {
                c
            } else {
                '\u{FFFD}'
            }
        })
        .collect();
    escape(&sanitized)
}
#[must_use]
pub fn encode_error_xml(error: &S3Error) -> String {
    let mut xml = format!(
        "<Error><Code>{}</Code><Message>{}</Message>",
        escape_error(&error.code),
        escape_error(&error.message)
    );
    if let Some(resource) = &error.resource {
        xml.push_str(&format!("<Resource>{}</Resource>", escape_error(resource)));
    }
    if let Some(request_id) = &error.request_id {
        xml.push_str(&format!(
            "<RequestId>{}</RequestId>",
            escape_error(request_id)
        ));
    }
    xml.push_str("</Error>");
    xml
}

pub fn parse_error_xml(status: u16, input: &str) -> Result<S3Error, CoreError> {
    let tree = root(input, "Error")?;
    Ok(S3Error {
        status,
        code: tree.value("Code")?,
        message: tree.optional_value("Message")?.unwrap_or_default(),
        resource: tree.optional_value("Resource")?,
        request_id: tree.optional_value("RequestId")?,
    })
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CompleteMultipartResult {
    pub location: String,
    pub bucket: String,
    pub key: String,
    pub etag: String,
}
pub fn encode_complete_multipart_result_xml(
    result: &CompleteMultipartResult,
) -> Result<String, CoreError> {
    checked_xml(format!(
        "<CompleteMultipartUploadResult><Location>{}</Location><Bucket>{}</Bucket><Key>{}</Key><ETag>{}</ETag></CompleteMultipartUploadResult>",
        escape(&result.location),
        escape(&result.bucket),
        escape(&result.key),
        escape(&result.etag)
    ))
}
pub fn parse_complete_multipart_result_xml(
    status: u16,
    input: &str,
) -> Result<CompleteMultipartResult, S3Error> {
    let invalid = || S3Error {
        status,
        code: "InvalidResponse".into(),
        message: "invalid completion XML".into(),
        resource: None,
        request_id: None,
    };
    let tree = crate::xml_tree::parse(input).map_err(|_| invalid())?;
    if tree.name == "Error" {
        return Err(parse_error_xml(status, input).unwrap_or_else(|_| invalid()));
    }
    if tree.name != "CompleteMultipartUploadResult" {
        return Err(invalid());
    }
    let etag = tree.value("ETag").map_err(|_| invalid())?;
    if etag.is_empty() {
        return Err(invalid());
    }
    Ok(CompleteMultipartResult {
        location: tree
            .optional_value("Location")
            .map_err(|_| invalid())?
            .unwrap_or_default(),
        bucket: tree
            .optional_value("Bucket")
            .map_err(|_| invalid())?
            .unwrap_or_default(),
        key: tree
            .optional_value("Key")
            .map_err(|_| invalid())?
            .unwrap_or_default(),
        etag,
    })
}

pub fn parse_complete_multipart_result_or_error_xml(
    input: &str,
) -> Result<CompleteMultipartResult, S3Error> {
    parse_complete_multipart_result_xml(200, input)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BucketItem {
    pub name: String,
    pub creation_date: String,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ObjectItem {
    pub key: String,
    pub last_modified: String,
    pub etag: String,
    pub size: u64,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ListObjectsV2Result {
    pub name: String,
    pub prefix: String,
    pub start_after: Option<String>,
    pub continuation_token: Option<String>,
    pub max_keys: u32,
    pub is_truncated: bool,
    pub next_continuation_token: Option<String>,
    pub contents: Vec<ObjectItem>,
    pub common_prefixes: Vec<String>,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeleteObjectsRequest {
    pub keys: Vec<String>,
    pub quiet: bool,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeleteError {
    pub key: String,
    pub code: String,
    pub message: String,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeleteObjectsResult {
    pub deleted: Vec<String>,
    pub errors: Vec<DeleteError>,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CopyObjectResult {
    pub last_modified: String,
    pub etag: String,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CreateMultipartResult {
    pub bucket: String,
    pub key: String,
    pub upload_id: String,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CompletedPart {
    pub part_number: u16,
    pub etag: String,
}
fn element(name: &str, value: &str) -> String {
    format!("<{name}>{}</{name}>", escape(value))
}
fn root(input: &str, name: &str) -> Result<crate::xml_tree::Node, crate::types::CoreError> {
    let tree = crate::xml_tree::parse(input)?;
    if tree.name != name {
        return Err(crate::types::CoreError::InvalidValue(
            "unexpected XML root".into(),
        ));
    }
    Ok(tree)
}
pub fn encode_list_buckets_xml(buckets: &[BucketItem]) -> Result<String, CoreError> {
    let body = buckets
        .iter()
        .map(|v| {
            format!(
                "<Bucket>{}{}</Bucket>",
                element("Name", &v.name),
                element("CreationDate", &v.creation_date)
            )
        })
        .collect::<String>();
    checked_xml(format!(
        "<ListAllMyBucketsResult><Buckets>{body}</Buckets></ListAllMyBucketsResult>"
    ))
}
pub fn parse_list_buckets_xml(input: &str) -> Result<Vec<BucketItem>, crate::types::CoreError> {
    let tree = root(input, "ListAllMyBucketsResult")?;
    let buckets = tree
        .child("Buckets")
        .ok_or_else(|| crate::types::CoreError::InvalidValue("missing buckets".into()))?;
    buckets
        .values("Bucket")
        .map(|b| {
            Ok(BucketItem {
                name: b.value("Name")?,
                creation_date: b.value("CreationDate")?,
            })
        })
        .collect()
}
pub fn encode_list_objects_v2_xml(result: &ListObjectsV2Result) -> Result<String, CoreError> {
    let mut body = format!(
        "{}{}{}{}",
        element("Name", &result.name),
        element("Prefix", &result.prefix),
        element("MaxKeys", &result.max_keys.to_string()),
        element(
            "IsTruncated",
            if result.is_truncated { "true" } else { "false" }
        )
    );
    if let Some(value) = &result.start_after {
        body.push_str(&element("StartAfter", value));
    }
    if let Some(value) = &result.continuation_token {
        body.push_str(&element("ContinuationToken", value));
    }
    if let Some(token) = &result.next_continuation_token {
        body.push_str(&element("NextContinuationToken", token));
    }
    for item in &result.contents {
        body.push_str(&format!(
            "<Contents>{}{}{}{}</Contents>",
            element("Key", &item.key),
            element("LastModified", &item.last_modified),
            element("ETag", &item.etag),
            element("Size", &item.size.to_string())
        ));
    }
    for prefix in &result.common_prefixes {
        body.push_str(&format!(
            "<CommonPrefixes>{}</CommonPrefixes>",
            element("Prefix", prefix)
        ));
    }
    checked_xml(format!("<ListBucketResult>{body}</ListBucketResult>"))
}
fn decode_list_value(value: String, encoded: bool) -> Result<String, CoreError> {
    if !encoded {
        return Ok(value);
    }
    let bytes = value.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'+' => {
                out.push(b' ');
                i += 1;
            }
            b'%' => {
                let pair = bytes
                    .get(i + 1..i + 3)
                    .ok_or_else(|| CoreError::InvalidValue("invalid URL encoding".into()))?;
                if !pair.iter().all(u8::is_ascii_hexdigit) {
                    return Err(CoreError::InvalidValue("invalid URL encoding".into()));
                }
                let hex = std::str::from_utf8(pair)
                    .map_err(|_| CoreError::InvalidValue("invalid URL encoding".into()))?;
                out.push(
                    u8::from_str_radix(hex, 16)
                        .map_err(|_| CoreError::InvalidValue("invalid URL encoding".into()))?,
                );
                i += 3;
            }
            byte => {
                out.push(byte);
                i += 1;
            }
        }
    }
    String::from_utf8(out).map_err(|_| CoreError::InvalidValue("invalid URL encoding".into()))
}

pub fn parse_list_objects_v2_xml(input: &str) -> Result<ListObjectsV2Result, CoreError> {
    let tree = root(input, "ListBucketResult")?;
    let invalid = || CoreError::InvalidValue("invalid list result".into());
    let encoded = match tree.optional_value("EncodingType")?.as_deref() {
        None => false,
        Some("url") => true,
        _ => return Err(invalid()),
    };
    let contents = tree
        .values("Contents")
        .map(|v| {
            Ok(ObjectItem {
                key: decode_list_value(v.value("Key")?, encoded)?,
                last_modified: v.value("LastModified")?,
                etag: v.value("ETag")?,
                size: v.value("Size")?.parse().map_err(|_| invalid())?,
            })
        })
        .collect::<Result<Vec<_>, CoreError>>()?;
    let common_prefixes = tree
        .values("CommonPrefixes")
        .flat_map(|v| v.values("Prefix"))
        .map(|v| {
            if !v.children.is_empty() {
                return Err(invalid());
            }
            decode_list_value(v.text.clone(), encoded)
        })
        .collect::<Result<Vec<_>, _>>()?;
    let is_truncated = match tree.value("IsTruncated")?.as_str() {
        "true" => true,
        "false" => false,
        _ => return Err(invalid()),
    };
    Ok(ListObjectsV2Result {
        name: tree.value("Name")?,
        prefix: decode_list_value(tree.optional_value("Prefix")?.unwrap_or_default(), encoded)?,
        start_after: tree
            .optional_value("StartAfter")?
            .map(|v| decode_list_value(v, encoded))
            .transpose()?,
        continuation_token: tree
            .optional_value("ContinuationToken")?
            .map(|v| decode_list_value(v, encoded))
            .transpose()?,
        max_keys: tree.value("MaxKeys")?.parse().map_err(|_| invalid())?,
        is_truncated,
        next_continuation_token: tree
            .optional_value("NextContinuationToken")?
            .map(|v| decode_list_value(v, encoded))
            .transpose()?,
        contents,
        common_prefixes,
    })
}
pub fn encode_delete_objects_request_xml(
    request: &DeleteObjectsRequest,
) -> Result<String, CoreError> {
    let objects = request
        .keys
        .iter()
        .map(|key| format!("<Object>{}</Object>", element("Key", key)))
        .collect::<String>();
    checked_xml(format!(
        "<Delete>{objects}{}</Delete>",
        element("Quiet", if request.quiet { "true" } else { "false" })
    ))
}
pub fn parse_delete_objects_request_xml(
    input: &str,
) -> Result<DeleteObjectsRequest, crate::types::CoreError> {
    let tree = root(input, "Delete")?;
    let keys = tree
        .values("Object")
        .map(|v| v.value("Key"))
        .collect::<Result<Vec<_>, _>>()?;
    if !(1..=1000).contains(&keys.len()) {
        return Err(CoreError::InvalidValue("invalid object count".into()));
    }
    let quiet_value = tree.optional_value("Quiet")?;
    let quiet = match quiet_value.as_deref() {
        None | Some("false") => false,
        Some("true") => true,
        _ => {
            return Err(crate::types::CoreError::InvalidValue(
                "invalid quiet flag".into(),
            ));
        }
    };
    Ok(DeleteObjectsRequest { keys, quiet })
}
pub fn encode_delete_objects_result_xml(result: &DeleteObjectsResult) -> Result<String, CoreError> {
    let mut body = result
        .deleted
        .iter()
        .map(|key| format!("<Deleted>{}</Deleted>", element("Key", key)))
        .collect::<String>();
    for e in &result.errors {
        body.push_str(&format!(
            "<Error>{}{}{}</Error>",
            element("Key", &e.key),
            element("Code", &e.code),
            element("Message", &e.message)
        ));
    }
    checked_xml(format!("<DeleteResult>{body}</DeleteResult>"))
}
pub fn parse_delete_objects_result_xml(
    input: &str,
) -> Result<DeleteObjectsResult, crate::types::CoreError> {
    let tree = root(input, "DeleteResult")?;
    let deleted = tree
        .values("Deleted")
        .map(|v| v.value("Key"))
        .collect::<Result<Vec<_>, _>>()?;
    let errors = tree
        .values("Error")
        .map(|v| {
            Ok(DeleteError {
                key: v.value("Key")?,
                code: v.value("Code")?,
                message: v.value("Message")?,
            })
        })
        .collect::<Result<Vec<_>, crate::types::CoreError>>()?;
    Ok(DeleteObjectsResult { deleted, errors })
}
pub fn encode_copy_object_result_xml(result: &CopyObjectResult) -> Result<String, CoreError> {
    checked_xml(format!(
        "<CopyObjectResult>{}{}</CopyObjectResult>",
        element("LastModified", &result.last_modified),
        element("ETag", &result.etag)
    ))
}
pub fn parse_copy_object_result_xml(
    input: &str,
) -> Result<CopyObjectResult, crate::types::CoreError> {
    let tree = root(input, "CopyObjectResult")?;
    Ok(CopyObjectResult {
        last_modified: tree.value("LastModified")?,
        etag: tree.value("ETag")?,
    })
}
pub fn encode_create_multipart_xml(result: &CreateMultipartResult) -> Result<String, CoreError> {
    checked_xml(format!(
        "<InitiateMultipartUploadResult>{}{}{}</InitiateMultipartUploadResult>",
        element("Bucket", &result.bucket),
        element("Key", &result.key),
        element("UploadId", &result.upload_id)
    ))
}
pub fn parse_create_multipart_xml(
    input: &str,
) -> Result<CreateMultipartResult, crate::types::CoreError> {
    let tree = root(input, "InitiateMultipartUploadResult")?;
    Ok(CreateMultipartResult {
        bucket: tree.value("Bucket")?,
        key: tree.value("Key")?,
        upload_id: tree.value("UploadId")?,
    })
}
pub fn encode_complete_multipart_request_xml(parts: &[CompletedPart]) -> Result<String, CoreError> {
    let body = parts
        .iter()
        .map(|p| {
            format!(
                "<Part>{}{}</Part>",
                element("PartNumber", &p.part_number.to_string()),
                element("ETag", &p.etag)
            )
        })
        .collect::<String>();
    checked_xml(format!(
        "<CompleteMultipartUpload>{body}</CompleteMultipartUpload>"
    ))
}
pub fn parse_complete_multipart_request_xml(
    input: &str,
) -> Result<Vec<CompletedPart>, crate::types::CoreError> {
    let tree = root(input, "CompleteMultipartUpload")?;
    let parts = tree
        .values("Part")
        .map(|part| {
            let etag = part.value("ETag")?;
            if etag.is_empty() {
                return Err(CoreError::InvalidValue("empty part etag".into()));
            }
            Ok(CompletedPart {
                part_number: part
                    .value("PartNumber")?
                    .parse()
                    .map_err(|_| CoreError::InvalidValue("invalid part number".into()))?,
                etag,
            })
        })
        .collect::<Result<Vec<_>, CoreError>>()?;
    if !(1..=10_000).contains(&parts.len()) {
        return Err(CoreError::InvalidValue("invalid part count".into()));
    }
    Ok(parts)
}
