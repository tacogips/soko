//! ETag-scoped, opt-in local object cache.
use crate::{ClientError, SokoClient};
use bytes::Bytes;
use http::Method;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use soko_s3_core::{
    range_plan::ChunkExpectation,
    types::{BucketName, ETag, ObjectKey, S3Op},
};
use std::path::PathBuf;

#[derive(Serialize, Deserialize)]
struct CacheMeta {
    etag: String,
    data_sha256: String,
    content_type: Option<String>,
    last_modified: Option<String>,
    size: u64,
}

pub struct CachedClient {
    inner: SokoClient,
    cache_dir: PathBuf,
    auth_scope_id: String,
}
impl CachedClient {
    #[must_use]
    pub fn new(inner: SokoClient, cache_dir: PathBuf, auth_scope_id: String) -> Self {
        Self {
            inner,
            cache_dir,
            auth_scope_id,
        }
    }
    pub async fn get_object(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
        range: Option<(u64, u64)>,
    ) -> Result<Bytes, ClientError> {
        if !soko_s3_core::auth::check_client_guardrail(self.inner.caps, S3Op::GetObject) {
            return Err(ClientError::CapabilityDenied(S3Op::GetObject));
        }
        let mut hash = Sha256::new();
        if let Some(credentials) = &self.inner.credentials {
            hash.update([1]);
            for value in [
                credentials.access_key_id.as_str(),
                credentials.session_token.as_deref().unwrap_or(""),
            ] {
                hash.update((value.len() as u64).to_be_bytes());
                hash.update(value.as_bytes());
            }
            hash.update([u8::from(credentials.session_token.is_some())]);
        } else {
            hash.update([0]);
        }
        for value in [
            &self.inner.endpoint.endpoint_url,
            &self.auth_scope_id,
            bucket.as_str(),
            key.as_str(),
        ] {
            hash.update((value.len() as u64).to_be_bytes());
            hash.update(value.as_bytes());
        }
        match range {
            Some((first, last)) => {
                hash.update([1]);
                hash.update(first.to_be_bytes());
                hash.update(last.to_be_bytes());
            }
            None => hash.update([0]),
        }
        let name = hex::encode(hash.finalize());
        let data_path = self.cache_dir.join(format!("{name}.data"));
        let meta_path = self.cache_dir.join(format!("{name}.meta.json"));
        let cached = match (
            tokio::fs::read(&meta_path).await,
            tokio::fs::read(&data_path).await,
        ) {
            (Ok(meta), Ok(data)) => serde_json::from_slice::<CacheMeta>(&meta)
                .ok()
                .filter(|m| {
                    m.size == data.len() as u64
                        && m.data_sha256 == hex::encode(Sha256::digest(&data))
                })
                .map(|m| (m, data)),
            _ => None,
        };
        let mut headers = Vec::new();
        if let Some((meta, _)) = &cached {
            headers.push(("if-none-match".into(), meta.etag.clone()));
        }
        if let Some((first, last)) = range {
            if first > last {
                return Err(ClientError::ChunkValidation("invalid range".into()));
            }
            headers.push(("range".into(), format!("bytes={first}-{last}")));
        }
        let response = self
            .inner
            .request(
                S3Op::GetObject,
                Method::GET,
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
                return cached
                    .map(|(_, body)| Bytes::from(body))
                    .ok_or(ClientError::NotModified304);
            }
            Err(e) => return Err(e),
        };
        let head = response.head.clone();
        let header = |name: &str| {
            head.headers
                .iter()
                .find(|(k, _)| k.eq_ignore_ascii_case(name))
                .map(|(_, v)| v.clone())
        };
        let body = if let Some((first, last)) = range {
            let invalid = || ClientError::ChunkValidation("invalid cached range response".into());
            if head.status != 206 {
                return Err(invalid());
            }
            let content_range = header("content-range").ok_or_else(invalid)?;
            let total = content_range
                .rsplit_once('/')
                .ok_or_else(invalid)?
                .1
                .parse::<u64>()
                .map_err(|_| invalid())?;
            let etag = ETag::parse(&header("etag").ok_or_else(invalid)?).map_err(|_| invalid())?;
            let last = last.min(total.checked_sub(1).ok_or_else(invalid)?);
            let expectation = ChunkExpectation {
                first,
                last,
                total_size: total,
                etag,
            };
            crate::transport::read_validated_range_body(response, &expectation).await?
        } else {
            if head.status != 200 {
                return Err(ClientError::ChunkValidation(
                    "invalid full cache response status".into(),
                ));
            }
            let expected = header("content-length")
                .map(|v| v.parse::<u64>())
                .transpose()
                .map_err(|_| ClientError::ChunkValidation("invalid content-length".into()))?;
            let body = response.bytes().await?.1;
            if expected.is_some_and(|len| len != body.len() as u64) {
                return Err(ClientError::ChunkValidation(
                    "invalid full cache response length".into(),
                ));
            }
            body
        };
        if let Some(etag) = header("etag") {
            let meta = CacheMeta {
                etag,
                data_sha256: hex::encode(Sha256::digest(&body)),
                content_type: header("content-type"),
                last_modified: header("last-modified"),
                size: body.len() as u64,
            };
            tokio::fs::create_dir_all(&self.cache_dir).await?;
            let mut random = [0; 16];
            getrandom::fill(&mut random).map_err(|e| ClientError::Transport(e.to_string()))?;
            let suffix = hex::encode(random);
            let temp_data = self.cache_dir.join(format!("{name}.{suffix}.data.tmp"));
            let temp_meta = self.cache_dir.join(format!("{name}.{suffix}.meta.tmp"));
            let result: Result<(), ClientError> = async {
                use tokio::io::AsyncWriteExt;
                let mut data = tokio::fs::File::create(&temp_data).await?;
                data.write_all(&body).await?;
                data.sync_all().await?;
                let json =
                    serde_json::to_vec(&meta).map_err(|e| ClientError::Transport(e.to_string()))?;
                let mut metadata = tokio::fs::File::create(&temp_meta).await?;
                metadata.write_all(&json).await?;
                metadata.sync_all().await?;
                tokio::fs::rename(&temp_data, &data_path).await?;
                tokio::fs::rename(&temp_meta, &meta_path).await?;
                Ok(())
            }
            .await;
            if result.is_err() {
                let _ = tokio::fs::remove_file(&temp_data).await;
                let _ = tokio::fs::remove_file(&temp_meta).await;
            }
            result?;
        }
        Ok(body)
    }
}
