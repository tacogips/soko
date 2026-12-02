//! Replayable, bounded multipart file uploads.
use crate::{ClientError, SokoClient};
use bytes::Bytes;
use http::Method;
use soko_s3_core::{
    types::{BucketName, ObjectKey, S3Op},
    xml::{
        CompletedPart, encode_complete_multipart_request_xml, parse_complete_multipart_result_xml,
        parse_create_multipart_xml,
    },
};
use std::path::Path;
use tokio::io::{AsyncReadExt, AsyncSeekExt};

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

impl SokoClient {
    pub async fn upload_file(
        &self,
        src: &Path,
        bucket: &BucketName,
        key: &ObjectKey,
        options: &UploadOptions,
    ) -> Result<(), ClientError> {
        let size = tokio::fs::metadata(src).await?.len();
        if size <= options.multipart_threshold {
            let mut headers = Vec::new();
            if let Some(content_type) = &options.content_type {
                headers.push(("content-type".into(), content_type.clone()));
            }
            self.request(
                S3Op::PutObject,
                Method::PUT,
                Some(bucket),
                Some(key),
                "",
                headers,
                Bytes::from(tokio::fs::read(src).await?),
            )
            .await?;
            return Ok(());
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
            .upload_parts(src, bucket, key, options, size, &encoded)
            .await;
        if result.is_err() {
            let _ = self
                .request(
                    S3Op::MultipartUpload,
                    Method::DELETE,
                    Some(bucket),
                    Some(key),
                    &format!("uploadId={encoded}"),
                    Vec::new(),
                    Bytes::new(),
                )
                .await;
        }
        result
    }

    async fn upload_parts(
        &self,
        src: &Path,
        bucket: &BucketName,
        key: &ObjectKey,
        options: &UploadOptions,
        size: u64,
        upload_id: &str,
    ) -> Result<(), ClientError> {
        let part_size = options.part_size.max(5_242_880).max(size.div_ceil(10_000));
        let count = size.div_ceil(part_size);
        let mut next = 0_u64;
        let mut workers = tokio::task::JoinSet::new();
        let mut parts = Vec::new();
        loop {
            while next < count && workers.len() < options.concurrency.clamp(1, 64) {
                let index = next;
                next += 1;
                let client = self.clone();
                let bucket = bucket.clone();
                let key = key.clone();
                let src = src.to_owned();
                let id = upload_id.to_owned();
                workers.spawn(async move {
                    let offset = index * part_size;
                    let length = (size - offset).min(part_size);
                    let mut file = tokio::fs::File::open(src).await?;
                    file.seek(std::io::SeekFrom::Start(offset)).await?;
                    let capacity = usize::try_from(length)
                        .map_err(|_| ClientError::ChunkValidation("part too large".into()))?;
                    let mut data = vec![0; capacity];
                    file.read_exact(&mut data).await?;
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
        parts.sort_by_key(|p| p.part_number);
        let body = encode_complete_multipart_request_xml(&parts)?;
        let response = self
            .request(
                S3Op::MultipartUpload,
                Method::POST,
                Some(bucket),
                Some(key),
                &format!("uploadId={upload_id}"),
                Vec::new(),
                Bytes::from(body),
            )
            .await?;
        let (head, body) = response.bytes().await?;
        parse_complete_multipart_result_xml(
            head.status,
            std::str::from_utf8(&body).map_err(|e| ClientError::Transport(e.to_string()))?,
        )
        .map_err(ClientError::S3)?;
        Ok(())
    }
}
