use bytes::Bytes;
use hyper::body::{Body, Frame};
use soko_client::{
    AsyncTransport, ClientError, SokoClientBuilder, TransportRequest, TransportResponse,
    cache::CachedClient, download::DownloadOptions, reader::AsyncObjectReader,
};
use soko_s3_core::{
    range_plan::CoalesceConfig,
    types::{AddressingMode, BucketName, EndpointConfig, HttpResponseHead, ObjectKey},
};
use std::{
    collections::VecDeque,
    future::Future,
    pin::Pin,
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    task::{Context, Poll},
};

struct CountingBody {
    frames: VecDeque<Bytes>,
    polls: Arc<AtomicUsize>,
}
impl Body for CountingBody {
    type Data = Bytes;
    type Error = ClientError;
    fn poll_frame(
        mut self: Pin<&mut Self>,
        _: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, ClientError>>> {
        self.polls.fetch_add(1, Ordering::SeqCst);
        Poll::Ready(self.frames.pop_front().map(|frame| Ok(Frame::data(frame))))
    }
}
struct Reply {
    status: u16,
    headers: Vec<(&'static str, &'static str)>,
    frames: VecDeque<Bytes>,
    polls: Arc<AtomicUsize>,
}
fn reply(
    status: u16,
    headers: Vec<(&'static str, &'static str)>,
    frames: &[&'static [u8]],
) -> (Reply, Arc<AtomicUsize>) {
    let polls = Arc::new(AtomicUsize::new(0));
    (
        Reply {
            status,
            headers,
            frames: frames
                .iter()
                .map(|bytes| Bytes::from_static(bytes))
                .collect(),
            polls: polls.clone(),
        },
        polls,
    )
}
fn head(etag: &'static str) -> Reply {
    reply(200, vec![("content-length", "4"), ("etag", etag)], &[]).0
}
struct Mock {
    replies: Mutex<VecDeque<Reply>>,
    calls: Mutex<Vec<TransportRequest>>,
}
impl Mock {
    fn new(replies: Vec<Reply>) -> Arc<Self> {
        Arc::new(Self {
            replies: Mutex::new(replies.into()),
            calls: Mutex::new(Vec::new()),
        })
    }
}
impl AsyncTransport for Mock {
    fn send(
        &self,
        request: TransportRequest,
    ) -> Pin<Box<dyn Future<Output = Result<TransportResponse, ClientError>> + Send + '_>> {
        Box::pin(async move {
            self.calls.lock().unwrap().push(request);
            let reply = self
                .replies
                .lock()
                .unwrap()
                .pop_front()
                .expect("unexpected request");
            Ok(TransportResponse {
                head: HttpResponseHead {
                    status: reply.status,
                    headers: reply
                        .headers
                        .into_iter()
                        .map(|(k, v)| (k.into(), v.into()))
                        .collect(),
                },
                body: Box::pin(CountingBody {
                    frames: reply.frames,
                    polls: reply.polls,
                }),
            })
        })
    }
}
fn client(mock: Arc<Mock>) -> soko_client::SokoClient {
    SokoClientBuilder::new(EndpointConfig {
        endpoint_url: "http://localhost:9000".into(),
        region: "us-east-1".into(),
        addressing: AddressingMode::PathStyle,
    })
    .transport(mock)
    .max_retries(0)
    .build()
    .unwrap()
}
fn bucket() -> BucketName {
    BucketName::new("bucket").unwrap()
}
fn key() -> ObjectKey {
    ObjectKey::new("key").unwrap()
}
fn opts() -> DownloadOptions {
    DownloadOptions {
        parallel_threshold: 0,
        chunk_size: 4,
        concurrency: 1,
        retry_on_etag_change: true,
        max_retries: 2,
        ..Default::default()
    }
}
fn config() -> CoalesceConfig {
    CoalesceConfig {
        gap_bytes: 0,
        max_merged_span_bytes: 4,
        max_overfetch_bytes: 0,
    }
}

#[tokio::test]
async fn unexpected_200_is_not_polled_or_retried_and_destination_survives() {
    let (bad, polls) = reply(200, vec![], &[b"data", b"extra"]);
    let mock = Mock::new(vec![head("\"abc\""), bad]);
    let dir = tempfile::tempdir().unwrap();
    let destination = dir.path().join("output");
    std::fs::write(&destination, b"old").unwrap();
    assert!(
        client(mock.clone())
            .download_file(&bucket(), &key(), &destination, &opts())
            .await
            .is_err()
    );
    assert_eq!(polls.load(Ordering::SeqCst), 0);
    assert_eq!(mock.calls.lock().unwrap().len(), 2);
    assert_eq!(std::fs::read(&destination).unwrap(), b"old");
    assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
}

#[tokio::test]
async fn oversized_206_stops_before_polling_trailing_frames() {
    let (bad, polls) = reply(
        206,
        vec![("content-range", "bytes 0-3/4"), ("etag", "\"abc\"")],
        &[b"data", b"over", b"unread"],
    );
    let mock = Mock::new(vec![head("\"abc\""), bad]);
    let dir = tempfile::tempdir().unwrap();
    let destination = dir.path().join("output");
    std::fs::write(&destination, b"old").unwrap();
    let options = DownloadOptions {
        retry_on_etag_change: false,
        ..opts()
    };
    assert!(
        client(mock.clone())
            .download_file(&bucket(), &key(), &destination, &options)
            .await
            .is_err()
    );
    assert_eq!(polls.load(Ordering::SeqCst), 2);
    assert_eq!(mock.calls.lock().unwrap().len(), 2);
    assert_eq!(std::fs::read(&destination).unwrap(), b"old");
    assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
}

#[tokio::test]
async fn changed_206_validator_retries_with_a_fresh_head() {
    let (mismatch, polls) = reply(
        206,
        vec![("content-range", "bytes 0-3/4"), ("etag", "\"new\"")],
        &[b"new!"],
    );
    let (valid, _) = reply(
        206,
        vec![("content-range", "bytes 0-3/4"), ("etag", "\"new\"")],
        &[b"new!"],
    );
    let mock = Mock::new(vec![head("\"old\""), mismatch, head("\"new\""), valid]);
    let dir = tempfile::tempdir().unwrap();
    let destination = dir.path().join("output");
    std::fs::write(&destination, b"old").unwrap();
    client(mock.clone())
        .download_file(&bucket(), &key(), &destination, &opts())
        .await
        .unwrap();
    assert_eq!(polls.load(Ordering::SeqCst), 0);
    assert_eq!(mock.calls.lock().unwrap().len(), 4);
    assert_eq!(std::fs::read(destination).unwrap(), b"new!");
    assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
}

#[tokio::test]
async fn reader_and_ranged_cache_reject_200_before_polling() {
    let (bad_reader, reader_polls) = reply(200, vec![], &[b"data"]);
    let reader_mock = Mock::new(vec![head("\"abc\""), bad_reader]);
    let reader = AsyncObjectReader::open(client(reader_mock), bucket(), key(), config())
        .await
        .unwrap();
    assert!(reader.read_ranges_batch(&[(0, 4)]).await.is_err());
    assert_eq!(reader_polls.load(Ordering::SeqCst), 0);
    let (bad_cache, cache_polls) = reply(200, vec![], &[b"data"]);
    let cache_mock = Mock::new(vec![bad_cache]);
    let dir = tempfile::tempdir().unwrap();
    let cache = CachedClient::new(client(cache_mock), dir.path().to_owned(), "scope".into());
    assert!(
        cache
            .get_object(&bucket(), &key(), Some((0, 3)))
            .await
            .is_err()
    );
    assert_eq!(cache_polls.load(Ordering::SeqCst), 0);
}
