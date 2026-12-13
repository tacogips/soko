//! Replayable, bounded multipart file uploads.
use crate::{ClientError, PutObjectOutput, SokoClient};
use bytes::Bytes;
use http::Method;
use sha2::{Digest as _, Sha256};
use soko_s3_core::{
    types::{BucketName, ObjectKey, S3Op},
    xml::{
        CompletedPart, encode_complete_multipart_request_xml,
        parse_complete_multipart_result_or_error_xml, parse_create_multipart_xml,
    },
};
use std::path::Path;
use tokio::io::{AsyncRead, AsyncReadExt};

pub const MAX_MULTIPART_PARTS: usize = 10_000;
pub const MIN_MULTIPART_PART_SIZE: u64 = 5 * 1024 * 1024;
pub const MAX_MULTIPART_PART_SIZE: u64 = 5 * 1024 * 1024 * 1024;

#[derive(Debug, Clone)]
pub struct UploadOptions {
    pub part_size: u64,
    pub multipart_threshold: u64,
    pub concurrency: usize,
    pub content_type: Option<String>,
}
impl Default for UploadOptions {
    fn default() -> Self {
        Self {
            part_size: 8 * 1024 * 1024,
            multipart_threshold: 8 * 1024 * 1024,
            concurrency: 8,
            content_type: None,
        }
    }
}

/// Result of an uploaded file: the object `ETag` plus the SHA-256 and exact length of the
/// bytes that were actually sent, computed over a single opened handle of the source file.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UploadFileOutput {
    pub etag: Option<soko_s3_core::types::ETag>,
    /// Lowercase hex SHA-256 of the uploaded bytes.
    pub sha256_hex: String,
    /// Number of bytes uploaded.
    pub size_bytes: u64,
}

fn source_changed(what: &str) -> ClientError {
    ClientError::ChunkValidation(format!("source file {what} while it was being uploaded"))
}

impl SokoClient {
    pub async fn upload_file(
        &self,
        src: &Path,
        bucket: &BucketName,
        key: &ObjectKey,
        options: &UploadOptions,
    ) -> Result<(), ClientError> {
        self.upload_file_with_output(src, bucket, key, options)
            .await
            .map(|_| ())
    }

    /// Same as [`SokoClient::upload_file`] but returns the final object `ETag`
    /// (the `PutObject` response header, or the `CompleteMultipartUpload` result).
    pub async fn upload_file_with_output(
        &self,
        src: &Path,
        bucket: &BucketName,
        key: &ObjectKey,
        options: &UploadOptions,
    ) -> Result<PutObjectOutput, ClientError> {
        self.upload_file_with_digest(src, bucket, key, options)
            .await
            .map(|out| PutObjectOutput { etag: out.etag })
    }

    /// Same as [`SokoClient::upload_file_with_output`], additionally returning the SHA-256 and
    /// exact byte count of the uploaded bytes.
    ///
    /// The source is opened once and read sequentially, so the digest covers exactly the bytes
    /// that were sent. A file that grows past, or shrinks below, the length observed when the
    /// upload started fails with [`ClientError::ChunkValidation`] for multipart uploads
    /// (nothing is completed); a single-request upload reports the bytes it really read.
    pub async fn upload_file_with_digest(
        &self,
        src: &Path,
        bucket: &BucketName,
        key: &ObjectKey,
        options: &UploadOptions,
    ) -> Result<UploadFileOutput, ClientError> {
        if !soko_s3_core::auth::check_client_guardrail(self.caps, S3Op::PutObject) {
            return Err(ClientError::CapabilityDenied(S3Op::PutObject));
        }
        if !soko_s3_core::auth::check_client_guardrail(self.caps, S3Op::MultipartUpload) {
            return Err(ClientError::CapabilityDenied(S3Op::MultipartUpload));
        }
        let mut file = tokio::fs::File::open(src).await?;
        let size = file.metadata().await?.len();
        if size <= options.multipart_threshold {
            let mut headers = Vec::new();
            if let Some(content_type) = &options.content_type {
                headers.push(("content-type".into(), content_type.clone()));
            }
            let mut data = Vec::new();
            (&mut file)
                .take(options.multipart_threshold.saturating_add(1))
                .read_to_end(&mut data)
                .await?;
            if data.len() as u64 > options.multipart_threshold {
                return Err(source_changed("grew"));
            }
            let sha256_hex = hex::encode(Sha256::digest(&data));
            let size_bytes = data.len() as u64;
            let (head, _) = self
                .request(
                    S3Op::PutObject,
                    Method::PUT,
                    Some(bucket),
                    Some(key),
                    "",
                    headers,
                    Bytes::from(data),
                )
                .await?
                .bytes()
                .await?;
            return Ok(UploadFileOutput {
                etag: crate::client::etag_from_head(&head),
                sha256_hex,
                size_bytes,
            });
        }
        let mut headers = Vec::new();
        if let Some(content_type) = &options.content_type {
            headers.push(("content-type".into(), content_type.clone()));
        }
        let response = self
            .request(
                S3Op::MultipartUpload,
                Method::POST,
                Some(bucket),
                Some(key),
                "uploads=",
                headers,
                Bytes::new(),
            )
            .await?;
        let (_, body) = response.bytes().await?;
        let parsed = parse_create_multipart_xml(
            std::str::from_utf8(&body).map_err(|e| ClientError::Transport(e.to_string()))?,
        )?;
        let encoded = crate::client::percent_encode(parsed.upload_id.as_bytes(), false);
        let result = self
            .upload_parts(file, bucket, key, options, size, &encoded)
            .await;
        if result.is_err()
            && let Ok(response) = self
                .request(
                    S3Op::MultipartUpload,
                    Method::DELETE,
                    Some(bucket),
                    Some(key),
                    &format!("uploadId={encoded}"),
                    Vec::new(),
                    Bytes::new(),
                )
                .await
        {
            let _ = response.bytes().await;
        }
        result
    }

    async fn upload_parts(
        &self,
        mut file: tokio::fs::File,
        bucket: &BucketName,
        key: &ObjectKey,
        options: &UploadOptions,
        size: u64,
        upload_id: &str,
    ) -> Result<UploadFileOutput, ClientError> {
        let part_size = options.part_size.max(5_242_880).max(size.div_ceil(10_000));
        let count = size.div_ceil(part_size);
        let mut next = 0_u64;
        let mut workers = tokio::task::JoinSet::new();
        let mut parts = Vec::new();
        let mut hasher = Sha256::new();
        loop {
            while next < count && workers.len() < options.concurrency.clamp(1, 64) {
                let index = next;
                next += 1;
                let client = self.clone();
                let bucket = bucket.clone();
                let key = key.clone();
                let id = upload_id.to_owned();
                // Parts are read in order from the one open handle, so the digest covers
                // exactly the bytes that are sent.
                let offset = index * part_size;
                let length = (size - offset).min(part_size);
                let capacity = usize::try_from(length)
                    .map_err(|_| ClientError::ChunkValidation("part too large".into()))?;
                let mut data = vec![0; capacity];
                file.read_exact(&mut data).await.map_err(|error| {
                    if error.kind() == std::io::ErrorKind::UnexpectedEof {
                        source_changed("shrank")
                    } else {
                        ClientError::Io(error)
                    }
                })?;
                hasher.update(&data);
                workers.spawn(async move {
                    let response = client
                        .request(
                            S3Op::MultipartUpload,
                            Method::PUT,
                            Some(&bucket),
                            Some(&key),
                            &format!("partNumber={}&uploadId={id}", index + 1),
                            Vec::new(),
                            Bytes::from(data),
                        )
                        .await?;
                    let (head, _) = response.bytes().await?;
                    let etag = head
                        .headers
                        .iter()
                        .find(|(k, _)| k.eq_ignore_ascii_case("etag"))
                        .map(|(_, v)| v.clone())
                        .ok_or_else(|| ClientError::ChunkValidation("part missing ETag".into()))?;
                    Ok::<_, ClientError>(CompletedPart {
                        part_number: (index + 1) as u16,
                        etag,
                    })
                });
            }
            match workers.join_next().await {
                Some(Ok(Ok(part))) => parts.push(part),
                Some(Ok(Err(e))) => {
                    workers.abort_all();
                    while workers.join_next().await.is_some() {}
                    return Err(e);
                }
                Some(Err(e)) => {
                    workers.abort_all();
                    while workers.join_next().await.is_some() {}
                    return Err(ClientError::Transport(e.to_string()));
                }
                None => break,
            }
        }
        // Growth after the last planned byte would be silently truncated otherwise.
        let mut probe = [0_u8; 1];
        if file.read(&mut probe).await? != 0 {
            return Err(source_changed("grew"));
        }
        parts.sort_by_key(|p| p.part_number);
        let output = self
            .complete_multipart(bucket, key, upload_id, &parts)
            .await?;
        Ok(UploadFileOutput {
            etag: output.etag,
            sha256_hex: hex::encode(hasher.finalize()),
            size_bytes: size,
        })
    }

    async fn complete_multipart(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
        upload_id: &str,
        parts: &[CompletedPart],
    ) -> Result<PutObjectOutput, ClientError> {
        let body = Bytes::from(encode_complete_multipart_request_xml(parts)?);
        for attempt in 0..=self.max_retries {
            let (_, response) = self
                .request(
                    S3Op::MultipartUpload,
                    Method::POST,
                    Some(bucket),
                    Some(key),
                    &format!("uploadId={upload_id}"),
                    Vec::new(),
                    body.clone(),
                )
                .await?
                .bytes()
                .await?;
            let xml = std::str::from_utf8(&response)
                .map_err(|e| ClientError::Transport(e.to_string()))?;
            match parse_complete_multipart_result_or_error_xml(xml) {
                Ok(result) => {
                    return Ok(PutObjectOutput {
                        etag: soko_s3_core::types::ETag::parse(&result.etag).ok(),
                    });
                }
                Err(error)
                    if attempt < self.max_retries
                        && soko_s3_core::types::classify_retry(error.status, Some(&error.code))
                            == soko_s3_core::types::RetryClass::Retryable =>
                {
                    tokio::time::sleep(std::time::Duration::from_millis(
                        50u64.saturating_mul(1u64 << attempt.min(6)),
                    ))
                    .await;
                }
                Err(error) => return Err(ClientError::S3(error)),
            }
        }
        Err(ClientError::Transport(
            "multipart completion retry exhausted".into(),
        ))
    }

    pub async fn upload_reader<R: AsyncRead + Unpin>(
        &self,
        reader: R,
        bucket: &BucketName,
        key: &ObjectKey,
        options: &UploadOptions,
    ) -> Result<(), ClientError> {
        self.upload_reader_with_limits(
            reader,
            bucket,
            key,
            options,
            MIN_MULTIPART_PART_SIZE,
            MAX_MULTIPART_PARTS,
        )
        .await
    }

    pub async fn upload_reader_with_limits<R: AsyncRead + Unpin>(
        &self,
        mut reader: R,
        bucket: &BucketName,
        key: &ObjectKey,
        options: &UploadOptions,
        min_part_size: u64,
        max_parts: usize,
    ) -> Result<(), ClientError> {
        for op in [S3Op::PutObject, S3Op::MultipartUpload] {
            if !soko_s3_core::auth::check_client_guardrail(self.caps, op) {
                return Err(ClientError::CapabilityDenied(op));
            }
        }
        let part_size = options.part_size.max(min_part_size);
        if part_size == 0
            || part_size > MAX_MULTIPART_PART_SIZE
            || options.concurrency == 0
            || options.multipart_threshold > part_size
            || max_parts == 0
            || max_parts > MAX_MULTIPART_PARTS
        {
            return Err(ClientError::InvalidInput(
                "invalid streaming multipart options".into(),
            ));
        }
        let capacity = usize::try_from(part_size)
            .map_err(|_| ClientError::InvalidInput("part size exceeds platform limits".into()))?;
        let threshold = usize::try_from(options.multipart_threshold)
            .map_err(|_| ClientError::InvalidInput("threshold exceeds platform limits".into()))?;
        let mut buf = Vec::new();
        buf.try_reserve_exact(capacity).map_err(|_| {
            ClientError::InvalidInput("cannot allocate streaming part buffer".into())
        })?;
        while buf.len() < threshold {
            let old = buf.len();
            let next = (threshold - old).min(64 * 1024);
            buf.resize(old + next, 0);
            let count = reader.read(&mut buf[old..]).await?;
            buf.truncate(old + count);
            if count == 0 {
                break;
            }
        }
        let mut probe = [0];
        let has_extra = buf.len() == threshold && reader.read(&mut probe).await? != 0;
        if !has_extra {
            let mut headers = Vec::new();
            if let Some(value) = &options.content_type {
                headers.push(("content-type".into(), value.clone()));
            }
            self.request(
                S3Op::PutObject,
                Method::PUT,
                Some(bucket),
                Some(key),
                "",
                headers,
                Bytes::from(buf),
            )
            .await?
            .bytes()
            .await?;
            return Ok(());
        }
        let mut carry = if buf.len() == capacity {
            Some(probe[0])
        } else {
            buf.push(probe[0]);
            None
        };
        let mut headers = Vec::new();
        if let Some(value) = &options.content_type {
            headers.push(("content-type".into(), value.clone()));
        }
        let (_, body) = self
            .request(
                S3Op::MultipartUpload,
                Method::POST,
                Some(bucket),
                Some(key),
                "uploads=",
                headers,
                Bytes::new(),
            )
            .await?
            .bytes()
            .await?;
        let xml = std::str::from_utf8(&body).map_err(|e| ClientError::Transport(e.to_string()))?;
        let id = crate::client::percent_encode(
            parse_create_multipart_xml(xml)?.upload_id.as_bytes(),
            false,
        );
        let result: Result<(), ClientError> = async {
            let mut parts = Vec::new();
            for index in 1..=max_parts {
                if index > 1 {
                    buf = Vec::new();
                    buf.try_reserve_exact(capacity).map_err(|_| {
                        ClientError::InvalidInput("cannot allocate streaming part buffer".into())
                    })?;
                    if let Some(byte) = carry.take() {
                        buf.push(byte);
                    }
                }
                while buf.len() < capacity {
                    let left = capacity - buf.len();
                    let old = buf.len();
                    buf.resize(old + left.min(64 * 1024), 0);
                    let n = reader.read(&mut buf[old..]).await?;
                    buf.truncate(old + n);
                    if n == 0 {
                        break;
                    }
                }
                if buf.is_empty() {
                    break;
                }
                let short = buf.len() < capacity;
                let part = std::mem::take(&mut buf);
                let (head, _) = self
                    .request(
                        S3Op::MultipartUpload,
                        Method::PUT,
                        Some(bucket),
                        Some(key),
                        &format!("partNumber={index}&uploadId={id}"),
                        Vec::new(),
                        Bytes::from(part),
                    )
                    .await?
                    .bytes()
                    .await?;
                let etag = head
                    .headers
                    .iter()
                    .find(|(name, _)| name.eq_ignore_ascii_case("etag"))
                    .map(|(_, value)| value.clone())
                    .ok_or_else(|| ClientError::ChunkValidation("part missing ETag".into()))?;
                parts.push(CompletedPart {
                    part_number: index as u16,
                    etag,
                });
                if short {
                    break;
                }
                if index == max_parts {
                    let mut probe = [0];
                    if carry.is_some() || reader.read(&mut probe).await? != 0 {
                        return Err(ClientError::Transport(
                            "multipart upload exceeds maximum size".into(),
                        ));
                    }
                }
            }
            self.complete_multipart(bucket, key, &id, &parts)
                .await
                .map(|_| ())
        }
        .await;
        if result.is_err()
            && let Ok(response) = self
                .request(
                    S3Op::MultipartUpload,
                    Method::DELETE,
                    Some(bucket),
                    Some(key),
                    &format!("uploadId={id}"),
                    Vec::new(),
                    Bytes::new(),
                )
                .await
        {
            let _ = response.bytes().await;
        }
        result
    }
}
