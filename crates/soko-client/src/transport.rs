//! HTTP transport abstraction and pooled Hyper implementation.
use bytes::{Bytes, BytesMut};
use http_body_util::{BodyExt, Full};
use hyper::body::Body;
use hyper_util::{
    client::legacy::{Client, connect::HttpConnector},
    rt::TokioExecutor,
};
use soko_s3_core::{
    range_plan::{Chunk, ChunkExpectation, validate_range_chunk},
    types::{CoreError, HttpRequestHead, HttpResponseHead, S3Error, S3Op},
};
use std::{future::Future, pin::Pin};

#[derive(Debug, thiserror::Error)]
pub enum ClientError {
    #[error("{0}")]
    Core(#[from] CoreError),
    #[error("S3 error {0:?}")]
    S3(S3Error),
    #[error("capability denied: {0:?}")]
    CapabilityDenied(S3Op),
    #[error("not modified")]
    NotModified304,
    #[error("invalid chunk: {0}")]
    ChunkValidation(String),
    #[error("transport error: {0}")]
    Transport(String),
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("invalid URI: {0}")]
    InvalidUri(String),
}

pub type BoxByteStream = Pin<Box<dyn Body<Data = Bytes, Error = ClientError> + Send>>;
pub struct TransportRequest {
    pub head: HttpRequestHead,
    pub body: Bytes,
}
pub struct TransportResponse {
    pub head: HttpResponseHead,
    pub body: BoxByteStream,
}
impl TransportResponse {
    pub async fn bytes(self) -> Result<(HttpResponseHead, Bytes), ClientError> {
        let data = self.body.collect().await?.to_bytes();
        Ok((self.head, data))
    }
}
/// Validate range response headers before reading and cap the accumulated body.
pub(crate) async fn read_validated_range_body(
    mut response: TransportResponse,
    expectation: &ChunkExpectation,
) -> Result<Bytes, ClientError> {
    let expected_len = Chunk {
        first: expectation.first,
        last: expectation.last,
    }
    .length()
    .ok_or_else(|| ClientError::ChunkValidation("invalid range length".into()))?;
    let invalid = |error| ClientError::ChunkValidation(format!("{error:?}"));
    validate_range_chunk(&response.head, expectation, expected_len).map_err(invalid)?;

    let mut buf = BytesMut::new();
    let mut received = 0_u64;
    while let Some(frame) = response.body.frame().await {
        let frame = frame?;
        if let Ok(data) = frame.into_data() {
            let frame_len = u64::try_from(data.len())
                .map_err(|_| ClientError::ChunkValidation("range body too large".into()))?;
            let next = received
                .checked_add(frame_len)
                .filter(|length| *length <= expected_len)
                .ok_or_else(|| ClientError::ChunkValidation("range body too large".into()))?;
            buf.extend_from_slice(&data);
            received = next;
        }
    }
    validate_range_chunk(&response.head, expectation, received).map_err(invalid)?;
    Ok(buf.freeze())
}
pub trait AsyncTransport: Send + Sync {
    fn send(
        &self,
        req: TransportRequest,
    ) -> Pin<Box<dyn Future<Output = Result<TransportResponse, ClientError>> + Send + '_>>;
}
pub struct HyperTransport {
    client: Client<HttpConnector, Full<Bytes>>,
}
impl HyperTransport {
    #[must_use]
    pub fn new(max_idle_per_host: usize) -> Self {
        let client = Client::builder(TokioExecutor::new())
            .pool_max_idle_per_host(max_idle_per_host)
            .build_http();
        Self { client }
    }
}
impl AsyncTransport for HyperTransport {
    fn send(
        &self,
        req: TransportRequest,
    ) -> Pin<Box<dyn Future<Output = Result<TransportResponse, ClientError>> + Send + '_>> {
        Box::pin(async move {
            let mut builder = http::Request::builder()
                .method(req.head.method)
                .uri(&req.head.uri);
            for (name, value) in req.head.headers {
                builder = builder.header(name, value);
            }
            let request = builder
                .body(Full::new(req.body))
                .map_err(|e| ClientError::Transport(e.to_string()))?;
            let response = self
                .client
                .request(request)
                .await
                .map_err(|e| ClientError::Transport(e.to_string()))?;
            let (parts, body) = response.into_parts();
            let headers = parts
                .headers
                .iter()
                .map(|(name, value)| {
                    value
                        .to_str()
                        .map(|v| (name.as_str().to_owned(), v.to_owned()))
                        .map_err(|e| ClientError::Transport(e.to_string()))
                })
                .collect::<Result<Vec<_>, _>>()?;
            Ok(TransportResponse {
                head: HttpResponseHead {
                    status: parts.status.as_u16(),
                    headers,
                },
                body: Box::pin(body.map_err(|e| ClientError::Transport(e.to_string()))),
            })
        })
    }
}
