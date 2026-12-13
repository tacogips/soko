//! S3 operations, signing and local capability checks.
use crate::transport::{
    AsyncTransport, ClientError, HyperTransport, TransportRequest, TransportResponse,
};
use bytes::Bytes;
use http::Method;
use http_body_util::BodyExt;
use sha2::{Digest, Sha256};
use soko_s3_core::{
    auth::check_client_guardrail,
    protocol::{GetObjectMeta, S3Protocol},
    sigv4::{self, PayloadHashMode},
    types::{
        AddressingMode, BucketName, Capabilities, Credentials, EndpointConfig, HttpRequestHead,
        ObjectKey, RetryClass, S3Op, Timestamp, classify_retry,
    },
    xml::{parse_error_xml, parse_head_error},
};
use std::{
    sync::Arc,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

#[derive(Debug, Clone, Default)]
pub struct GetObjectStreamOptions {
    pub range: Option<soko_s3_core::range::RangeSpec>,
    pub if_match: Option<String>,
    pub if_none_match: Option<String>,
}

/// Optional request headers for [`SokoClient::put_object_with_options`].
#[derive(Debug, Clone, Default)]
pub struct PutObjectOptions {
    /// Sent as the `Content-Type` request header when set.
    pub content_type: Option<String>,
    /// Sent as the `If-Match` request header when set.
    pub if_match: Option<String>,
    /// Sent as the `If-None-Match` request header when set.
    pub if_none_match: Option<String>,
}

/// Result of a successful object upload.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PutObjectOutput {
    /// `ETag` reported by the server for the stored object, when present and well formed.
    pub etag: Option<soko_s3_core::types::ETag>,
}

#[derive(Debug, Clone, Default)]
pub struct ListObjectsV2Input {
    pub prefix: Option<String>,
    pub delimiter: Option<String>,
    pub max_keys: Option<u32>,
    pub continuation_token: Option<String>,
    pub start_after: Option<String>,
}

pub struct SokoClientBuilder {
    endpoint: EndpointConfig,
    credentials: Option<Credentials>,
    caps: Capabilities,
    concurrency: usize,
    max_retries: u32,
    transport: Option<Arc<dyn AsyncTransport>>,
    ca_cert_pem: Option<Vec<u8>>,
    connect_timeout: Duration,
    request_timeout: Duration,
    body_idle_timeout: Option<Duration>,
    clock: Arc<dyn Fn() -> Timestamp + Send + Sync>,
}
impl SokoClientBuilder {
    pub fn new(endpoint: EndpointConfig) -> Self {
        Self {
            endpoint,
            credentials: None,
            caps: Capabilities {
                can_read: true,
                can_write: true,
                can_delete: true,
                can_list: true,
                can_admin: true,
            },
            concurrency: 8,
            max_retries: 3,
            transport: None,
            ca_cert_pem: None,
            connect_timeout: Duration::from_secs(10),
            request_timeout: Duration::from_secs(60),
            body_idle_timeout: None,
            clock: Arc::new(|| {
                Timestamp(
                    SystemTime::now()
                        .duration_since(UNIX_EPOCH)
                        .unwrap_or_default()
                        .as_secs()
                        .try_into()
                        .unwrap_or(i64::MAX),
                )
            }),
        }
    }
    #[must_use]
    pub fn credentials(mut self, creds: Credentials) -> Self {
        self.credentials = Some(creds);
        self
    }
    #[must_use]
    pub fn capabilities(mut self, caps: Capabilities) -> Self {
        self.caps = caps;
        self
    }
    #[must_use]
    pub fn read_only(mut self) -> Self {
        self.caps = Capabilities {
            can_read: true,
            ..Capabilities::default()
        };
        self
    }
    /// Configure read and list capabilities without write permissions.
    #[must_use]
    pub fn read_and_list(mut self) -> Self {
        self.caps = Capabilities {
            can_read: true,
            can_list: true,
            ..Capabilities::default()
        };
        self
    }
    #[must_use]
    pub fn concurrency(mut self, n: usize) -> Self {
        self.concurrency = n.clamp(1, 64);
        self
    }
    #[must_use]
    pub fn max_retries(mut self, n: u32) -> Self {
        self.max_retries = n;
        self
    }
    #[must_use]
    pub fn transport(mut self, transport: Arc<dyn AsyncTransport>) -> Self {
        self.transport = Some(transport);
        self
    }
    #[must_use]
    pub fn ca_cert_pem(mut self, pem: Vec<u8>) -> Self {
        self.ca_cert_pem = Some(pem);
        self
    }
    #[must_use]
    pub fn connect_timeout(mut self, timeout: Duration) -> Self {
        self.connect_timeout = timeout;
        self
    }
    #[must_use]
    pub fn request_timeout(mut self, timeout: Duration) -> Self {
        self.request_timeout = timeout;
        self
    }
    /// Maximum silence between two response-body frames before the read fails with a
    /// transport timeout. Defaults to the request timeout; it restarts on every frame, so
    /// large downloads that keep making progress are never cut off.
    #[must_use]
    pub fn body_idle_timeout(mut self, timeout: Duration) -> Self {
        self.body_idle_timeout = Some(timeout);
        self
    }
    pub fn ca_cert_path(self, path: impl AsRef<std::path::Path>) -> Result<Self, ClientError> {
        Ok(self.ca_cert_pem(std::fs::read(path)?))
    }
    #[must_use]
    pub fn clock(mut self, clock: Arc<dyn Fn() -> Timestamp + Send + Sync>) -> Self {
        self.clock = clock;
        self
    }
    pub fn build(self) -> Result<SokoClient, ClientError> {
        let uri: http::Uri = self
            .endpoint
            .endpoint_url
            .parse()
            .map_err(|e: http::uri::InvalidUri| ClientError::InvalidUri(e.to_string()))?;
        if self.endpoint.validate().is_err() || uri.authority().is_none() || uri.query().is_some() {
            return Err(ClientError::InvalidUri(
                "expected HTTP or HTTPS endpoint without query".into(),
            ));
        }
        let transport = match self.transport {
            Some(transport) => transport,
            None => {
                let transport = HyperTransport::with_timeouts(
                    self.concurrency,
                    self.ca_cert_pem.as_deref(),
                    self.connect_timeout,
                    self.request_timeout,
                )?;
                Arc::new(match self.body_idle_timeout {
                    Some(idle) => transport.with_body_idle_timeout(idle),
                    None => transport,
                })
            }
        };
        Ok(SokoClient {
            endpoint: self.endpoint,
            credentials: self.credentials,
            caps: self.caps,
            concurrency: self.concurrency,
            max_retries: self.max_retries,
            transport,
            clock: self.clock,
        })
    }
}
#[derive(Clone)]
pub struct SokoClient {
    pub(crate) endpoint: EndpointConfig,
    pub(crate) credentials: Option<Credentials>,
    pub(crate) caps: Capabilities,
    pub(crate) concurrency: usize,
    pub(crate) max_retries: u32,
    pub(crate) transport: Arc<dyn AsyncTransport>,
    pub(crate) clock: Arc<dyn Fn() -> Timestamp + Send + Sync>,
}
impl SokoClient {
    #[allow(clippy::too_many_arguments)]
    pub(crate) async fn request(
        &self,
        op: S3Op,
        method: Method,
        bucket: Option<&BucketName>,
        key: Option<&ObjectKey>,
        query: &str,
        headers: Vec<(String, String)>,
        body: Bytes,
    ) -> Result<TransportResponse, ClientError> {
        if !check_client_guardrail(self.caps, op) {
            return Err(ClientError::CapabilityDenied(op));
        }
        let endpoint: http::Uri = self
            .endpoint
            .endpoint_url
            .parse()
            .map_err(|e: http::uri::InvalidUri| ClientError::InvalidUri(e.to_string()))?;
        let authority = endpoint
            .authority()
            .ok_or_else(|| ClientError::InvalidUri("missing authority".into()))?
            .as_str();
        let host = match (self.endpoint.addressing, bucket) {
            (AddressingMode::VirtualHost, Some(bucket)) => format!("{bucket}.{authority}"),
            _ => authority.to_string(),
        };
        let mut path = endpoint.path().trim_end_matches('/').to_string();
        if self.endpoint.addressing == AddressingMode::PathStyle
            && let Some(bucket) = bucket
        {
            path.push('/');
            path.push_str(bucket.as_str());
        }
        if let Some(key) = key {
            path.push('/');
            path.push_str(&percent_encode(key.as_str().as_bytes(), true));
        }
        if path.is_empty() {
            path.push('/');
        }
        if !query.is_empty() {
            path.push('?');
            path.push_str(query);
        }
        let scheme = endpoint.scheme_str().unwrap_or("http");
        let uri = format!("{scheme}://{host}{path}");
        let mut attempt = 0;
        loop {
            let mut head = HttpRequestHead {
                method: method.clone(),
                uri: uri.clone(),
                headers: headers.clone(),
            };
            head.headers.push(("host".into(), host.clone()));
            if let Some(creds) = &self.credentials {
                let hash = hex::encode(Sha256::digest(&body));
                sigv4::sign_request(
                    &mut head,
                    creds,
                    &self.endpoint.region,
                    &PayloadHashMode::ExactSha256(hash),
                    (self.clock)(),
                )?;
            }
            let response = self
                .transport
                .send(TransportRequest {
                    head,
                    body: body.clone(),
                })
                .await;
            match response {
                Ok(response) if (200..300).contains(&response.head.status) => return Ok(response),
                Ok(response) if response.head.status == 304 => {
                    return Err(ClientError::NotModified304);
                }
                Ok(response) => {
                    let status = response.head.status;
                    let head = response.head.clone();
                    let mut stream = response.body;
                    let mut body = Vec::new();
                    let mut body_error = None;
                    while let Some(frame) = stream.frame().await {
                        match frame {
                            Ok(frame) => {
                                if let Ok(data) = frame.into_data() {
                                    if body.len().saturating_add(data.len()) > 1_048_576 {
                                        body_error = Some(ClientError::Transport(
                                            "error response too large".into(),
                                        ));
                                        break;
                                    }
                                    body.extend_from_slice(&data);
                                }
                            }
                            Err(error) => {
                                body_error = Some(error);
                                break;
                            }
                        }
                    }
                    if let Some(error) = body_error {
                        if attempt >= self.max_retries
                            || matches!(error, ClientError::TlsValidation(_))
                        {
                            return Err(error);
                        }
                        attempt += 1;
                        continue;
                    }
                    let error = if method == Method::HEAD {
                        parse_head_error(
                            &head,
                            bucket.map(BucketName::as_str),
                            key.map(ObjectKey::as_str),
                        )
                    } else {
                        parse_error_xml(status, std::str::from_utf8(&body).unwrap_or(""))
                            .unwrap_or_else(|_| {
                                parse_head_error(
                                    &head,
                                    bucket.map(BucketName::as_str),
                                    key.map(ObjectKey::as_str),
                                )
                            })
                    };
                    if attempt >= self.max_retries
                        || classify_retry(status, Some(&error.code)) != RetryClass::Retryable
                    {
                        return Err(ClientError::S3(error));
                    }
                }
                Err(error) => {
                    if attempt >= self.max_retries || matches!(error, ClientError::TlsValidation(_))
                    {
                        return Err(error);
                    }
                }
            }
            tokio::time::sleep(Duration::from_millis(
                50u64.saturating_mul(1u64 << attempt.min(6)),
            ))
            .await;
            attempt += 1;
        }
    }
    pub async fn head_object(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
    ) -> Result<GetObjectMeta, ClientError> {
        let response = self
            .request(
                S3Op::HeadObject,
                Method::HEAD,
                Some(bucket),
                Some(key),
                "",
                vec![],
                Bytes::new(),
            )
            .await?;
        let (head, _) = response.bytes().await?;
        S3Protocol::new(self.endpoint.clone(), None)
            .parse_head_response(&head)
            .map_err(ClientError::S3)
    }
    pub async fn get_object_stream(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
    ) -> Result<TransportResponse, ClientError> {
        Ok(self
            .get_object_stream_with_options(bucket, key, &GetObjectStreamOptions::default())
            .await?
            .1)
    }
    pub async fn get_object_stream_with_options(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
        options: &GetObjectStreamOptions,
    ) -> Result<(soko_s3_core::types::HttpResponseHead, TransportResponse), ClientError> {
        use soko_s3_core::range::RangeSpec;
        let mut headers = Vec::new();
        if let Some(range) = options.range {
            let value = match range {
                RangeSpec::Closed { first, last } => format!("bytes={first}-{last}"),
                RangeSpec::FromStart { first } => format!("bytes={first}-"),
                RangeSpec::Suffix { count } => format!("bytes=-{count}"),
            };
            headers.push(("range".into(), value));
        }
        if let Some(value) = &options.if_match {
            headers.push(("if-match".into(), value.clone()));
        }
        if let Some(value) = &options.if_none_match {
            headers.push(("if-none-match".into(), value.clone()));
        }
        let response = self
            .request(
                S3Op::GetObject,
                Method::GET,
                Some(bucket),
                Some(key),
                "",
                headers,
                Bytes::new(),
            )
            .await?;
        Ok((response.head.clone(), response))
    }
    pub async fn get_object(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
    ) -> Result<Bytes, ClientError> {
        Ok(self.get_object_with_meta(bucket, key).await?.1)
    }
    /// Fetches a whole object together with the metadata parsed from its response headers
    /// (`ETag`, `Last-Modified`, `Content-Type`, `Content-Length`).
    pub async fn get_object_with_meta(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
    ) -> Result<(GetObjectMeta, Bytes), ClientError> {
        let (head, body) = self.get_object_stream(bucket, key).await?.bytes().await?;
        let meta = S3Protocol::new(self.endpoint.clone(), None)
            .parse_get_head(&head)
            .map_err(ClientError::S3)?;
        Ok((meta, body))
    }
    pub async fn put_object(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
        body: Bytes,
    ) -> Result<(), ClientError> {
        self.put_object_with_options(bucket, key, body, &PutObjectOptions::default())
            .await
            .map(|_| ())
    }
    /// Uploads `body` with optional `Content-Type` / conditional headers and returns the
    /// server-reported `ETag`.
    pub async fn put_object_with_options(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
        body: Bytes,
        options: &PutObjectOptions,
    ) -> Result<PutObjectOutput, ClientError> {
        let mut headers = Vec::new();
        for (name, value) in [
            ("content-type", &options.content_type),
            ("if-match", &options.if_match),
            ("if-none-match", &options.if_none_match),
        ] {
            if let Some(value) = value {
                headers.push((name.to_owned(), value.clone()));
            }
        }
        let (head, _) = self
            .request(
                S3Op::PutObject,
                Method::PUT,
                Some(bucket),
                Some(key),
                "",
                headers,
                body,
            )
            .await?
            .bytes()
            .await?;
        Ok(PutObjectOutput {
            etag: etag_from_head(&head),
        })
    }
    pub async fn delete_object(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
    ) -> Result<(), ClientError> {
        self.request(
            S3Op::DeleteObject,
            Method::DELETE,
            Some(bucket),
            Some(key),
            "",
            vec![],
            Bytes::new(),
        )
        .await?
        .bytes()
        .await?;
        Ok(())
    }
    pub async fn head_bucket(&self, bucket: &BucketName) -> Result<(), ClientError> {
        self.request(
            S3Op::HeadBucket,
            Method::HEAD,
            Some(bucket),
            None,
            "",
            vec![],
            Bytes::new(),
        )
        .await?
        .bytes()
        .await?;
        Ok(())
    }
    pub async fn create_bucket(&self, bucket: &BucketName) -> Result<(), ClientError> {
        self.request(
            S3Op::CreateBucket,
            Method::PUT,
            Some(bucket),
            None,
            "",
            vec![],
            Bytes::new(),
        )
        .await?
        .bytes()
        .await?;
        Ok(())
    }
    pub async fn delete_bucket(&self, bucket: &BucketName) -> Result<(), ClientError> {
        self.request(
            S3Op::DeleteBucket,
            Method::DELETE,
            Some(bucket),
            None,
            "",
            vec![],
            Bytes::new(),
        )
        .await?
        .bytes()
        .await?;
        Ok(())
    }
    pub async fn list_buckets(&self) -> Result<Bytes, ClientError> {
        Ok(self
            .request(
                S3Op::ListBuckets,
                Method::GET,
                None,
                None,
                "",
                vec![],
                Bytes::new(),
            )
            .await?
            .bytes()
            .await?
            .1)
    }
    pub async fn list_objects_v2(
        &self,
        bucket: &BucketName,
        prefix: &str,
    ) -> Result<Bytes, ClientError> {
        let q = format!(
            "list-type=2&prefix={}",
            percent_encode(prefix.as_bytes(), false)
        );
        Ok(self
            .request(
                S3Op::ListObjects,
                Method::GET,
                Some(bucket),
                None,
                &q,
                vec![],
                Bytes::new(),
            )
            .await?
            .bytes()
            .await?
            .1)
    }
    pub async fn list_objects_v2_page(
        &self,
        bucket: &BucketName,
        input: &ListObjectsV2Input,
    ) -> Result<soko_s3_core::xml::ListObjectsV2Result, ClientError> {
        let mut query = String::from("list-type=2");
        for (name, value) in [
            ("prefix", input.prefix.as_deref()),
            ("delimiter", input.delimiter.as_deref()),
            ("continuation-token", input.continuation_token.as_deref()),
            ("start-after", input.start_after.as_deref()),
        ] {
            if let Some(value) = value {
                query.push('&');
                query.push_str(name);
                query.push('=');
                query.push_str(&percent_encode(value.as_bytes(), false));
            }
        }
        if let Some(max) = input.max_keys {
            query.push_str(&format!("&max-keys={max}"));
        }
        let (_, body) = self
            .request(
                S3Op::ListObjects,
                Method::GET,
                Some(bucket),
                None,
                &query,
                vec![],
                Bytes::new(),
            )
            .await?
            .bytes()
            .await?;
        let xml = std::str::from_utf8(&body).map_err(|e| ClientError::Transport(e.to_string()))?;
        Ok(soko_s3_core::xml::parse_list_objects_v2_xml(xml)?)
    }
    pub async fn delete_objects(
        &self,
        bucket: &BucketName,
        keys: Vec<String>,
    ) -> Result<Bytes, ClientError> {
        use base64::Engine;
        use md5::Md5;
        let xml = soko_s3_core::xml::encode_delete_objects_request_xml(
            &soko_s3_core::xml::DeleteObjectsRequest { keys, quiet: false },
        )?;
        let body = Bytes::from(xml);
        let md5 = base64::engine::general_purpose::STANDARD.encode(Md5::digest(&body));
        Ok(self
            .request(
                S3Op::DeleteObject,
                Method::POST,
                Some(bucket),
                None,
                "delete",
                vec![("content-md5".into(), md5)],
                body,
            )
            .await?
            .bytes()
            .await?
            .1)
    }
    pub async fn copy_object(
        &self,
        src_bucket: &BucketName,
        src_key: &ObjectKey,
        dst_bucket: &BucketName,
        dst_key: &ObjectKey,
    ) -> Result<Bytes, ClientError> {
        if !check_client_guardrail(self.caps, S3Op::GetObject) {
            return Err(ClientError::CapabilityDenied(S3Op::GetObject));
        }
        let source = format!(
            "/{}/{}",
            src_bucket,
            percent_encode(src_key.as_str().as_bytes(), true)
        );
        Ok(self
            .request(
                S3Op::CopyObject,
                Method::PUT,
                Some(dst_bucket),
                Some(dst_key),
                "",
                vec![("x-amz-copy-source".into(), source)],
                Bytes::new(),
            )
            .await?
            .bytes()
            .await?
            .1)
    }
    pub fn presign_url(
        &self,
        method: Method,
        bucket: &BucketName,
        key: &ObjectKey,
        expires: u64,
    ) -> Result<String, ClientError> {
        let op = match method {
            Method::GET => S3Op::GetObject,
            Method::HEAD => S3Op::HeadObject,
            Method::PUT => S3Op::PutObject,
            Method::DELETE => S3Op::DeleteObject,
            _ => return Err(ClientError::InvalidUri("unsupported method".into())),
        };
        if !check_client_guardrail(self.caps, op) {
            return Err(ClientError::CapabilityDenied(op));
        }
        let creds = self
            .credentials
            .as_ref()
            .ok_or_else(|| ClientError::InvalidUri("credentials required".into()))?;
        Ok(sigv4::presign_url(
            &self.endpoint,
            creds,
            method,
            bucket,
            key,
            expires,
            (self.clock)(),
        )?)
    }
}

/// Read-only facade exposing no write methods.
#[derive(Clone)]
pub struct ReadOnlyClient(pub(crate) SokoClient);
impl ReadOnlyClient {
    pub fn new(client: SokoClient) -> Self {
        Self(client)
    }
    pub async fn head_bucket(&self, bucket: &BucketName) -> Result<(), ClientError> {
        self.0.head_bucket(bucket).await
    }
    pub async fn head_object(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
    ) -> Result<GetObjectMeta, ClientError> {
        self.0.head_object(bucket, key).await
    }
    pub async fn get_object(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
    ) -> Result<Bytes, ClientError> {
        self.0.get_object(bucket, key).await
    }
    pub async fn get_object_with_meta(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
    ) -> Result<(GetObjectMeta, Bytes), ClientError> {
        self.0.get_object_with_meta(bucket, key).await
    }
    pub async fn get_object_stream(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
    ) -> Result<TransportResponse, ClientError> {
        self.0.get_object_stream(bucket, key).await
    }
    pub async fn get_object_stream_with_options(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
        options: &GetObjectStreamOptions,
    ) -> Result<(soko_s3_core::types::HttpResponseHead, TransportResponse), ClientError> {
        self.0
            .get_object_stream_with_options(bucket, key, options)
            .await
    }
    pub async fn download_file(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
        dest: &std::path::Path,
        options: &crate::download::DownloadOptions,
    ) -> Result<crate::download::DownloadOutcome, ClientError> {
        self.0.download_file(bucket, key, dest, options).await
    }
    pub async fn download_file_with_meta(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
        dest: &std::path::Path,
        options: &crate::download::DownloadOptions,
    ) -> Result<(crate::download::DownloadOutcome, GetObjectMeta), ClientError> {
        self.0
            .download_file_with_meta(bucket, key, dest, options)
            .await
    }
    pub async fn open_reader(
        &self,
        bucket: BucketName,
        key: ObjectKey,
        config: soko_s3_core::range_plan::CoalesceConfig,
    ) -> Result<crate::reader::AsyncObjectReader, ClientError> {
        crate::reader::AsyncObjectReader::open(self.0.clone(), bucket, key, config).await
    }
    pub(crate) async fn request_read(
        &self,
        op: S3Op,
        bucket: &BucketName,
        key: &ObjectKey,
        headers: Vec<(String, String)>,
    ) -> Result<TransportResponse, ClientError> {
        let method = match op {
            S3Op::GetObject => Method::GET,
            S3Op::HeadObject => Method::HEAD,
            _ => return Err(ClientError::CapabilityDenied(op)),
        };
        self.0
            .request(
                op,
                method,
                Some(bucket),
                Some(key),
                "",
                headers,
                Bytes::new(),
            )
            .await
    }
    pub(crate) fn cached_client(
        &self,
        path: std::path::PathBuf,
        scope: String,
    ) -> crate::cache::CachedClient {
        crate::cache::CachedClient::new(self.0.clone(), path, scope)
    }
    pub async fn list_buckets(&self) -> Result<Bytes, ClientError> {
        self.0.list_buckets().await
    }
    pub async fn list_objects_v2(
        &self,
        bucket: &BucketName,
        prefix: &str,
    ) -> Result<Bytes, ClientError> {
        self.0.list_objects_v2(bucket, prefix).await
    }
    pub async fn list_objects_v2_page(
        &self,
        bucket: &BucketName,
        input: &ListObjectsV2Input,
    ) -> Result<soko_s3_core::xml::ListObjectsV2Result, ClientError> {
        self.0.list_objects_v2_page(bucket, input).await
    }
    pub fn presign_head(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
        expires: u64,
    ) -> Result<String, ClientError> {
        self.0.presign_url(Method::HEAD, bucket, key, expires)
    }
    pub async fn run_bench_read(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
        config: &crate::bench::BenchConfig,
    ) -> Result<crate::bench::BenchReport, ClientError> {
        crate::bench::run_bench_read(&self.0, bucket, key, config).await
    }
    pub fn presign_get(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
        expires: u64,
    ) -> Result<String, ClientError> {
        self.0.presign_url(Method::GET, bucket, key, expires)
    }
}

/// Extracts the `ETag` response header, ignoring absent or malformed values.
pub(crate) fn etag_from_head(
    head: &soko_s3_core::types::HttpResponseHead,
) -> Option<soko_s3_core::types::ETag> {
    head.headers
        .iter()
        .find(|(name, _)| name.eq_ignore_ascii_case("etag"))
        .and_then(|(_, value)| soko_s3_core::types::ETag::parse(value).ok())
}

/// Encode a URI component using the SigV4 unreserved character set.
pub(crate) fn percent_encode(value: &[u8], preserve_slash: bool) -> String {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let mut result = String::with_capacity(value.len());
    for &byte in value {
        if byte.is_ascii_alphanumeric()
            || matches!(byte, b'-' | b'_' | b'.' | b'~')
            || (preserve_slash && byte == b'/')
        {
            result.push(char::from(byte));
        } else {
            result.push('%');
            result.push(char::from(HEX[usize::from(byte >> 4)]));
            result.push(char::from(HEX[usize::from(byte & 15)]));
        }
    }
    result
}
