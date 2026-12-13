//! Atomic downloads with pinned range validation.
use crate::{ClientError, SokoClient, transport::read_validated_range_body};
use bytes::Bytes;
use http::Method;
use http_body_util::BodyExt;
use soko_s3_core::{
    protocol::GetObjectMeta,
    range::{RangeSpec, resolve_range},
    range_plan::{ChunkExpectation, validate_range_chunk},
    types::{BucketName, ObjectKey, S3Op, Timestamp},
};
use std::{
    path::{Path, PathBuf},
    sync::Arc,
};

#[derive(Debug, Clone)]
pub struct DownloadOptions {
    pub range: Option<RangeSpec>,
    pub chunk_size: u64,
    pub parallel_threshold: u64,
    pub concurrency: usize,
    pub if_none_match: Option<String>,
    pub retry_on_etag_change: bool,
    pub max_retries: u32,
}
impl Default for DownloadOptions {
    fn default() -> Self {
        Self {
            range: None,
            chunk_size: 4 * 1024 * 1024,
            parallel_threshold: 8 * 1024 * 1024,
            concurrency: 8,
            if_none_match: None,
            retry_on_etag_change: true,
            max_retries: 3,
        }
    }
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DownloadOutcome {
    Downloaded,
    NotModified,
}

fn temp_path(dest: &Path) -> Result<PathBuf, ClientError> {
    let mut random = [0_u8; 16];
    getrandom::fill(&mut random).map_err(|e| ClientError::Transport(e.to_string()))?;
    let mut name = dest.as_os_str().to_os_string();
    name.push(format!(".soko-part-{}", hex::encode(random)));
    Ok(PathBuf::from(name))
}

struct StagingCleanup(Option<PathBuf>);
impl Drop for StagingCleanup {
    fn drop(&mut self) {
        if let Some(path) = &self.0 {
            let _ = std::fs::remove_file(path);
        }
    }
}

struct DownloadWorkerError {
    error: ClientError,
    retryable: bool,
}

impl From<ClientError> for DownloadWorkerError {
    fn from(error: ClientError) -> Self {
        let retryable = matches!(&error, ClientError::S3(e) if e.status == 412);
        Self { error, retryable }
    }
}

impl From<std::io::Error> for DownloadWorkerError {
    fn from(error: std::io::Error) -> Self {
        ClientError::from(error).into()
    }
}

impl SokoClient {
    pub async fn download_file(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
        dest: &Path,
        options: &DownloadOptions,
    ) -> Result<DownloadOutcome, ClientError> {
        self.download_file_with_meta(bucket, key, dest, options)
            .await
            .map(|(outcome, _)| outcome)
    }

    /// Same as [`SokoClient::download_file`] but also returns the object metadata taken from
    /// the `HEAD` response that pinned the download (no extra request is issued).
    ///
    /// `content_length` is the full object size even for ranged downloads. For
    /// [`DownloadOutcome::NotModified`] the server sends no usable headers, so the returned
    /// metadata has `status == 304` and every other field empty.
    pub async fn download_file_with_meta(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
        dest: &Path,
        options: &DownloadOptions,
    ) -> Result<(DownloadOutcome, GetObjectMeta), ClientError> {
        if options.chunk_size == 0 {
            return Err(ClientError::ChunkValidation(
                "chunk size must be positive".into(),
            ));
        }
        for attempt in 0..=options.max_retries {
            let mut headers = Vec::new();
            if let Some(tag) = &options.if_none_match {
                headers.push(("if-none-match".into(), tag.clone()));
            }
            let response = self
                .request(
                    S3Op::HeadObject,
                    Method::HEAD,
                    Some(bucket),
                    Some(key),
                    "",
                    headers,
                    Bytes::new(),
                )
                .await;
            let response = match response {
                Ok(v) => v,
                Err(ClientError::NotModified304) => {
                    return Ok((
                        DownloadOutcome::NotModified,
                        GetObjectMeta {
                            status: 304,
                            content_length: None,
                            etag: None,
                            last_modified: None,
                            content_type: None,
                        },
                    ));
                }
                Err(e) => return Err(e),
            };
            let (head, _) = response.bytes().await?;
            let header = |name: &str| {
                head.headers
                    .iter()
                    .find(|(k, _)| k.eq_ignore_ascii_case(name))
                    .map(|(_, v)| v.as_str())
            };
            let size: u64 = header("content-length")
                .ok_or_else(|| ClientError::ChunkValidation("missing content-length".into()))?
                .parse()
                .map_err(|_| ClientError::ChunkValidation("invalid content-length".into()))?;
            if head
                .headers
                .iter()
                .filter(|(name, _)| name.eq_ignore_ascii_case("etag"))
                .count()
                != 1
            {
                return Err(ClientError::ChunkValidation("ambiguous ETag".into()));
            }
            let etag = soko_s3_core::types::ETag::parse(
                header("etag")
                    .ok_or_else(|| ClientError::ChunkValidation("missing ETag".into()))?,
            )?;
            if etag.weak {
                return Err(ClientError::ChunkValidation("weak ETag".into()));
            }
            let meta = GetObjectMeta {
                status: head.status,
                content_length: Some(size),
                etag: Some(etag.clone()),
                last_modified: header("last-modified")
                    .and_then(|value| Timestamp::parse_http_date(value).ok()),
                content_type: header("content-type").map(str::to_owned),
            };
            let (first, last, length) = if let Some(spec) = options.range {
                let r = resolve_range(spec, size).ok_or_else(|| {
                    ClientError::S3(soko_s3_core::types::S3Error {
                        status: 416,
                        code: "InvalidRange".into(),
                        message: "unsatisfiable range".into(),
                        resource: None,
                        request_id: None,
                    })
                })?;
                (
                    r.first,
                    r.last,
                    r.length().ok_or_else(|| {
                        ClientError::ChunkValidation("invalid range length".into())
                    })?,
                )
            } else {
                (0, size.saturating_sub(1), size)
            };
            let staging = temp_path(dest)?;
            let file = std::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&staging)?;
            let mut cleanup = StagingCleanup(Some(staging.clone()));
            file.set_len(length)?;
            let file = Arc::new(file);
            let parallel = length > options.parallel_threshold || options.range.is_some();
            let mut next = Some(first);
            let mut workers = tokio::task::JoinSet::new();
            let mut failed = None;
            loop {
                while workers.len() < options.concurrency.clamp(1, 64) {
                    let Some(chunk_first) = next else { break };
                    let chunk_last = if parallel {
                        chunk_first.saturating_add(options.chunk_size - 1).min(last)
                    } else {
                        last
                    };
                    let chunk = soko_s3_core::range_plan::Chunk {
                        first: chunk_first,
                        last: chunk_last,
                    };
                    next = if chunk_last == last {
                        None
                    } else {
                        Some(chunk_last + 1)
                    };
                    let client = self.clone();
                    let bucket = bucket.clone();
                    let key = key.clone();
                    let etag = etag.clone();
                    let file = Arc::clone(&file);
                    workers.spawn(async move {
                        let mut headers = vec![("if-match".into(), etag.to_string())];
                        if parallel {
                            headers.push((
                                "range".into(),
                                format!("bytes={}-{}", chunk.first, chunk.last),
                            ));
                        }
                        let response = client
                            .request(
                                S3Op::GetObject,
                                Method::GET,
                                Some(&bucket),
                                Some(&key),
                                "",
                                headers,
                                Bytes::new(),
                            )
                            .await?;
                        if !parallel {
                            let response_tag = response
                                .head
                                .headers
                                .iter()
                                .find(|(k, _)| k.eq_ignore_ascii_case("etag"))
                                .and_then(|(_, v)| soko_s3_core::types::ETag::parse(v).ok());
                            if response.head.status != 200 {
                                return Err(ClientError::ChunkValidation(
                                    "invalid full response status".into(),
                                )
                                .into());
                            }
                            if response
                                .head
                                .headers
                                .iter()
                                .filter(|(name, _)| name.eq_ignore_ascii_case("etag"))
                                .count()
                                != 1
                                || !response_tag.is_some_and(|tag| tag.strong_eq(&etag))
                            {
                                return Err(DownloadWorkerError {
                                    error: ClientError::ChunkValidation(
                                        "invalid full response ETag".into(),
                                    ),
                                    retryable: true,
                                });
                            }
                            let mut stream = response.body;
                            let mut offset = 0_u64;
                            while let Some(frame) = stream.frame().await {
                                let frame = frame.map_err(|error| DownloadWorkerError {
                                    error,
                                    retryable: true,
                                })?;
                                if let Ok(data) = frame.into_data() {
                                    let end = offset
                                        .checked_add(data.len() as u64)
                                        .filter(|&n| n <= size)
                                        .ok_or_else(|| {
                                            ClientError::ChunkValidation(
                                                "full response too long".into(),
                                            )
                                        })?;
                                    write_all_at(&file, &data, offset)?;
                                    offset = end;
                                }
                            }
                            if offset != size {
                                return Err(ClientError::ChunkValidation(
                                    "full response too short".into(),
                                )
                                .into());
                            }
                            return Ok::<_, DownloadWorkerError>(());
                        }
                        if response.head.status != 206 {
                            return Err(ClientError::ChunkValidation(
                                "range response status is not 206".into(),
                            )
                            .into());
                        }
                        let expectation = ChunkExpectation {
                            first: chunk.first,
                            last: chunk.last,
                            total_size: size,
                            etag,
                        };
                        let expected_len = chunk.length().ok_or_else(|| {
                            ClientError::ChunkValidation("invalid range length".into())
                        })?;
                        validate_range_chunk(&response.head, &expectation, expected_len).map_err(
                            |e| DownloadWorkerError {
                                error: ClientError::ChunkValidation(format!("{e:?}")),
                                retryable: true,
                            },
                        )?;
                        let body = read_validated_range_body(response, &expectation)
                            .await
                            .map_err(|error| DownloadWorkerError {
                                error,
                                retryable: true,
                            })?;
                        write_all_at(&file, &body, chunk.first - first)?;
                        Ok::<_, DownloadWorkerError>(())
                    });
                }
                match workers.join_next().await {
                    Some(Ok(Ok(()))) => {}
                    Some(Ok(Err(e))) => {
                        failed = Some(e);
                        break;
                    }
                    Some(Err(e)) => {
                        failed = Some(ClientError::Transport(e.to_string()).into());
                        break;
                    }
                    None => break,
                }
            }
            if let Some(error) = failed {
                workers.abort_all();
                while workers.join_next().await.is_some() {}
                drop(file);
                let _ = std::fs::remove_file(&staging);
                if error.retryable && options.retry_on_etag_change && attempt < options.max_retries
                {
                    continue;
                }
                return Err(error.error);
            }
            file.sync_all()?;
            drop(file);
            std::fs::rename(staging, dest)?;
            cleanup.0 = None;
            return Ok((DownloadOutcome::Downloaded, meta));
        }
        Err(ClientError::ChunkValidation(
            "download retry exhausted".into(),
        ))
    }
}

#[cfg(not(any(unix, windows)))]
compile_error!(
    "soko-client downloads need positional file writes (`write_at` / `seek_write`), which are \
     only implemented for unix and windows targets"
);

/// Writes all of `buf` at `offset` without touching a shared cursor.
///
/// Unix uses `pwrite`; Windows uses `seek_write` (which moves the handle cursor, harmless
/// here because every write is positional). Other targets do not compile rather than silently
/// skipping the write.
fn write_all_at(file: &std::fs::File, buf: &[u8], offset: u64) -> std::io::Result<()> {
    let mut written = 0_usize;
    while written < buf.len() {
        let at = offset + written as u64;
        #[cfg(unix)]
        let n = std::os::unix::fs::FileExt::write_at(file, &buf[written..], at)?;
        #[cfg(windows)]
        let n = std::os::windows::fs::FileExt::seek_write(file, &buf[written..], at)?;
        #[cfg(not(any(unix, windows)))]
        let n: usize = {
            let _ = (file, at);
            0
        };
        if n == 0 {
            return Err(std::io::ErrorKind::WriteZero.into());
        }
        written += n;
    }
    Ok(())
}

#[cfg(test)]
mod write_tests {
    use super::write_all_at;

    #[test]
    fn positional_writes_land_at_their_offsets() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("f");
        let file = std::fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .open(&path)
            .unwrap();
        file.set_len(10).unwrap();
        write_all_at(&file, b"world", 5).unwrap();
        write_all_at(&file, b"hello", 0).unwrap();
        drop(file);
        assert_eq!(std::fs::read(&path).unwrap(), b"helloworld");
    }
}
