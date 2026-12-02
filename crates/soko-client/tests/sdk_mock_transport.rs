use bytes::Bytes;
use http_body_util::{BodyExt, Full};
use soko_client::{
    AsyncTransport, ClientError, SokoClientBuilder, TransportRequest, TransportResponse,
    cache::CachedClient, download::DownloadOptions,
};
use soko_s3_core::types::{
    AddressingMode, BucketName, EndpointConfig, HttpResponseHead, ObjectKey,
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
fn bucket() -> BucketName {
    BucketName::new("bucket").unwrap()
}
fn key() -> ObjectKey {
    ObjectKey::new("key").unwrap()
}
fn head() -> Reply {
    (200, vec![("content-length", "4"), ("etag", "\"abc\"")], b"")
}

#[tokio::test]
async fn read_only_denies_mutations_without_transport() {
    let mock = Mock::with(vec![]);
    let client = SokoClientBuilder::new(endpoint())
        .transport(mock.clone())
        .read_only()
        .build()
        .unwrap();
    assert!(matches!(
        client
            .put_object(&bucket(), &key(), Bytes::from_static(b"data"))
            .await,
        Err(ClientError::CapabilityDenied(_))
    ));
    assert!(matches!(
        client.delete_object(&bucket(), &key()).await,
        Err(ClientError::CapabilityDenied(_))
    ));
    assert!(matches!(
        client.create_bucket(&bucket()).await,
        Err(ClientError::CapabilityDenied(_))
    ));
    assert!(mock.calls.lock().unwrap().is_empty());
}

#[tokio::test]
async fn head_errors_are_parsed_without_xml_body() {
    let mock = Mock::with(vec![
        (404, vec![], b""),
        (403, vec![], b""),
        (304, vec![], b""),
    ]);
    let client = SokoClientBuilder::new(endpoint())
        .transport(mock)
        .build()
        .unwrap();
    assert!(
        matches!(client.head_object(&bucket(), &key()).await, Err(ClientError::S3(error)) if error.status == 404)
    );
    assert!(
        matches!(client.head_bucket(&bucket()).await, Err(ClientError::S3(error)) if error.status == 403)
    );
    assert!(matches!(
        client.head_object(&bucket(), &key()).await,
        Err(ClientError::NotModified304)
    ));
}

#[tokio::test]
async fn cache_revalidates_and_returns_cached_data_on_304() {
    let mock = Mock::with(vec![
        (200, vec![("etag", "\"abc\"")], b"data"),
        (304, vec![], b""),
    ]);
    let client = SokoClientBuilder::new(endpoint())
        .transport(mock.clone())
        .build()
        .unwrap();
    let dir = tempfile::tempdir().unwrap();
    let cache = CachedClient::new(client, dir.path().to_owned(), "scope".into());
    assert_eq!(
        cache.get_object(&bucket(), &key(), None).await.unwrap(),
        "data"
    );
    assert_eq!(
        cache.get_object(&bucket(), &key(), None).await.unwrap(),
        "data"
    );
    let calls = mock.calls.lock().unwrap();
    assert!(
        calls[1]
            .head
            .headers
            .iter()
            .any(|(k, v)| k.eq_ignore_ascii_case("if-none-match") && v == "\"abc\"")
    );
}

#[tokio::test]
async fn download_rejects_200_chunks_and_preserves_destination() {
    let mock = Mock::with(vec![head(), (200, vec![], b"data")]);
    let client = SokoClientBuilder::new(endpoint())
        .transport(mock)
        .build()
        .unwrap();
    let dir = tempfile::tempdir().unwrap();
    let dest = dir.path().join("output");
    std::fs::write(&dest, b"old").unwrap();
    let opts = DownloadOptions {
        parallel_threshold: 0,
        chunk_size: 4,
        concurrency: 1,
        retry_on_etag_change: false,
        ..Default::default()
    };
    assert!(
        client
            .download_file(&bucket(), &key(), &dest, &opts)
            .await
            .is_err()
    );
    assert_eq!(std::fs::read(&dest).unwrap(), b"old");
    assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
}

#[tokio::test]
async fn download_retries_precondition_and_atomically_replaces() {
    let mock = Mock::with(vec![
        head(),
        (412, vec![], b""),
        head(),
        (
            206,
            vec![("content-range", "bytes 0-3/4"), ("etag", "\"abc\"")],
            b"data",
        ),
    ]);
    let client = SokoClientBuilder::new(endpoint())
        .transport(mock)
        .max_retries(0)
        .build()
        .unwrap();
    let dir = tempfile::tempdir().unwrap();
    let dest = dir.path().join("output");
    std::fs::write(&dest, b"old").unwrap();
    let opts = DownloadOptions {
        parallel_threshold: 0,
        chunk_size: 4,
        concurrency: 1,
        max_retries: 1,
        ..Default::default()
    };
    client
        .download_file(&bucket(), &key(), &dest, &opts)
        .await
        .unwrap();
    assert_eq!(std::fs::read(&dest).unwrap(), b"data");
    assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
}

#[tokio::test]
async fn reader_coalesces_ranges_and_preserves_order_and_duplicates() {
    use soko_client::reader::AsyncObjectReader;
    use soko_s3_core::range_plan::CoalesceConfig;
    let mock = Mock::with(vec![
        head(),
        (
            206,
            vec![("content-range", "bytes 0-3/4"), ("etag", "\"abc\"")],
            b"abcd",
        ),
    ]);
    let client = SokoClientBuilder::new(endpoint())
        .transport(mock.clone())
        .build()
        .unwrap();
    let reader = AsyncObjectReader::open(
        client,
        bucket(),
        key(),
        CoalesceConfig {
            gap_bytes: 1,
            max_merged_span_bytes: 4,
            max_overfetch_bytes: 1,
        },
    )
    .await
    .unwrap();
    let result = reader
        .read_ranges_batch(&[(2, 2), (0, 2), (2, 2)])
        .await
        .unwrap();
    assert_eq!(
        result,
        vec![
            Bytes::from_static(b"cd"),
            Bytes::from_static(b"ab"),
            Bytes::from_static(b"cd")
        ]
    );
    let calls = mock.calls.lock().unwrap();
    assert_eq!(calls.len(), 2);
    assert!(
        calls[1]
            .head
            .headers
            .iter()
            .any(|(k, v)| k.eq_ignore_ascii_case("if-match") && v == "\"abc\"")
    );
}

#[tokio::test]
async fn embedded_complete_error_aborts_multipart() {
    use soko_client::upload::UploadOptions;
    let mock = Mock::with(vec![
        (200, vec![], b"<InitiateMultipartUploadResult><Bucket>bucket</Bucket><Key>key</Key><UploadId>upload</UploadId></InitiateMultipartUploadResult>"),
        (200, vec![("etag", "\"abc\"")], b""),
        (200, vec![], b"<Error><Code>InternalError</Code><Message>failed</Message></Error>"),
        (204, vec![], b""),
    ]);
    let client = SokoClientBuilder::new(endpoint())
        .transport(mock.clone())
        .max_retries(0)
        .build()
        .unwrap();
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join("source");
    std::fs::write(&src, b"data").unwrap();
    let options = UploadOptions {
        multipart_threshold: 0,
        ..Default::default()
    };
    assert!(
        client
            .upload_file(&src, &bucket(), &key(), &options)
            .await
            .is_err()
    );
    let calls = mock.calls.lock().unwrap();
    assert_eq!(calls.len(), 4);
    assert_eq!(calls[3].head.method, http::Method::DELETE);
    assert!(calls[3].head.uri.contains("uploadId=upload"));
}

#[tokio::test]
async fn not_modified_does_not_replace_destination() {
    let mock = Mock::with(vec![(304, vec![], b"")]);
    let client = SokoClientBuilder::new(endpoint())
        .transport(mock)
        .build()
        .unwrap();
    let dir = tempfile::tempdir().unwrap();
    let dest = dir.path().join("object");
    std::fs::write(&dest, b"old").unwrap();
    let options = DownloadOptions {
        if_none_match: Some("\"abc\"".into()),
        ..Default::default()
    };
    assert!(matches!(
        client
            .download_file(&bucket(), &key(), &dest, &options)
            .await
            .unwrap(),
        soko_client::download::DownloadOutcome::NotModified
    ));
    assert_eq!(std::fs::read(&dest).unwrap(), b"old");
}

#[tokio::test]
async fn download_assembles_valid_chunks() {
    let mock = Mock::with(vec![
        head(),
        (
            206,
            vec![("content-range", "bytes 0-1/4"), ("etag", "\"abc\"")],
            b"ab",
        ),
        (
            206,
            vec![("content-range", "bytes 2-3/4"), ("etag", "\"abc\"")],
            b"cd",
        ),
    ]);
    let client = SokoClientBuilder::new(endpoint())
        .transport(mock)
        .build()
        .unwrap();
    let dir = tempfile::tempdir().unwrap();
    let dest = dir.path().join("object");
    let options = DownloadOptions {
        parallel_threshold: 0,
        chunk_size: 2,
        concurrency: 1,
        ..Default::default()
    };
    client
        .download_file(&bucket(), &key(), &dest, &options)
        .await
        .unwrap();
    assert_eq!(std::fs::read(&dest).unwrap(), b"abcd");
}

#[tokio::test]
async fn signed_put_hashes_its_actual_body() {
    use soko_s3_core::types::{Credentials, Timestamp};
    let mock = Mock::with(vec![(200, vec![], b"")]);
    let client = SokoClientBuilder::new(endpoint())
        .transport(mock.clone())
        .credentials(Credentials {
            access_key_id: "test-key".into(),
            secret_access_key: "test-secret".into(),
            session_token: None,
        })
        .clock(Arc::new(|| Timestamp(1_700_000_000)))
        .build()
        .unwrap();
    client
        .put_object(&bucket(), &key(), Bytes::from_static(b"data"))
        .await
        .unwrap();
    let calls = mock.calls.lock().unwrap();
    assert!(calls[0].head.headers.iter().any(|(name, value)| {
        name.eq_ignore_ascii_case("x-amz-content-sha256")
            && value == "3a6eb0790f39ac87c94f3856b2dd2c5d110e6811602261a9a923d3bb23adc8b7"
    }));
    assert!(
        calls[0]
            .head
            .headers
            .iter()
            .any(|(name, _)| name.eq_ignore_ascii_case("authorization"))
    );
}

#[tokio::test]
async fn prefetch_tail_reuses_cached_suffix() {
    use soko_client::reader::AsyncObjectReader;
    use soko_s3_core::range_plan::CoalesceConfig;
    let mock = Mock::with(vec![
        head(),
        (
            206,
            vec![("content-range", "bytes 1-3/4"), ("etag", "\"abc\"")],
            b"bcd",
        ),
    ]);
    let client = SokoClientBuilder::new(endpoint())
        .transport(mock.clone())
        .build()
        .unwrap();
    let mut reader = AsyncObjectReader::open(
        client,
        bucket(),
        key(),
        CoalesceConfig {
            gap_bytes: 0,
            max_merged_span_bytes: 4,
            max_overfetch_bytes: 0,
        },
    )
    .await
    .unwrap();
    assert_eq!(reader.prefetch_tail(3).await.unwrap(), "bcd");
    assert_eq!(reader.prefetch_tail(2).await.unwrap(), "cd");
    assert_eq!(mock.calls.lock().unwrap().len(), 2);
}

#[tokio::test]
async fn cache_isolated_by_scope_and_endpoint() {
    let mock = Mock::with(vec![
        (200, vec![("etag", "\"one\"")], b"one"),
        (200, vec![("etag", "\"two\"")], b"two"),
        (200, vec![("etag", "\"three\"")], b"three"),
    ]);
    let dir = tempfile::tempdir().unwrap();
    let first = SokoClientBuilder::new(endpoint())
        .transport(mock.clone())
        .build()
        .unwrap();
    let mut other_endpoint = endpoint();
    other_endpoint.endpoint_url = "http://localhost:9001".into();
    let second = SokoClientBuilder::new(other_endpoint)
        .transport(mock.clone())
        .build()
        .unwrap();
    let a = CachedClient::new(first.clone(), dir.path().to_owned(), "scope-a".into());
    let b = CachedClient::new(first, dir.path().to_owned(), "scope-b".into());
    let c = CachedClient::new(second, dir.path().to_owned(), "scope-a".into());
    assert_eq!(a.get_object(&bucket(), &key(), None).await.unwrap(), "one");
    assert_eq!(b.get_object(&bucket(), &key(), None).await.unwrap(), "two");
    assert_eq!(
        c.get_object(&bucket(), &key(), None).await.unwrap(),
        "three"
    );
    assert!(mock.calls.lock().unwrap().iter().all(|call| {
        !call
            .head
            .headers
            .iter()
            .any(|(name, _)| name.eq_ignore_ascii_case("if-none-match"))
    }));
}

#[tokio::test]
async fn multipart_scales_part_size_beyond_ten_thousand_parts() {
    use soko_client::upload::UploadOptions;
    let mock = Mock::with(vec![(200, vec![], b"<InitiateMultipartUploadResult><Bucket>bucket</Bucket><Key>key</Key><UploadId>upload</UploadId></InitiateMultipartUploadResult>"), (400, vec![], b"<Error><Code>InvalidRequest</Code></Error>"), (204, vec![], b"")]);
    let client = SokoClientBuilder::new(endpoint())
        .transport(mock.clone())
        .max_retries(0)
        .build()
        .unwrap();
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join("sparse");
    let file = std::fs::File::create(&src).unwrap();
    file.set_len(5_242_880_u64 * 10_000 + 1).unwrap();
    let options = UploadOptions {
        part_size: 5_242_880,
        multipart_threshold: 1,
        concurrency: 1,
        content_type: None,
    };
    assert!(
        client
            .upload_file(&src, &bucket(), &key(), &options)
            .await
            .is_err()
    );
    let calls = mock.calls.lock().unwrap();
    assert_eq!(calls[1].body.len(), 5_242_881);
    assert_eq!(calls[2].head.method, http::Method::DELETE);
}

#[test]
fn presigned_request_respects_expiry_and_future_skew() {
    use soko_s3_core::{
        sigv4::verify_request,
        types::{BucketScope, Capabilities, Credentials, HttpRequestHead, KeyEntry, Timestamp},
    };
    let credentials = Credentials {
        access_key_id: "test-key".into(),
        secret_access_key: "test-secret".into(),
        session_token: None,
    };
    let client = SokoClientBuilder::new(endpoint())
        .credentials(credentials)
        .clock(Arc::new(|| Timestamp(1_700_000_000)))
        .build()
        .unwrap();
    let uri = client
        .presign_url(http::Method::GET, &bucket(), &key(), 3600)
        .unwrap();
    let head = HttpRequestHead {
        method: http::Method::GET,
        uri,
        headers: vec![("host".into(), "localhost:9000".into())],
    };
    let entry = KeyEntry {
        access_key_id: "test-key".into(),
        secret_access_key: "test-secret".into(),
        caps: Capabilities {
            can_read: true,
            ..Capabilities::default()
        },
        scope: BucketScope::All,
    };
    let verify = |now| {
        verify_request(
            &head,
            "us-east-1",
            Timestamp(now),
            false,
            false,
            false,
            |_| Some(&entry),
        )
        .is_ok()
    };
    assert!(verify(1_700_001_800));
    assert!(verify(1_699_999_100));
    assert!(!verify(1_699_999_099));
    assert!(!verify(1_700_003_601));
    assert!(
        client
            .presign_url(http::Method::GET, &bucket(), &key(), 0)
            .is_err()
    );
    assert!(
        client
            .presign_url(http::Method::GET, &bucket(), &key(), 604_801)
            .is_err()
    );
}

#[tokio::test]
async fn sdk_operations_send_expected_methods_paths_headers_and_bodies() {
    let mock = Mock::with(vec![
        (200, vec![], b"bucket-list"),
        (200, vec![], b"object-list"),
        (200, vec![], b""),
        (200, vec![], b""),
        (204, vec![], b""),
        (200, vec![], b"streamed"),
        (200, vec![], b""),
        (204, vec![], b""),
        (200, vec![], b"deleted"),
        (200, vec![], b"copied"),
    ]);
    let client = SokoClientBuilder::new(endpoint())
        .transport(mock.clone())
        .build()
        .unwrap();
    assert_eq!(client.list_buckets().await.unwrap(), "bucket-list");
    assert_eq!(
        client.list_objects_v2(&bucket(), "a b").await.unwrap(),
        "object-list"
    );
    client.head_bucket(&bucket()).await.unwrap();
    client.create_bucket(&bucket()).await.unwrap();
    client.delete_bucket(&bucket()).await.unwrap();
    assert_eq!(
        client
            .get_object_stream(&bucket(), &key())
            .await
            .unwrap()
            .bytes()
            .await
            .unwrap()
            .1,
        "streamed"
    );
    client
        .put_object(&bucket(), &key(), Bytes::from_static(b"payload"))
        .await
        .unwrap();
    client.delete_object(&bucket(), &key()).await.unwrap();
    assert_eq!(
        client
            .delete_objects(&bucket(), vec!["key".into()])
            .await
            .unwrap(),
        "deleted"
    );
    let source = ObjectKey::new("space key").unwrap();
    assert_eq!(
        client
            .copy_object(&bucket(), &source, &bucket(), &key())
            .await
            .unwrap(),
        "copied"
    );
    let calls = mock.calls.lock().unwrap();
    let expected = [
        (http::Method::GET, "/"),
        (http::Method::GET, "/bucket?list-type=2&prefix=a%20b"),
        (http::Method::HEAD, "/bucket"),
        (http::Method::PUT, "/bucket"),
        (http::Method::DELETE, "/bucket"),
        (http::Method::GET, "/bucket/key"),
        (http::Method::PUT, "/bucket/key"),
        (http::Method::DELETE, "/bucket/key"),
        (http::Method::POST, "/bucket?delete"),
        (http::Method::PUT, "/bucket/key"),
    ];
    for (call, (method, path)) in calls.iter().zip(expected) {
        assert_eq!(call.head.method, method);
        assert_eq!(call.head.uri, format!("http://localhost:9000{path}"));
    }
    assert_eq!(calls[6].body, "payload");
    let xml = std::str::from_utf8(&calls[8].body).unwrap();
    assert_eq!(
        soko_s3_core::xml::parse_delete_objects_request_xml(xml)
            .unwrap()
            .keys,
        vec!["key"]
    );
    use base64::Engine;
    use md5::{Digest, Md5};
    let digest = base64::engine::general_purpose::STANDARD.encode(Md5::digest(&calls[8].body));
    assert!(
        calls[8]
            .head
            .headers
            .iter()
            .any(|(name, value)| name.eq_ignore_ascii_case("content-md5") && value == &digest)
    );
    assert!(calls[9].head.headers.iter().any(|(name, value)| {
        name.eq_ignore_ascii_case("x-amz-copy-source") && value == "/bucket/space%20key"
    }));
}
