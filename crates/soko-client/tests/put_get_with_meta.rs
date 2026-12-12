//! Hermetic tests for the metadata-preserving put/upload/get/download APIs, driven through an
//! injected in-memory `AsyncTransport`.

use bytes::Bytes;
use http_body_util::{BodyExt, Full};
use soko_client::{
    AsyncTransport, ClientError, PutObjectOptions, PutObjectOutput, SokoClientBuilder,
    TransportRequest, TransportResponse, download::DownloadOptions, download::DownloadOutcome,
    upload::UploadOptions,
};
use soko_s3_core::types::{
    AddressingMode, BucketName, ETag, EndpointConfig, HttpResponseHead, ObjectKey,
};
use std::{
    collections::VecDeque,
    future::Future,
    pin::Pin,
    sync::{Arc, Mutex},
};

type Reply = (u16, Vec<(&'static str, &'static str)>, &'static [u8]);

#[derive(Default)]
struct Mock {
    replies: Mutex<VecDeque<Reply>>,
    calls: Mutex<Vec<TransportRequest>>,
}

impl Mock {
    fn with(replies: Vec<Reply>) -> Arc<Self> {
        Arc::new(Self {
            replies: Mutex::new(replies.into()),
            calls: Mutex::new(Vec::new()),
        })
    }

    fn header(&self, call: usize, name: &str) -> Option<String> {
        self.calls.lock().unwrap()[call]
            .head
            .headers
            .iter()
            .find(|(key, _)| key.eq_ignore_ascii_case(name))
            .map(|(_, value)| value.clone())
    }
}

impl AsyncTransport for Mock {
    fn send(
        &self,
        req: TransportRequest,
    ) -> Pin<Box<dyn Future<Output = Result<TransportResponse, ClientError>> + Send + '_>> {
        Box::pin(async move {
            self.calls.lock().unwrap().push(req);
            let (status, headers, body) = self
                .replies
                .lock()
                .unwrap()
                .pop_front()
                .expect("unexpected request");
            Ok(TransportResponse {
                head: HttpResponseHead {
                    status,
                    headers: headers
                        .into_iter()
                        .map(|(k, v)| (k.into(), v.into()))
                        .collect(),
                },
                body: Box::pin(Full::new(Bytes::from_static(body)).map_err(|never| match never {})),
            })
        })
    }
}

fn endpoint() -> EndpointConfig {
    EndpointConfig {
        endpoint_url: "http://localhost:9000".into(),
        region: "us-east-1".into(),
        addressing: AddressingMode::PathStyle,
    }
}

fn client(mock: &Arc<Mock>) -> soko_client::SokoClient {
    SokoClientBuilder::new(endpoint())
        .transport(mock.clone())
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

#[tokio::test]
async fn put_object_with_options_sends_headers_and_returns_etag() {
    let mock = Mock::with(vec![(200, vec![("etag", "\"abc123\"")], b"")]);
    let options = PutObjectOptions {
        content_type: Some("application/pdf".into()),
        if_match: Some("\"old\"".into()),
        if_none_match: None,
    };
    let output = client(&mock)
        .put_object_with_options(&bucket(), &key(), Bytes::from_static(b"data"), &options)
        .await
        .unwrap();
    assert_eq!(
        output,
        PutObjectOutput {
            etag: Some(ETag::parse("\"abc123\"").unwrap())
        }
    );
    assert_eq!(
        mock.header(0, "content-type").as_deref(),
        Some("application/pdf")
    );
    assert_eq!(mock.header(0, "if-match").as_deref(), Some("\"old\""));
    assert_eq!(mock.header(0, "if-none-match"), None);
}

#[tokio::test]
async fn put_object_wrapper_sends_no_optional_headers_and_conditional_failure_is_reported() {
    let mock = Mock::with(vec![(200, vec![], b""), (412, vec![], b"")]);
    let client = client(&mock);
    client
        .put_object(&bucket(), &key(), Bytes::from_static(b"data"))
        .await
        .unwrap();
    assert_eq!(mock.header(0, "content-type"), None);
    let output = client
        .put_object_with_options(
            &bucket(),
            &key(),
            Bytes::from_static(b"data"),
            &PutObjectOptions::default(),
        )
        .await;
    assert!(matches!(output, Err(ClientError::S3(error)) if error.status == 412));
}

#[tokio::test]
async fn get_object_with_meta_returns_headers_and_body() {
    let mock = Mock::with(vec![(
        200,
        vec![
            ("content-length", "4"),
            ("etag", "\"abc\""),
            ("content-type", "text/markdown"),
            ("last-modified", "Sun, 06 Nov 1994 08:49:37 GMT"),
        ],
        b"data",
    )]);
    let (meta, body) = client(&mock)
        .get_object_with_meta(&bucket(), &key())
        .await
        .unwrap();
    assert_eq!(body.as_ref(), b"data");
    assert_eq!(meta.status, 200);
    assert_eq!(meta.content_length, Some(4));
    assert_eq!(meta.etag, Some(ETag::parse("\"abc\"").unwrap()));
    assert_eq!(meta.content_type.as_deref(), Some("text/markdown"));
    assert!(meta.last_modified.is_some());
}

#[tokio::test]
async fn head_object_populates_content_type() {
    let mock = Mock::with(vec![(
        200,
        vec![("content-length", "4"), ("content-type", "image/png")],
        b"",
    )]);
    let meta = client(&mock).head_object(&bucket(), &key()).await.unwrap();
    assert_eq!(meta.content_type.as_deref(), Some("image/png"));
}

#[tokio::test]
async fn download_file_with_meta_issues_a_single_head_and_returns_meta() {
    let mock = Mock::with(vec![
        (
            200,
            vec![
                ("content-length", "4"),
                ("etag", "\"abc\""),
                ("content-type", "application/epub+zip"),
            ],
            b"",
        ),
        (200, vec![("etag", "\"abc\"")], b"data"),
    ]);
    let dir = tempfile::tempdir().unwrap();
    let dest = dir.path().join("out");
    let (outcome, meta) = client(&mock)
        .download_file_with_meta(&bucket(), &key(), &dest, &DownloadOptions::default())
        .await
        .unwrap();
    assert_eq!(outcome, DownloadOutcome::Downloaded);
    assert_eq!(meta.content_length, Some(4));
    assert_eq!(meta.etag, Some(ETag::parse("\"abc\"").unwrap()));
    assert_eq!(meta.content_type.as_deref(), Some("application/epub+zip"));
    assert_eq!(std::fs::read(&dest).unwrap(), b"data");
    let methods: Vec<_> = mock
        .calls
        .lock()
        .unwrap()
        .iter()
        .map(|call| call.head.method.clone())
        .collect();
    assert_eq!(methods, vec![http::Method::HEAD, http::Method::GET]);
}

#[tokio::test]
async fn download_file_with_meta_reports_not_modified() {
    let mock = Mock::with(vec![(304, vec![], b"")]);
    let dir = tempfile::tempdir().unwrap();
    let dest = dir.path().join("out");
    let options = DownloadOptions {
        if_none_match: Some("\"abc\"".into()),
        ..DownloadOptions::default()
    };
    let (outcome, meta) = client(&mock)
        .download_file_with_meta(&bucket(), &key(), &dest, &options)
        .await
        .unwrap();
    assert_eq!(outcome, DownloadOutcome::NotModified);
    assert_eq!(meta.status, 304);
    assert!(meta.etag.is_none() && meta.content_type.is_none());
    assert!(!dest.exists());
}

#[tokio::test]
async fn upload_file_with_output_returns_etag_for_single_put() {
    let mock = Mock::with(vec![(200, vec![("etag", "\"deadbeef\"")], b"")]);
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join("src.txt");
    std::fs::write(&src, b"hello").unwrap();
    let options = UploadOptions {
        content_type: Some("text/plain".into()),
        ..UploadOptions::default()
    };
    let output = client(&mock)
        .upload_file_with_output(&src, &bucket(), &key(), &options)
        .await
        .unwrap();
    assert_eq!(output.etag, Some(ETag::parse("\"deadbeef\"").unwrap()));
    assert_eq!(
        mock.header(0, "content-type").as_deref(),
        Some("text/plain")
    );
}

#[tokio::test]
async fn upload_file_with_output_returns_final_etag_for_multipart() {
    let mock = Mock::with(vec![
        (
            200,
            vec![],
            b"<InitiateMultipartUploadResult><Bucket>bucket</Bucket><Key>key</Key><UploadId>up</UploadId></InitiateMultipartUploadResult>",
        ),
        (200, vec![("etag", "\"p1\"")], b""),
        (200, vec![("etag", "\"p2\"")], b""),
        (
            200,
            vec![],
            b"<CompleteMultipartUploadResult><Location>http://localhost:9000/bucket/key</Location><Bucket>bucket</Bucket><Key>key</Key><ETag>\"final-2\"</ETag></CompleteMultipartUploadResult>",
        ),
    ]);
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join("big");
    std::fs::File::create(&src)
        .unwrap()
        .set_len(5_242_880 + 1)
        .unwrap();
    let options = UploadOptions {
        part_size: 5_242_880,
        multipart_threshold: 1,
        concurrency: 1,
        content_type: None,
    };
    let output = client(&mock)
        .upload_file_with_output(&src, &bucket(), &key(), &options)
        .await
        .unwrap();
    assert_eq!(output.etag, Some(ETag::parse("\"final-2\"").unwrap()));
    assert_eq!(mock.calls.lock().unwrap().len(), 4);
}
