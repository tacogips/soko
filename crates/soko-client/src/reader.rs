//! Version-pinned, coalesced object reads.
use crate::{ClientError, SokoClient};
use bytes::Bytes;
use http::Method;
use soko_s3_core::{
    range_plan::{ChunkExpectation, CoalesceConfig, plan_coalesced_ranges},
    types::{BucketName, ETag, ObjectKey, S3Op},
};

pub struct AsyncObjectReader {
    client: SokoClient,
    bucket: BucketName,
    key: ObjectKey,
    size: u64,
    etag: ETag,
    config: CoalesceConfig,
    tail: Option<(u64, Bytes)>,
}

impl AsyncObjectReader {
    pub async fn open(
        client: SokoClient,
        bucket: BucketName,
        key: ObjectKey,
        config: CoalesceConfig,
    ) -> Result<Self, ClientError> {
        let meta = client.head_object(&bucket, &key).await?;
        let size = meta
            .content_length
            .ok_or_else(|| ClientError::ChunkValidation("missing content length".into()))?;
        let etag = meta
            .etag
            .filter(|tag| !tag.weak)
            .ok_or_else(|| ClientError::ChunkValidation("missing strong ETag".into()))?;
        Ok(Self {
            client,
            bucket,
            key,
            size,
            etag,
            config,
            tail: None,
        })
    }

    pub async fn read_range(&self, offset: u64, len: u64) -> Result<Bytes, ClientError> {
        if let Some((start, cached)) = &self.tail
            && offset >= *start
            && let Some(end) = offset.checked_add(len)
            && end <= self.size
            && let (Ok(from), Ok(to)) = (
                usize::try_from(offset - *start),
                usize::try_from(end - *start),
            )
            && to <= cached.len()
        {
            return Ok(cached.slice(from..to));
        }
        let mut results = self.read_ranges_batch(&[(offset, len)]).await?;
        Ok(results.remove(0))
    }

    pub async fn read_ranges_batch(
        &self,
        ranges: &[(u64, u64)],
    ) -> Result<Vec<Bytes>, ClientError> {
        let plan = plan_coalesced_ranges(ranges, self.size, self.config)?;
        let mut workers = tokio::task::JoinSet::new();
        let mut spans = vec![Bytes::new(); plan.spans.len()];
        for (index, span) in plan.spans.iter().copied().enumerate() {
            if workers.len() >= self.client.concurrency
                && let Some(result) = workers.join_next().await
            {
                let (index, bytes) = match result
                    .map_err(|e| ClientError::Transport(e.to_string()))
                    .and_then(|result| result)
                {
                    Ok(value) => value,
                    Err(error) => {
                        workers.abort_all();
                        while workers.join_next().await.is_some() {}
                        return Err(error);
                    }
                };
                spans[index] = bytes;
            }
            let client = self.client.clone();
            let bucket = self.bucket.clone();
            let key = self.key.clone();
            let etag = self.etag.clone();
            let total = self.size;
            workers.spawn(async move {
                let headers = vec![
                    (
                        "range".into(),
                        format!("bytes={}-{}", span.first, span.last),
                    ),
                    ("if-match".into(), etag.to_string()),
                ];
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
                let expectation = ChunkExpectation {
                    first: span.first,
                    last: span.last,
                    total_size: total,
                    etag,
                };
                let body =
                    crate::transport::read_validated_range_body(response, &expectation).await?;
                Ok::<_, ClientError>((index, body))
            });
        }
        while let Some(result) = workers.join_next().await {
            let (index, bytes) = match result
                .map_err(|e| ClientError::Transport(e.to_string()))
                .and_then(|result| result)
            {
                Ok(value) => value,
                Err(error) => {
                    workers.abort_all();
                    while workers.join_next().await.is_some() {}
                    return Err(error);
                }
            };
            spans[index] = bytes;
        }
        Ok(plan
            .mappings
            .into_iter()
            .map(|mapping| match mapping.span_index {
                Some(index) => {
                    spans[index].slice(mapping.offset_in_span..mapping.offset_in_span + mapping.len)
                }
                None => Bytes::new(),
            })
            .collect())
    }

    pub async fn prefetch_tail(&mut self, tail_bytes: u64) -> Result<Bytes, ClientError> {
        let len = tail_bytes.min(self.size);
        let offset = self.size - len;
        if let Some((cached_offset, cached)) = &self.tail
            && *cached_offset <= offset
        {
            return Ok(cached.slice((offset - *cached_offset) as usize..));
        }
        let bytes = self.read_range(offset, len).await?;
        self.tail = Some((offset, bytes.clone()));
        Ok(bytes)
    }
}
