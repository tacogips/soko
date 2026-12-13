//! HTTP transport abstraction and pooled Hyper implementation.
use bytes::{Bytes, BytesMut};
use http_body_util::{BodyExt, Full};
use hyper::body::Body;
use hyper_util::{
    client::legacy::{
        Client,
        connect::{Connected, Connection, HttpConnector},
    },
    rt::{TokioExecutor, TokioIo},
};
use rustls_pki_types::{CertificateDer, pem::PemObject};
use soko_s3_core::{
    range_plan::{Chunk, ChunkExpectation, validate_range_chunk},
    types::{CoreError, HttpRequestHead, HttpResponseHead, S3Error, S3Op},
};
use std::{
    future::Future,
    pin::Pin,
    sync::Arc,
    task::{Context, Poll},
    time::Duration,
};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tower_service::Service;

type Tcp = tokio::net::TcpStream;
type Tls = tokio_rustls::client::TlsStream<Tcp>;

enum MaybeTlsStream {
    Plain(Tcp),
    Tls(Box<Tls>),
}

impl AsyncRead for MaybeTlsStream {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        match self.get_mut() {
            Self::Plain(stream) => Pin::new(stream).poll_read(cx, buf),
            Self::Tls(stream) => Pin::new(stream.as_mut()).poll_read(cx, buf),
        }
    }
}
impl AsyncWrite for MaybeTlsStream {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        match self.get_mut() {
            Self::Plain(stream) => Pin::new(stream).poll_write(cx, buf),
            Self::Tls(stream) => Pin::new(stream.as_mut()).poll_write(cx, buf),
        }
    }
    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        match self.get_mut() {
            Self::Plain(stream) => Pin::new(stream).poll_flush(cx),
            Self::Tls(stream) => Pin::new(stream.as_mut()).poll_flush(cx),
        }
    }
    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        match self.get_mut() {
            Self::Plain(stream) => Pin::new(stream).poll_shutdown(cx),
            Self::Tls(stream) => Pin::new(stream.as_mut()).poll_shutdown(cx),
        }
    }
}

struct ConnectionStream(TokioIo<MaybeTlsStream>);
impl Connection for ConnectionStream {
    fn connected(&self) -> Connected {
        match self.0.inner() {
            MaybeTlsStream::Plain(_) => Connected::new(),
            MaybeTlsStream::Tls(stream) if stream.get_ref().1.alpn_protocol() == Some(b"h2") => {
                Connected::new().negotiated_h2()
            }
            MaybeTlsStream::Tls(_) => Connected::new(),
        }
    }
}
impl hyper::rt::Read for ConnectionStream {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: hyper::rt::ReadBufCursor<'_>,
    ) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.0).poll_read(cx, buf)
    }
}
impl hyper::rt::Write for ConnectionStream {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        hyper::rt::Write::poll_write(Pin::new(&mut self.0), cx, buf)
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        hyper::rt::Write::poll_flush(Pin::new(&mut self.0), cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        hyper::rt::Write::poll_shutdown(Pin::new(&mut self.0), cx)
    }
}

#[derive(Clone)]
struct HttpOrHttpsConnector {
    http: HttpConnector,
    tls: tokio_rustls::TlsConnector,
    connect_timeout: Duration,
}
impl Service<http::Uri> for HttpOrHttpsConnector {
    type Response = ConnectionStream;
    type Error = Box<dyn std::error::Error + Send + Sync>;
    type Future = Pin<Box<dyn Future<Output = Result<Self::Response, Self::Error>> + Send>>;
    fn poll_ready(&mut self, cx: &mut Context<'_>) -> Poll<Result<(), Self::Error>> {
        self.http.poll_ready(cx).map_err(Into::into)
    }
    fn call(&mut self, uri: http::Uri) -> Self::Future {
        let https = uri
            .scheme_str()
            .is_some_and(|scheme| scheme.eq_ignore_ascii_case("https"));
        let name = uri.host().map(|host| {
            host.trim_start_matches('[')
                .trim_end_matches(']')
                .to_owned()
        });
        let connect = self.http.call(uri);
        let tls = self.tls.clone();
        let timeout = self.connect_timeout;
        Box::pin(async move {
            tokio::time::timeout(timeout, async move {
                let tcp = connect.await?.into_inner();
                let stream = if https {
                    let name = name.ok_or("missing URI host")?;
                    let name = rustls::pki_types::ServerName::try_from(name)?;
                    MaybeTlsStream::Tls(Box::new(tls.connect(name, tcp).await?))
                } else {
                    MaybeTlsStream::Plain(tcp)
                };
                Ok(ConnectionStream(TokioIo::new(stream)))
            })
            .await
            .map_err(|_| -> Self::Error {
                std::io::Error::new(std::io::ErrorKind::TimedOut, "connection timed out").into()
            })?
        })
    }
}

#[derive(Debug, thiserror::Error)]
pub enum ClientError {
    #[error("GraphQL error (status {status}): {}", errors.first().map(|e| e.message.as_str()).unwrap_or("unknown"))]
    GraphQl {
        status: u16,
        errors: Vec<crate::graphql::GraphQlError>,
    },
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
    #[error("TLS validation error: {0}")]
    TlsValidation(String),
    #[error("invalid input: {0}")]
    InvalidInput(String),
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("invalid URI: {0}")]
    InvalidUri(String),
}

pub type BoxByteStream = Pin<Box<dyn Body<Data = Bytes, Error = ClientError> + Send>>;
/// Fully signed request handed to an [`AsyncTransport`].
pub struct TransportRequest {
    pub head: HttpRequestHead,
    pub body: Bytes,
}
/// Response returned by an [`AsyncTransport`]: status/headers plus a streaming body.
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
/// Pluggable HTTP transport used by [`crate::SokoClient`].
///
/// Inject a custom implementation (for example an in-memory S3 mock in tests) with
/// [`crate::SokoClientBuilder::transport`]; the builder otherwise creates a [`HyperTransport`].
/// The client signs requests before calling [`AsyncTransport::send`], so implementations see
/// the final request head and body and must return the raw response head and body stream.
pub trait AsyncTransport: Send + Sync {
    fn send(
        &self,
        req: TransportRequest,
    ) -> Pin<Box<dyn Future<Output = Result<TransportResponse, ClientError>> + Send + '_>>;
}
pub struct HyperTransport {
    client: Client<HttpOrHttpsConnector, Full<Bytes>>,
    request_timeout: Duration,
    /// Maximum silence between two body frames (defaults to `request_timeout`).
    body_idle_timeout: Duration,
}

/// Response body that fails with a transport timeout when no frame arrives for `idle`.
///
/// The deadline restarts after every frame, so arbitrarily large downloads that keep making
/// progress are unaffected, while a stalled (half-open) connection cannot hang its reader.
struct IdleTimeoutBody {
    inner: BoxByteStream,
    idle: Duration,
    sleep: Pin<Box<tokio::time::Sleep>>,
    timed_out: bool,
}

impl IdleTimeoutBody {
    fn new(inner: BoxByteStream, idle: Duration) -> Self {
        Self {
            inner,
            idle,
            sleep: Box::pin(tokio::time::sleep(idle)),
            timed_out: false,
        }
    }
}

impl Body for IdleTimeoutBody {
    type Data = Bytes;
    type Error = ClientError;

    fn poll_frame(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<hyper::body::Frame<Bytes>, ClientError>>> {
        let this = self.get_mut();
        if this.timed_out {
            return Poll::Ready(None);
        }
        match this.inner.as_mut().poll_frame(cx) {
            Poll::Ready(frame) => {
                this.sleep
                    .as_mut()
                    .reset(tokio::time::Instant::now() + this.idle);
                Poll::Ready(frame)
            }
            Poll::Pending => match this.sleep.as_mut().poll(cx) {
                Poll::Ready(()) => {
                    this.timed_out = true;
                    Poll::Ready(Some(Err(ClientError::Transport(
                        "response body timed out".into(),
                    ))))
                }
                Poll::Pending => Poll::Pending,
            },
        }
    }

    fn is_end_stream(&self) -> bool {
        self.timed_out || self.inner.is_end_stream()
    }

    fn size_hint(&self) -> hyper::body::SizeHint {
        self.inner.size_hint()
    }
}
impl HyperTransport {
    #[must_use]
    pub fn new(max_idle_per_host: usize) -> Self {
        // System roots may be empty on machines without a configured trust store.
        Self::with_ca_cert_pem(max_idle_per_host, None).expect("default TLS configuration is valid")
    }

    pub fn with_ca_cert_pem(
        max_idle_per_host: usize,
        ca_pem: Option<&[u8]>,
    ) -> Result<Self, ClientError> {
        Self::with_timeouts(
            max_idle_per_host,
            ca_pem,
            Duration::from_secs(10),
            Duration::from_secs(60),
        )
    }

    pub fn with_timeouts(
        max_idle_per_host: usize,
        ca_pem: Option<&[u8]>,
        connect_timeout: Duration,
        request_timeout: Duration,
    ) -> Result<Self, ClientError> {
        let mut roots = rustls::RootCertStore::empty();
        let native = rustls_native_certs::load_native_certs();
        for cert in native.certs {
            let _ = roots.add(cert);
        }
        if let Some(pem) = ca_pem {
            let certs = CertificateDer::pem_slice_iter(pem)
                .collect::<Result<Vec<_>, _>>()
                .map_err(|e| ClientError::Transport(e.to_string()))?;
            if certs.is_empty() {
                return Err(ClientError::Transport(
                    "CA PEM contains no certificates".into(),
                ));
            }
            for cert in certs {
                roots
                    .add(cert)
                    .map_err(|e| ClientError::Transport(e.to_string()))?;
            }
        }
        let mut config = rustls::ClientConfig::builder_with_provider(Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()
        .map_err(|e| ClientError::Transport(e.to_string()))?
        .with_root_certificates(roots)
        .with_no_client_auth();
        config.alpn_protocols = vec![b"h2".to_vec(), b"http/1.1".to_vec()];
        let mut http = HttpConnector::new();
        http.enforce_http(false);
        http.set_nodelay(true);
        let connector = HttpOrHttpsConnector {
            http,
            tls: tokio_rustls::TlsConnector::from(Arc::new(config)),
            connect_timeout,
        };
        let client = Client::builder(TokioExecutor::new())
            .pool_max_idle_per_host(max_idle_per_host)
            .http2_adaptive_window(true)
            .build(connector);
        Ok(Self {
            client,
            request_timeout,
            body_idle_timeout: request_timeout,
        })
    }

    /// Sets the maximum time between two response-body frames (default: the request timeout).
    #[must_use]
    pub fn with_body_idle_timeout(mut self, idle: Duration) -> Self {
        self.body_idle_timeout = idle;
        self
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
            let response = tokio::time::timeout(self.request_timeout, self.client.request(request))
                .await
                .map_err(|_| ClientError::Transport("request timed out".into()))?
                .map_err(|e| {
                    let mut current: Option<&(dyn std::error::Error + 'static)> = Some(&e);
                    while let Some(error) = current {
                        if error.downcast_ref::<rustls::Error>().is_some()
                            || error
                                .downcast_ref::<std::io::Error>()
                                .and_then(std::io::Error::get_ref)
                                .is_some_and(|inner| {
                                    inner.downcast_ref::<rustls::Error>().is_some()
                                })
                        {
                            return ClientError::TlsValidation(error.to_string());
                        }
                        current = error.source();
                    }
                    ClientError::Transport(e.to_string())
                })?;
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
                body: Box::pin(IdleTimeoutBody::new(
                    Box::pin(body.map_err(|e| ClientError::Transport(e.to_string()))),
                    self.body_idle_timeout,
                )),
            })
        })
    }
}
