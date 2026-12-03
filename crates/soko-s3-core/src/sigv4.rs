//! AWS Signature Version 4 signing and verification.
use crate::types::{CoreError, Credentials, HttpRequestHead, Timestamp};
use hmac::{Hmac, Mac};
use sha2::{Digest, Sha256};

type HmacSha256 = Hmac<Sha256>;
const UNSIGNED: &str = "UNSIGNED-PAYLOAD";
const STREAMING: &str = "STREAMING-AWS4-HMAC-SHA256-PAYLOAD";
pub const MAX_STREAMING_CHUNK_BYTES: usize = 16 * 1024 * 1024;
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PayloadHashMode {
    ExactSha256(String),
    UnsignedPayload,
    StreamingAws4HmacSha256 { content_len: u64 },
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VerifiedAuth {
    pub access_key_id: String,
    pub payload_mode: PayloadHashMode,
    pub is_presigned: bool,
    pub seed_signature: String,
    pub signing_date: String,
    pub region: String,
}
fn invalid() -> CoreError {
    CoreError::InvalidValue("invalid SigV4 request".into())
}
fn hmac(key: &[u8], input: &[u8]) -> Result<Vec<u8>, CoreError> {
    let mut mac = HmacSha256::new_from_slice(key).map_err(|_| invalid())?;
    mac.update(input);
    Ok(mac.finalize().into_bytes().to_vec())
}
fn signing_key(secret: &str, day: &str, region: &str) -> Result<Vec<u8>, CoreError> {
    let date = hmac(format!("AWS4{secret}").as_bytes(), day.as_bytes())?;
    let region = hmac(&date, region.as_bytes())?;
    let service = hmac(&region, b"s3")?;
    hmac(&service, b"aws4_request")
}
fn digest(bytes: &[u8]) -> String {
    hex::encode(Sha256::digest(bytes))
}
pub(crate) fn percent_encode(value: &[u8], slash: bool) -> String {
    let mut output = String::new();
    for &b in value {
        if b.is_ascii_alphanumeric()
            || matches!(b, b'-' | b'_' | b'.' | b'~')
            || (slash && b == b'/')
        {
            output.push(char::from(b));
        } else {
            use std::fmt::Write;
            let _ = write!(output, "%{b:02X}");
        }
    }
    output
}
fn percent_decode(value: &str) -> Result<Vec<u8>, CoreError> {
    let bytes = value.as_bytes();
    let mut result = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            let pair = bytes.get(i + 1..i + 3).ok_or_else(invalid)?;
            let text = std::str::from_utf8(pair).map_err(|_| invalid())?;
            result.push(u8::from_str_radix(text, 16).map_err(|_| invalid())?);
            i += 3;
        } else {
            result.push(bytes[i]);
            i += 1;
        }
    }
    Ok(result)
}
fn canonical_query(query: Option<&str>, omit_signature: bool) -> Result<String, CoreError> {
    let mut pairs = Vec::new();
    if let Some(query) = query {
        for pair in query.split('&') {
            if pair.is_empty() {
                continue;
            }
            let (k, v) = pair.split_once('=').unwrap_or((pair, ""));
            let k = percent_encode(&percent_decode(k)?, false);
            let v = percent_encode(&percent_decode(v)?, false);
            if !omit_signature || k != "X-Amz-Signature" {
                pairs.push((k, v));
            }
        }
    }
    pairs.sort_unstable();
    Ok(pairs
        .into_iter()
        .map(|(k, v)| format!("{k}={v}"))
        .collect::<Vec<_>>()
        .join("&"))
}
fn canonical_headers(head: &HttpRequestHead, names: &[String]) -> Result<String, CoreError> {
    let mut canonical = String::new();
    for name in names {
        let values: Vec<String> = head
            .headers
            .iter()
            .filter(|(key, _)| key.eq_ignore_ascii_case(name))
            .map(|(_, value)| value.split_ascii_whitespace().collect::<Vec<_>>().join(" "))
            .collect();
        if values.is_empty() {
            return Err(invalid());
        }
        canonical.push_str(name);
        canonical.push(':');
        canonical.push_str(&values.join(","));
        canonical.push('\n');
    }
    Ok(canonical)
}
fn canonical_request(
    head: &HttpRequestHead,
    names: &[String],
    payload: &str,
    omit_signature: bool,
) -> Result<String, CoreError> {
    let uri: http::Uri = head.uri.parse().map_err(|_| invalid())?;
    let path = if uri.path().is_empty() {
        "/"
    } else {
        uri.path()
    };
    let path = path
        .split('/')
        .map(|segment| percent_decode(segment).map(|decoded| percent_encode(&decoded, false)))
        .collect::<Result<Vec<_>, _>>()?
        .join("/");
    Ok(format!(
        "{}\n{}\n{}\n{}\n{}\n{}",
        head.method,
        path,
        canonical_query(uri.query(), omit_signature)?,
        canonical_headers(head, names)?,
        names.join(";"),
        payload
    ))
}
fn header<'a>(head: &'a HttpRequestHead, name: &str) -> Option<&'a str> {
    head.headers
        .iter()
        .find(|(key, _)| key.eq_ignore_ascii_case(name))
        .map(|(_, v)| v.as_str())
}
fn set_header(head: &mut HttpRequestHead, name: &str, value: String) {
    head.headers
        .retain(|(key, _)| !key.eq_ignore_ascii_case(name));
    head.headers.push((name.into(), value));
}
fn payload_value(mode: &PayloadHashMode) -> &str {
    match mode {
        PayloadHashMode::ExactSha256(value) => value,
        PayloadHashMode::UnsignedPayload => UNSIGNED,
        PayloadHashMode::StreamingAws4HmacSha256 { .. } => STREAMING,
    }
}
pub fn sign_request(
    head: &mut HttpRequestHead,
    creds: &Credentials,
    region: &str,
    payload_mode: &PayloadHashMode,
    now: Timestamp,
) -> Result<(), CoreError> {
    let timestamp = now.format_iso8601()?;
    let day = timestamp.get(..8).ok_or_else(invalid)?;
    if let PayloadHashMode::ExactSha256(hash) = payload_mode
        && (hash.len() != 64 || !hash.bytes().all(|b| b.is_ascii_hexdigit()))
    {
        return Err(invalid());
    }
    set_header(head, "x-amz-date", timestamp.clone());
    set_header(
        head,
        "x-amz-content-sha256",
        payload_value(payload_mode).into(),
    );
    if let Some(token) = &creds.session_token {
        set_header(head, "x-amz-security-token", token.clone());
    }
    if let PayloadHashMode::StreamingAws4HmacSha256 { content_len } = payload_mode {
        set_header(
            head,
            "x-amz-decoded-content-length",
            content_len.to_string(),
        );
    }
    if header(head, "host").is_none() {
        let uri: http::Uri = head.uri.parse().map_err(|_| invalid())?;
        let host = uri.authority().ok_or_else(invalid)?.as_str().to_string();
        set_header(head, "host", host);
    }
    head.headers
        .retain(|(key, _)| !key.eq_ignore_ascii_case("authorization"));
    let mut names = head
        .headers
        .iter()
        .map(|(name, _)| name.to_ascii_lowercase())
        .collect::<Vec<_>>();
    names.sort_unstable();
    names.dedup();
    let canonical = canonical_request(head, &names, payload_value(payload_mode), false)?;
    let scope = format!("{day}/{region}/s3/aws4_request");
    let string_to_sign = format!(
        "AWS4-HMAC-SHA256\n{timestamp}\n{scope}\n{}",
        digest(canonical.as_bytes())
    );
    let signature = hex::encode(hmac(
        &signing_key(&creds.secret_access_key, day, region)?,
        string_to_sign.as_bytes(),
    )?);
    set_header(
        head,
        "authorization",
        format!(
            "AWS4-HMAC-SHA256 Credential={}/{scope}, SignedHeaders={}, Signature={signature}",
            creds.access_key_id,
            names.join(";")
        ),
    );
    Ok(())
}

use crate::types::{AddressingMode, BucketName, EndpointConfig, KeyEntry, ObjectKey, S3Error};
use subtle::ConstantTimeEq;
fn signature_error(code: &str) -> S3Error {
    S3Error {
        status: 403,
        code: code.into(),
        message: code.into(),
        resource: None,
        request_id: None,
    }
}
fn query_pairs(uri: &http::Uri) -> Result<Vec<(String, String)>, CoreError> {
    let mut pairs = Vec::new();
    if let Some(query) = uri.query() {
        for pair in query.split('&') {
            let (name, value) = pair.split_once('=').unwrap_or((pair, ""));
            let name = String::from_utf8(percent_decode(name)?).map_err(|_| invalid())?;
            let value = String::from_utf8(percent_decode(value)?).map_err(|_| invalid())?;
            pairs.push((name, value));
        }
    }
    Ok(pairs)
}
fn unique<'a>(pairs: &'a [(String, String)], name: &str) -> Option<&'a str> {
    let mut found = pairs
        .iter()
        .filter(|(key, _)| key == name)
        .map(|(_, value)| value.as_str());
    let first = found.next()?;
    if found.next().is_some() {
        return None;
    }
    Some(first)
}
pub fn presign_url(
    endpoint: &EndpointConfig,
    creds: &Credentials,
    method: http::Method,
    bucket: &BucketName,
    key: &ObjectKey,
    expires_secs: u64,
    now: Timestamp,
) -> Result<String, CoreError> {
    endpoint.validate()?;
    if !(1..=604_800).contains(&expires_secs) {
        return Err(invalid());
    }
    let endpoint_uri: http::Uri = endpoint.endpoint_url.parse().map_err(|_| invalid())?;
    let scheme = endpoint_uri.scheme_str().ok_or_else(invalid)?;
    let authority = endpoint_uri.authority().ok_or_else(invalid)?.as_str();
    if endpoint_uri.query().is_some() {
        return Err(invalid());
    }
    let host = match endpoint.addressing {
        AddressingMode::PathStyle => authority.to_string(),
        AddressingMode::VirtualHost => format!("{}.{}", bucket.as_str(), authority),
    };
    let base = endpoint_uri.path().trim_end_matches('/');
    let path = match endpoint.addressing {
        AddressingMode::PathStyle => format!(
            "{base}/{}/{}",
            bucket.as_str(),
            percent_encode(key.as_str().as_bytes(), true)
        ),
        AddressingMode::VirtualHost => {
            format!("{base}/{}", percent_encode(key.as_str().as_bytes(), true))
        }
    };
    let timestamp = now.format_iso8601()?;
    let day = timestamp.get(..8).ok_or_else(invalid)?;
    let scope = format!("{day}/{}/s3/aws4_request", endpoint.region);
    let mut pairs = vec![
        ("X-Amz-Algorithm", "AWS4-HMAC-SHA256".to_string()),
        (
            "X-Amz-Credential",
            format!("{}/{scope}", creds.access_key_id),
        ),
        ("X-Amz-Date", timestamp.clone()),
        ("X-Amz-Expires", expires_secs.to_string()),
        ("X-Amz-SignedHeaders", "host".to_string()),
    ];
    if let Some(token) = &creds.session_token {
        pairs.push(("X-Amz-Security-Token", token.clone()));
    }
    let query = pairs
        .iter()
        .map(|(k, v)| {
            format!(
                "{}={}",
                percent_encode(k.as_bytes(), false),
                percent_encode(v.as_bytes(), false)
            )
        })
        .collect::<Vec<_>>()
        .join("&");
    let mut head = HttpRequestHead {
        method,
        uri: format!("{scheme}://{host}{path}?{query}"),
        headers: vec![("host".into(), host)],
    };
    let names = vec!["host".to_string()];
    let canonical = canonical_request(&head, &names, UNSIGNED, true)?;
    let string_to_sign = format!(
        "AWS4-HMAC-SHA256\n{timestamp}\n{scope}\n{}",
        digest(canonical.as_bytes())
    );
    let signature = hex::encode(hmac(
        &signing_key(&creds.secret_access_key, day, &endpoint.region)?,
        string_to_sign.as_bytes(),
    )?);
    head.uri.push_str("&X-Amz-Signature=");
    head.uri.push_str(&signature);
    Ok(head.uri)
}
pub fn verify_request<'a, F>(
    head: &HttpRequestHead,
    expected_region: &str,
    now: Timestamp,
    allow_unsigned_body: bool,
    is_tls: bool,
    has_body_op: bool,
    key_lookup: F,
) -> Result<VerifiedAuth, S3Error>
where
    F: Fn(&str) -> Option<&'a KeyEntry>,
{
    let denied = || signature_error("AccessDenied");
    let bad = || signature_error("AuthorizationQueryParametersError");
    let uri: http::Uri = head.uri.parse().map_err(|_| denied())?;
    let query = query_pairs(&uri).map_err(|_| denied())?;
    let auth_params = [
        "X-Amz-Algorithm",
        "X-Amz-Credential",
        "X-Amz-Date",
        "X-Amz-Expires",
        "X-Amz-SignedHeaders",
        "X-Amz-Signature",
        "X-Amz-Security-Token",
    ];
    let presigned = query
        .iter()
        .any(|(name, _)| auth_params.contains(&name.as_str()));
    if presigned
        && (header(head, "authorization").is_some()
            || auth_params
                .iter()
                .any(|name| query.iter().filter(|(key, _)| key == name).count() > 1))
    {
        return Err(bad());
    }
    let mut auth_fields = Vec::new();
    if !presigned {
        let auth = header(head, "authorization").ok_or_else(denied)?;
        let fields = auth.strip_prefix("AWS4-HMAC-SHA256 ").ok_or_else(denied)?;
        for field in fields.split(',') {
            let (k, v) = field.trim().split_once('=').ok_or_else(denied)?;
            auth_fields.push((k.to_string(), v.to_string()));
        }
    }
    let field = |qname: &str, hname: &str| {
        if presigned {
            unique(&query, qname)
        } else {
            unique(&auth_fields, hname)
        }
    };
    if presigned && unique(&query, "X-Amz-Algorithm") != Some("AWS4-HMAC-SHA256") {
        return Err(bad());
    }
    let credential = field("X-Amz-Credential", "Credential").ok_or_else(denied)?;
    let mut scope_parts = credential.split('/');
    let access_key_id = scope_parts.next().ok_or_else(denied)?;
    let day = scope_parts.next().ok_or_else(denied)?;
    let region = scope_parts.next().ok_or_else(denied)?;
    if region != expected_region
        || scope_parts.next() != Some("s3")
        || scope_parts.next() != Some("aws4_request")
        || scope_parts.next().is_some()
        || day.len() != 8
    {
        return Err(denied());
    }
    let timestamp = if presigned {
        unique(&query, "X-Amz-Date")
    } else {
        header(head, "x-amz-date")
    }
    .ok_or_else(denied)?;
    let signed = Timestamp::parse_iso8601(timestamp).map_err(|_| denied())?;
    if timestamp.get(..8) != Some(day) {
        return Err(denied());
    }
    if presigned {
        let raw_expires = unique(&query, "X-Amz-Expires").ok_or_else(bad)?;
        if raw_expires.is_empty() || !raw_expires.bytes().all(|b| b.is_ascii_digit()) {
            return Err(bad());
        }
        let expires = raw_expires.parse::<u64>().map_err(|_| bad())?;
        if !(1..=604_800).contains(&expires) {
            return Err(bad());
        }
        if i128::from(signed.0) > i128::from(now.0) + 900 {
            return Err(signature_error("RequestTimeTooSkewed"));
        }
        if i128::from(now.0) > i128::from(signed.0) + i128::from(expires) {
            return Err(denied());
        }
    } else if (i128::from(now.0) - i128::from(signed.0)).abs() > 900 {
        return Err(signature_error("RequestTimeTooSkewed"));
    }
    let names_str = field("X-Amz-SignedHeaders", "SignedHeaders").ok_or_else(denied)?;
    let names: Vec<String> = names_str.split(';').map(str::to_string).collect();
    if names.is_empty()
        || !names.iter().any(|n| n == "host")
        || names.windows(2).any(|p| p[0] >= p[1])
        || names
            .iter()
            .any(|n| n.is_empty() || n != &n.to_ascii_lowercase())
    {
        return Err(denied());
    }
    if head
        .headers
        .iter()
        .filter(|(name, _)| name.eq_ignore_ascii_case("host"))
        .count()
        != 1
        || head
            .headers
            .iter()
            .filter(|(name, _)| name.eq_ignore_ascii_case("authorization"))
            .count()
            > 1
        || (presigned && header(head, "authorization").is_some())
        || head.headers.iter().any(|(name, _)| {
            let name = name.to_ascii_lowercase();
            name.starts_with("x-amz-") && name != "x-amz-content-sha256" && !names.contains(&name)
        })
        || head.headers.iter().enumerate().any(|(index, (name, _))| {
            name.to_ascii_lowercase().starts_with("x-amz-")
                && head
                    .headers
                    .iter()
                    .skip(index + 1)
                    .any(|(other, _)| other.eq_ignore_ascii_case(name))
        })
    {
        return Err(denied());
    }
    if !presigned && !names.iter().any(|n| n == "x-amz-date") {
        return Err(denied());
    }
    let payload = if presigned {
        header(head, "x-amz-content-sha256").unwrap_or(UNSIGNED)
    } else {
        header(head, "x-amz-content-sha256").ok_or_else(denied)?
    };
    if has_body_op && payload == UNSIGNED && !is_tls && !allow_unsigned_body {
        return Err(denied());
    }
    let payload_mode = if payload == UNSIGNED {
        PayloadHashMode::UnsignedPayload
    } else if payload == STREAMING {
        let len = header(head, "x-amz-decoded-content-length")
            .ok_or_else(denied)?
            .parse()
            .map_err(|_| denied())?;
        if !names.iter().any(|n| n == "x-amz-decoded-content-length") {
            return Err(denied());
        }
        PayloadHashMode::StreamingAws4HmacSha256 { content_len: len }
    } else if payload.len() == 64 && payload.bytes().all(|b| b.is_ascii_hexdigit()) {
        PayloadHashMode::ExactSha256(payload.into())
    } else {
        return Err(denied());
    };
    let key = key_lookup(access_key_id)
        .filter(|entry| entry.access_key_id == access_key_id)
        .ok_or_else(denied)?;
    let signature = field("X-Amz-Signature", "Signature").ok_or_else(denied)?;
    let given = hex::decode(signature).map_err(|_| denied())?;
    let canonical_payload = if presigned { UNSIGNED } else { payload };
    let canonical =
        canonical_request(head, &names, canonical_payload, presigned).map_err(|_| denied())?;
    let scope = format!("{day}/{region}/s3/aws4_request");
    let string_to_sign = format!(
        "AWS4-HMAC-SHA256\n{timestamp}\n{scope}\n{}",
        digest(canonical.as_bytes())
    );
    let expected = hmac(
        &signing_key(&key.secret_access_key, day, region).map_err(|_| denied())?,
        string_to_sign.as_bytes(),
    )
    .map_err(|_| denied())?;
    if given.len() != expected.len() || !bool::from(given.ct_eq(&expected)) {
        return Err(signature_error("SignatureDoesNotMatch"));
    }
    Ok(VerifiedAuth {
        access_key_id: access_key_id.into(),
        payload_mode,
        is_presigned: presigned,
        seed_signature: signature.into(),
        signing_date: timestamp.into(),
        region: region.into(),
    })
}

/// Incremental verifier for AWS chunked payloads.
pub struct StreamingSigV4Verifier {
    secret: String,
    signing_date: String,
    region: String,
    previous: String,
    expected_decoded_len: u64,
    decoded_len: u64,
    buffer: Vec<u8>,
    finished: bool,
}
impl StreamingSigV4Verifier {
    #[must_use]
    pub fn new(
        secret_access_key: &str,
        signing_date: &str,
        region: &str,
        seed_signature: &str,
        expected_decoded_len: u64,
    ) -> Self {
        Self {
            secret: secret_access_key.into(),
            signing_date: signing_date.into(),
            region: region.into(),
            previous: seed_signature.into(),
            expected_decoded_len,
            decoded_len: 0,
            buffer: Vec::new(),
            finished: false,
        }
    }
    pub fn feed(&mut self, wire_chunk: &[u8]) -> Result<Vec<u8>, S3Error> {
        let invalid_stream = || signature_error("SignatureDoesNotMatch");
        if self.finished && !wire_chunk.is_empty() {
            return Err(invalid_stream());
        }
        let mut remaining = wire_chunk;
        let mut output = Vec::new();
        loop {
            while !self.buffer.windows(2).any(|w| w == b"\r\n") && !remaining.is_empty() {
                self.buffer.push(remaining[0]);
                remaining = &remaining[1..];
                if self.buffer.len() > 1026 {
                    return Err(invalid_stream());
                }
            }
            let Some(line_end) = self.buffer.windows(2).position(|w| w == b"\r\n") else {
                break;
            };
            if line_end > 1024 {
                return Err(invalid_stream());
            }
            let line =
                std::str::from_utf8(&self.buffer[..line_end]).map_err(|_| invalid_stream())?;
            let (length, signature) = line
                .split_once(";chunk-signature=")
                .ok_or_else(invalid_stream)?;
            if length.is_empty()
                || !length.bytes().all(|b| b.is_ascii_hexdigit())
                || signature.len() != 64
            {
                return Err(invalid_stream());
            }
            let too_large = || S3Error {
                status: 400,
                code: "InvalidRequest".into(),
                message: "streaming chunk exceeds size limit".into(),
                resource: None,
                request_id: None,
            };
            let length = usize::from_str_radix(length, 16).map_err(|_| too_large())?;
            if length > MAX_STREAMING_CHUNK_BYTES {
                return Err(too_large());
            }
            let signature = signature.to_string();
            let length64 = u64::try_from(length).map_err(|_| invalid_stream())?;
            let total = self
                .decoded_len
                .checked_add(length64)
                .filter(|n| *n <= self.expected_decoded_len)
                .ok_or_else(invalid_stream)?;
            let data_start = line_end + 2;
            let frame_end = data_start
                .checked_add(length)
                .and_then(|v| v.checked_add(2))
                .ok_or_else(invalid_stream)?;
            let take = remaining.len().min(frame_end - self.buffer.len());
            self.buffer.extend_from_slice(&remaining[..take]);
            remaining = &remaining[take..];
            if self.buffer.len() < frame_end {
                break;
            }
            if &self.buffer[frame_end - 2..frame_end] != b"\r\n" {
                return Err(invalid_stream());
            }
            let day = self.signing_date.get(..8).ok_or_else(invalid_stream)?;
            let scope = format!("{day}/{}/s3/aws4_request", self.region);
            let input = format!(
                "AWS4-HMAC-SHA256-PAYLOAD\n{}\n{scope}\n{}\n{}\n{}",
                self.signing_date,
                self.previous,
                digest(b""),
                digest(&self.buffer[data_start..frame_end - 2])
            );
            let expected = hmac(
                &signing_key(&self.secret, day, &self.region).map_err(|_| invalid_stream())?,
                input.as_bytes(),
            )
            .map_err(|_| invalid_stream())?;
            let given = hex::decode(&signature).map_err(|_| invalid_stream())?;
            if given.len() != expected.len() || !bool::from(given.ct_eq(&expected)) {
                return Err(invalid_stream());
            }
            self.previous = signature;
            self.decoded_len = total;
            output.extend_from_slice(&self.buffer[data_start..frame_end - 2]);
            self.buffer.drain(..frame_end);
            if length == 0 {
                if self.decoded_len != self.expected_decoded_len
                    || !self.buffer.is_empty()
                    || !remaining.is_empty()
                {
                    return Err(invalid_stream());
                }
                self.finished = true;
                break;
            }
            if remaining.is_empty() {
                break;
            }
        }
        Ok(output)
    }
    pub fn finish(self) -> Result<(), S3Error> {
        if self.finished && self.buffer.is_empty() && self.decoded_len == self.expected_decoded_len
        {
            Ok(())
        } else {
            Err(signature_error("SignatureDoesNotMatch"))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{canonical_request, digest, hmac};
    use crate::types::HttpRequestHead;

    #[test]
    fn aws_get_object_canonical_request_and_string_to_sign() {
        // AWS S3 Signature Version 4 GET Object example.
        let payload = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
        let head = HttpRequestHead {
            method: http::Method::GET,
            uri: "https://examplebucket.s3.amazonaws.com/test.txt".into(),
            headers: vec![
                ("host".into(), "examplebucket.s3.amazonaws.com".into()),
                ("range".into(), "bytes=0-9".into()),
                ("x-amz-content-sha256".into(), payload.into()),
                ("x-amz-date".into(), "20130524T000000Z".into()),
            ],
        };
        let names = ["host", "range", "x-amz-content-sha256", "x-amz-date"].map(String::from);
        let canonical = canonical_request(&head, &names, payload, false).unwrap();
        let expected = format!(
            "GET\n/test.txt\n\nhost:examplebucket.s3.amazonaws.com\nrange:bytes=0-9\nx-amz-content-sha256:{payload}\nx-amz-date:20130524T000000Z\n\nhost;range;x-amz-content-sha256;x-amz-date\n{payload}"
        );
        assert_eq!(canonical, expected);
        let string_to_sign = format!(
            "AWS4-HMAC-SHA256\n20130524T000000Z\n20130524/us-east-1/s3/aws4_request\n{}",
            digest(canonical.as_bytes())
        );
        assert_eq!(
            string_to_sign,
            "AWS4-HMAC-SHA256\n20130524T000000Z\n20130524/us-east-1/s3/aws4_request\n7344ae5b7ee6c3e7e6b0fe0640412a37625d1fbfff95c48bbb2dc43964946972"
        );
    }

    #[test]
    fn aws_suite_utf8_and_session_token_vectors() {
        // awslabs/aws-c-auth tests/aws-signing-test-suite/v4 fixtures.
        let payload = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
        let token = "6e86291e8372ff2a2260956d9b8aae1d763fbf315fa00fa31553b73ebf194267";
        for (path, token_value, canonical_hash, signature) in [
            (
                "/%E1%88%B4",
                None,
                "2a0a97d02205e45ce2e994789806b19270cfbbb0921b278ccf58f5249ac42102",
                "8318018e0b0f223aa2bbf98705b62bb787dc9c0e678f255a891fd03141be5d85",
            ),
            (
                "/",
                Some(token),
                "067b36aa60031588cea4a4cde1f21215227a047690c72247f1d70b32fbbfad2b",
                "07ec1639c89043aa0e3e2de82b96708f198cceab042d4a97044c66dd9f74e7f8",
            ),
        ] {
            let mut headers = vec![
                ("host".into(), "example.amazonaws.com".into()),
                ("x-amz-date".into(), "20150830T123600Z".into()),
            ];
            let mut names = vec!["host".to_string(), "x-amz-date".to_string()];
            let (extra_header, extra_name) = if let Some(value) = token_value {
                headers.push(("x-amz-security-token".into(), value.into()));
                names.push("x-amz-security-token".into());
                (
                    format!("x-amz-security-token:{value}\n"),
                    ";x-amz-security-token",
                )
            } else {
                (String::new(), "")
            };
            let head = HttpRequestHead {
                method: http::Method::GET,
                uri: format!("https://example.amazonaws.com{path}"),
                headers,
            };
            let canonical = canonical_request(&head, &names, payload, false).unwrap();
            assert_eq!(
                canonical,
                format!(
                    "GET\n{path}\n\nhost:example.amazonaws.com\nx-amz-date:20150830T123600Z\n{extra_header}\nhost;x-amz-date{extra_name}\n{payload}"
                )
            );
            let string_to_sign = format!(
                "AWS4-HMAC-SHA256\n20150830T123600Z\n20150830/us-east-1/service/aws4_request\n{}",
                digest(canonical.as_bytes())
            );
            assert_eq!(
                string_to_sign,
                format!(
                    "AWS4-HMAC-SHA256\n20150830T123600Z\n20150830/us-east-1/service/aws4_request\n{canonical_hash}"
                )
            );
            let date = hmac(b"AWS4wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY", b"20150830").unwrap();
            let region = hmac(&date, b"us-east-1").unwrap();
            let service = hmac(&region, b"service").unwrap();
            let signing_key = hmac(&service, b"aws4_request").unwrap();
            assert_eq!(
                hex::encode(hmac(&signing_key, string_to_sign.as_bytes()).unwrap()),
                signature
            );
        }
    }
}
