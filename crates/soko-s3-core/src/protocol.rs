//! Thin runtime-neutral client protocol facade.
use crate::{
    range_plan::{ChunkExpectation, validate_range_chunk},
    sigv4::{self, PayloadHashMode},
    types::{
        AddressingMode, BucketName, CoreError, Credentials, ETag, EndpointConfig, HttpRequestHead,
        HttpResponseHead, ObjectKey, S3Error, Timestamp,
    },
    xml::parse_head_error,
};
use sha2::{Digest, Sha256};
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GetObjectInput {
    pub bucket: BucketName,
    pub key: ObjectKey,
    pub range: Option<(u64, u64)>,
    pub if_match: Option<ETag>,
    pub if_none_match: Option<ETag>,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GetObjectMeta {
    pub status: u16,
    pub content_length: Option<u64>,
    pub etag: Option<ETag>,
    pub last_modified: Option<Timestamp>,
    /// Value of the `Content-Type` response header, when present.
    pub content_type: Option<String>,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PresignInput {
    pub method: http::Method,
    pub bucket: BucketName,
    pub key: ObjectKey,
    pub expires_secs: u64,
}
#[derive(Debug, Clone)]
pub struct S3Protocol {
    endpoint: EndpointConfig,
    credentials: Option<Credentials>,
}
impl S3Protocol {
    #[must_use]
    pub fn new(endpoint: EndpointConfig, credentials: Option<Credentials>) -> Self {
        Self {
            endpoint,
            credentials,
        }
    }
    fn build_head(
        &self,
        method: http::Method,
        req: &GetObjectInput,
        now: Timestamp,
    ) -> Result<HttpRequestHead, CoreError> {
        self.endpoint.validate()?;
        let endpoint: http::Uri = self
            .endpoint
            .endpoint_url
            .parse()
            .map_err(|_| CoreError::InvalidValue("invalid endpoint".into()))?;
        let scheme = endpoint
            .scheme_str()
            .ok_or_else(|| CoreError::InvalidValue("missing endpoint scheme".into()))?;
        let authority = endpoint
            .authority()
            .ok_or_else(|| CoreError::InvalidValue("missing endpoint authority".into()))?
            .as_str();
        if endpoint.query().is_some() {
            return Err(CoreError::InvalidValue(
                "endpoint query not supported".into(),
            ));
        }
        let host = match self.endpoint.addressing {
            AddressingMode::PathStyle => authority.to_string(),
            AddressingMode::VirtualHost => format!("{}.{}", req.bucket, authority),
        };
        let base = endpoint.path().trim_end_matches('/');
        let path = match self.endpoint.addressing {
            AddressingMode::PathStyle => format!(
                "{base}/{}/{}",
                req.bucket,
                sigv4::percent_encode(req.key.as_str().as_bytes(), true)
            ),
            AddressingMode::VirtualHost => format!(
                "{base}/{}",
                sigv4::percent_encode(req.key.as_str().as_bytes(), true)
            ),
        };
        let mut head = HttpRequestHead {
            method,
            uri: format!("{scheme}://{host}{path}"),
            headers: vec![("host".into(), host)],
        };
        if let Some((first, last)) = req.range {
            if first > last {
                return Err(CoreError::InvalidValue("inverted range".into()));
            }
            head.headers
                .push(("range".into(), format!("bytes={first}-{last}")));
        }
        if let Some(tag) = &req.if_match {
            head.headers.push(("if-match".into(), tag.to_string()));
        }
        if let Some(tag) = &req.if_none_match {
            head.headers.push(("if-none-match".into(), tag.to_string()));
        }
        if let Some(creds) = &self.credentials {
            let hash = hex::encode(Sha256::digest(b""));
            sigv4::sign_request(
                &mut head,
                creds,
                &self.endpoint.region,
                &PayloadHashMode::ExactSha256(hash),
                now,
            )?;
        }
        Ok(head)
    }
    pub fn build_get_head(
        &self,
        req: &GetObjectInput,
        now: Timestamp,
    ) -> Result<HttpRequestHead, CoreError> {
        self.build_head(http::Method::GET, req, now)
    }
    pub fn build_head_head(
        &self,
        req: &GetObjectInput,
        now: Timestamp,
    ) -> Result<HttpRequestHead, CoreError> {
        self.build_head(http::Method::HEAD, req, now)
    }
    pub fn parse_get_head(&self, head: &HttpResponseHead) -> Result<GetObjectMeta, S3Error> {
        if !matches!(head.status, 200 | 206) {
            return Err(parse_head_error(head, None, None));
        }
        let get = |name: &str| {
            head.headers
                .iter()
                .find(|(key, _)| key.eq_ignore_ascii_case(name))
                .map(|(_, value)| value.as_str())
        };
        let error = || S3Error {
            status: head.status,
            code: "InvalidResponse".into(),
            message: "invalid object headers".into(),
            resource: None,
            request_id: None,
        };
        for name in ["content-length", "etag", "last-modified"] {
            if head
                .headers
                .iter()
                .filter(|(key, _)| key.eq_ignore_ascii_case(name))
                .count()
                > 1
            {
                return Err(error());
            }
        }
        let content_length = get("content-length")
            .map(|value| value.parse().map_err(|_| error()))
            .transpose()?;
        let etag = get("etag")
            .map(|value| ETag::parse(value).map_err(|_| error()))
            .transpose()?;
        let last_modified = get("last-modified")
            .map(|value| Timestamp::parse_http_date(value).map_err(|_| error()))
            .transpose()?;
        Ok(GetObjectMeta {
            status: head.status,
            content_length,
            etag,
            last_modified,
            content_type: get("content-type").map(str::to_owned),
        })
    }
    pub fn parse_head_response(&self, head: &HttpResponseHead) -> Result<GetObjectMeta, S3Error> {
        self.parse_get_head(head)
    }
    pub fn validate_range_chunk(
        &self,
        head: &HttpResponseHead,
        expected: &ChunkExpectation,
        received_len: u64,
    ) -> Result<(), S3Error> {
        validate_range_chunk(head, expected, received_len)
    }
    pub fn build_presigned_url(
        &self,
        req: &PresignInput,
        now: Timestamp,
    ) -> Result<String, CoreError> {
        let creds = self
            .credentials
            .as_ref()
            .ok_or_else(|| CoreError::InvalidValue("credentials required".into()))?;
        sigv4::presign_url(
            &self.endpoint,
            creds,
            req.method.clone(),
            &req.bucket,
            &req.key,
            req.expires_secs,
            now,
        )
    }
}
