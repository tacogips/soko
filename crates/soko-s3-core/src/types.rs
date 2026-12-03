//! Runtime-neutral protocol types.
use md5::{Digest, Md5};
use std::{fmt, net::Ipv4Addr, str::FromStr};

#[derive(Debug, thiserror::Error)]
pub enum CoreError {
    #[error("invalid value: {0}")]
    InvalidValue(String),
}

#[must_use]
pub fn is_valid_xml_1_0_char(c: char) -> bool {
    matches!(c, '\u{9}' | '\u{a}' | '\u{d}' | '\u{20}'..='\u{d7ff}' | '\u{e000}'..='\u{fffd}' | '\u{10000}'..='\u{10ffff}')
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct BucketName(String);
impl BucketName {
    pub fn new(value: impl Into<String>) -> Result<Self, CoreError> {
        let value = value.into();
        let bytes = value.as_bytes();
        if !(3..=63).contains(&bytes.len())
            || !bytes[0].is_ascii_alphanumeric()
            || !bytes[bytes.len() - 1].is_ascii_alphanumeric()
            || value.contains("..")
            || value.contains("-.")
            || value.contains(".-")
            || value.parse::<Ipv4Addr>().is_ok()
            || !bytes
                .iter()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || *b == b'.' || *b == b'-')
        {
            return Err(CoreError::InvalidValue("invalid bucket name".into()));
        }
        Ok(Self(value))
    }
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }
}
impl FromStr for BucketName {
    type Err = CoreError;
    fn from_str(s: &str) -> Result<Self, Self::Err> {
        Self::new(s)
    }
}
impl fmt::Display for BucketName {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct ObjectKey(String);
impl ObjectKey {
    pub fn new(value: impl Into<String>) -> Result<Self, CoreError> {
        let value = value.into();
        if value.is_empty() || value.len() > 1024 || !value.chars().all(is_valid_xml_1_0_char) {
            return Err(CoreError::InvalidValue("invalid object key".into()));
        }
        Ok(Self(value))
    }
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }
}
impl FromStr for ObjectKey {
    type Err = CoreError;
    fn from_str(s: &str) -> Result<Self, Self::Err> {
        Self::new(s)
    }
}
impl fmt::Display for ObjectKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ETag {
    pub weak: bool,
    pub opaque_tag: String,
}
impl ETag {
    pub fn parse(value: &str) -> Result<Self, CoreError> {
        let (weak, rest) = value
            .strip_prefix("W/")
            .map_or((false, value), |v| (true, v));
        let tag = rest
            .strip_prefix('"')
            .and_then(|v| v.strip_suffix('"'))
            .ok_or_else(|| CoreError::InvalidValue("invalid ETag".into()))?;
        if tag.bytes().any(|b| b == b'"' || b < 0x21 || b == 0x7f) {
            return Err(CoreError::InvalidValue("invalid ETag".into()));
        }
        Ok(Self {
            weak,
            opaque_tag: tag.into(),
        })
    }
    #[must_use]
    pub fn strong_eq(&self, other: &Self) -> bool {
        !self.weak && !other.weak && self.opaque_tag == other.opaque_tag
    }
    #[must_use]
    pub fn weak_eq(&self, other: &Self) -> bool {
        self.opaque_tag == other.opaque_tag
    }
    pub fn from_md5_hex(value: &str) -> Result<Self, CoreError> {
        if value.len() != 32 || !value.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(CoreError::InvalidValue("invalid MD5".into()));
        }
        Ok(Self {
            weak: false,
            opaque_tag: value.to_ascii_lowercase(),
        })
    }
    pub fn from_multipart_parts(parts: &[String]) -> Result<Self, CoreError> {
        if parts.is_empty() {
            return Err(CoreError::InvalidValue("no multipart parts".into()));
        }
        let mut md5 = Md5::new();
        for part in parts {
            let tag = Self::from_md5_hex(part)?;
            md5.update(
                hex::decode(tag.opaque_tag)
                    .map_err(|_| CoreError::InvalidValue("invalid MD5".into()))?,
            );
        }
        Ok(Self {
            weak: false,
            opaque_tag: format!("{}-{}", hex::encode(md5.finalize()), parts.len()),
        })
    }
}
impl fmt::Display for ETag {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "{}\"{}\"",
            if self.weak { "W/" } else { "" },
            self.opaque_tag
        )
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub struct Timestamp(pub i64);
impl Timestamp {
    pub fn parse_iso8601(value: &str) -> Result<Self, CoreError> {
        Self::parse_with(value, "[year][month][day]T[hour][minute][second]Z")
    }
    pub fn format_iso8601(self) -> Result<String, CoreError> {
        self.format_with("[year][month][day]T[hour][minute][second]Z")
    }
    pub fn parse_http_date(value: &str) -> Result<Self, CoreError> {
        if let Ok(date) = Self::parse_imf_date(value) {
            return Ok(date);
        }
        let invalid = || CoreError::InvalidValue("invalid HTTP date".into());
        if let Some((weekday, rest)) = value.split_once(", ") {
            let short = match weekday {
                "Monday" => "Mon",
                "Tuesday" => "Tue",
                "Wednesday" => "Wed",
                "Thursday" => "Thu",
                "Friday" => "Fri",
                "Saturday" => "Sat",
                "Sunday" => "Sun",
                _ => return Err(invalid()),
            };
            let (date, clock) = rest.split_once(' ').ok_or_else(invalid)?;
            let parts: Vec<_> = date.split('-').collect();
            if parts.len() != 3
                || parts[0].len() != 2
                || parts[2].len() != 2
                || !parts[2].bytes().all(|b| b.is_ascii_digit())
            {
                return Err(invalid());
            }
            let year: i32 = parts[2].parse().map_err(|_| invalid())?;
            let current = time::OffsetDateTime::now_utc().year();
            let mut full = current.div_euclid(100) * 100 + year;
            if full > current + 50 {
                full -= 100;
            }
            return Self::parse_imf_date(&format!(
                "{short}, {} {} {full:04} {clock}",
                parts[0], parts[1]
            ));
        }
        let parts: Vec<_> = value.split_whitespace().collect();
        if parts.len() != 5 {
            return Err(invalid());
        }
        let day: u8 = parts[2].parse().map_err(|_| invalid())?;
        let date = Self::parse_imf_date(&format!(
            "{}, {day:02} {} {} {} GMT",
            parts[0], parts[1], parts[4], parts[3]
        ))?;
        let canonical = date.format_with("[weekday repr:short] [month repr:short] [day padding:space] [hour]:[minute]:[second] [year]")?;
        if canonical != value {
            return Err(invalid());
        }
        Ok(date)
    }
    fn parse_imf_date(value: &str) -> Result<Self, CoreError> {
        let date =
            time::OffsetDateTime::parse(value, &time::format_description::well_known::Rfc2822)
                .map_err(|_| CoreError::InvalidValue("invalid HTTP date".into()))?;
        let result = Self(date.unix_timestamp());
        if result.format_http_date()? != value {
            return Err(CoreError::InvalidValue("invalid HTTP date".into()));
        }
        Ok(result)
    }
    pub fn format_http_date(self) -> Result<String, CoreError> {
        self.format_with(
            "[weekday repr:short], [day] [month repr:short] [year] [hour]:[minute]:[second] GMT",
        )
    }
    fn parse_with(value: &str, format: &str) -> Result<Self, CoreError> {
        let format = time::format_description::parse_borrowed::<2>(format)
            .map_err(|_| CoreError::InvalidValue("invalid time format".into()))?;
        let date = time::PrimitiveDateTime::parse(value, &format)
            .map_err(|_| CoreError::InvalidValue("invalid timestamp".into()))?;
        Ok(Self(date.assume_utc().unix_timestamp()))
    }
    fn format_with(self, format: &str) -> Result<String, CoreError> {
        let format = time::format_description::parse_borrowed::<2>(format)
            .map_err(|_| CoreError::InvalidValue("invalid time format".into()))?;
        time::OffsetDateTime::from_unix_timestamp(self.0)
            .map_err(|_| CoreError::InvalidValue("invalid timestamp".into()))?
            .format(&format)
            .map_err(|_| CoreError::InvalidValue("invalid timestamp".into()))
    }
}
#[derive(Clone, PartialEq, Eq)]
pub struct Credentials {
    pub access_key_id: String,
    pub secret_access_key: String,
    pub session_token: Option<String>,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AddressingMode {
    PathStyle,
    VirtualHost,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EndpointConfig {
    pub endpoint_url: String,
    pub region: String,
    pub addressing: AddressingMode,
}
impl EndpointConfig {
    pub fn validate(&self) -> Result<(), CoreError> {
        let invalid = || CoreError::InvalidValue("invalid endpoint".into());
        let uri: http::Uri = self.endpoint_url.parse().map_err(|_| invalid())?;
        let scheme = uri.scheme_str().ok_or_else(invalid)?;
        if !scheme.eq_ignore_ascii_case("http") && !scheme.eq_ignore_ascii_case("https") {
            return Err(invalid());
        }
        let authority = uri.authority().ok_or_else(invalid)?.as_str();
        if authority.contains('@') || uri.query().is_some() {
            return Err(invalid());
        }
        crate::auth::parse_valid_host_header(authority).map_err(|_| invalid())?;
        Ok(())
    }
}
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Capabilities {
    pub can_read: bool,
    pub can_write: bool,
    pub can_delete: bool,
    pub can_list: bool,
    pub can_admin: bool,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BucketScope {
    All,
    AllowList(Vec<String>),
}
#[derive(Clone, PartialEq, Eq)]
pub struct KeyEntry {
    pub access_key_id: String,
    pub secret_access_key: String,
    pub caps: Capabilities,
    pub scope: BucketScope,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum S3Op {
    GetObject,
    HeadObject,
    HeadBucket,
    PutObject,
    CopyObject,
    MultipartUpload,
    DeleteObject,
    ListObjects,
    ListBuckets,
    CreateBucket,
    DeleteBucket,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HttpRequestHead {
    pub method: http::Method,
    pub uri: String,
    pub headers: Vec<(String, String)>,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HttpResponseHead {
    pub status: u16,
    pub headers: Vec<(String, String)>,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RetryClass {
    Retryable,
    NonRetryable,
    PreconditionChanged,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct S3Error {
    pub status: u16,
    pub code: String,
    pub message: String,
    pub resource: Option<String>,
    pub request_id: Option<String>,
}
#[must_use]
pub fn classify_retry(status: u16, code: Option<&str>) -> RetryClass {
    match status {
        412 => RetryClass::PreconditionChanged,
        408 | 429 | 500..=599 => RetryClass::Retryable,
        _ if matches!(
            code,
            Some(
                "InternalError"
                    | "SlowDown"
                    | "ServiceUnavailable"
                    | "RequestTimeout"
                    | "Throttling"
                    | "ThrottlingException"
            )
        ) =>
        {
            RetryClass::Retryable
        }
        _ => RetryClass::NonRetryable,
    }
}

impl fmt::Debug for Credentials {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Credentials")
            .field("access_key_id", &self.access_key_id)
            .field("secret_access_key", &"[REDACTED]")
            .field(
                "session_token",
                &self.session_token.as_ref().map(|_| "[REDACTED]"),
            )
            .finish()
    }
}
impl fmt::Debug for KeyEntry {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("KeyEntry")
            .field("access_key_id", &self.access_key_id)
            .field("secret_access_key", &"[REDACTED]")
            .field("caps", &self.caps)
            .field("scope", &self.scope)
            .finish()
    }
}
