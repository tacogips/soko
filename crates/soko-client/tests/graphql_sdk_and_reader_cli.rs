use bytes::Bytes;
use http_body_util::{BodyExt, Full};
use soko_client::{
    AsyncTransport, ClientError, ContentEncoding, GqlGetObjectInput, GqlPutObjectInput,
    ReadOnlyClient, SokoClientBuilder, TransportRequest, TransportResponse,
};
use soko_s3_core::types::{AddressingMode, Credentials, EndpointConfig, HttpResponseHead};
use std::{
    collections::VecDeque,
    future::Future,
    pin::Pin,
    process::Command,
    sync::{Arc, Mutex},
};
#[derive(Default)]
struct Mock {
    calls: Mutex<Vec<TransportRequest>>,
    replies: Mutex<VecDeque<(u16, &'static str)>>,
}
impl AsyncTransport for Mock {
    fn send(
        &self,
        req: TransportRequest,
    ) -> Pin<Box<dyn Future<Output = Result<TransportResponse, ClientError>> + Send + '_>> {
        Box::pin(async move {
            self.calls.lock().unwrap().push(req);
            let (status, body) = self.replies.lock().unwrap().pop_front().unwrap();
            Ok(TransportResponse {
                head: HttpResponseHead {
                    status,
                    headers: vec![],
                },
                body: Box::pin(Full::new(Bytes::from(body)).map_err(|never| match never {})),
            })
        })
    }
}
fn builder(mock: Arc<Mock>) -> SokoClientBuilder {
    SokoClientBuilder::new(EndpointConfig {
        endpoint_url: "http://localhost:9000/base/".into(),
        region: "us-east-1".into(),
        addressing: AddressingMode::PathStyle,
    })
    .transport(mock)
}
fn make_mock(replies: &[(u16, &'static str)]) -> Arc<Mock> {
    Arc::new(Mock {
        calls: Mutex::new(vec![]),
        replies: Mutex::new(replies.iter().copied().collect()),
    })
}
#[tokio::test]
async fn read_guards_reject_all_write_documents_without_network() {
    let mock = make_mock(&[]);
    let client = builder(mock.clone()).read_and_list().build().unwrap();
    let reader = ReadOnlyClient::new(client.clone());
    for (doc, name) in [
        ("# comment\nmutation { deleteBucket(name:\"b\") }", None),
        (
            "query Q { buckets { name } } mutation M { deleteBucket(name:\"b\") }",
            Some("Q"),
        ),
        ("subscription { item }", None),
    ] {
        assert!(matches!(
            client.graphql_query(doc, None, name).await,
            Err(ClientError::InvalidInput(_))
        ));
        assert!(matches!(
            reader.graphql_query(doc, None, name).await,
            Err(ClientError::InvalidInput(_))
        ));
    }
    assert!(matches!(
        client
            .graphql_mutate("mutation { deleteBucket(name:\"b\") }", None, None)
            .await,
        Err(ClientError::CapabilityDenied(_))
    ));
    assert!(mock.calls.lock().unwrap().is_empty());
}
#[tokio::test]
async fn signed_query_retries_and_keeps_uint64_values() {
    let mock = make_mock(&[
        (503, "{}"),
        (
            200,
            r#"{"data":{"object":{"bucket":"b","key":"k","size":2147483648,"etag":"e","lastModified":"now","contentType":"text/plain","userMeta":[],"encoding":"UTF8","byteLength":1,"content":"x"}}}"#,
        ),
    ]);
    let client = builder(mock.clone())
        .credentials(Credentials {
            access_key_id: "test-access".into(),
            secret_access_key: "test-secret".into(),
            session_token: None,
        })
        .build()
        .unwrap();
    let result = client
        .graphql_get_object(
            "b",
            "k",
            &GqlGetObjectInput {
                encoding: ContentEncoding::Utf8,
                offset: Some(2147483648),
                length: Some(1),
            },
        )
        .await
        .unwrap()
        .unwrap();
    assert_eq!(result.size, 2147483648);
    let calls = mock.calls.lock().unwrap();
    assert_eq!(calls.len(), 2);
    assert_eq!(calls[0].head.uri, "http://localhost:9000/base/graphql");
    assert!(
        calls[0]
            .head
            .headers
            .iter()
            .any(|(k, _)| k.eq_ignore_ascii_case("x-amz-content-sha256"))
    );
    let body: serde_json::Value = serde_json::from_slice(&calls[0].body).unwrap();
    assert!(body["query"].as_str().unwrap().contains("$offset:UInt64"));
    assert_eq!(body["variables"]["offset"], 2147483648_u64);
}
#[tokio::test]
async fn mutation_is_never_retried_and_encodings_are_exact() {
    let mock = make_mock(&[(500, r#"{"errors":[{"message":"failed"}]}"#)]);
    let client = builder(mock.clone()).build().unwrap();
    assert!(
        client
            .graphql_mutate("mutation { deleteBucket(name:\"b\") }", None, None)
            .await
            .is_err()
    );
    assert_eq!(mock.calls.lock().unwrap().len(), 1);
    let mock = make_mock(&[(
        200,
        r#"{"data":{"putObject":{"bucket":"b","key":"k","size":2,"etag":"e","lastModified":"now","contentType":"x","userMeta":[]}}}"#,
    )]);
    let client = builder(mock.clone()).build().unwrap();
    let input = GqlPutObjectInput {
        content: Bytes::from_static(&[0xff, 0]),
        encoding: ContentEncoding::Base64,
        content_type: None,
        user_meta: vec![],
    };
    client.graphql_put_object("b", "k", &input).await.unwrap();
    {
        let calls = mock.calls.lock().unwrap();
        let body: serde_json::Value = serde_json::from_slice(&calls[0].body).unwrap();
        assert_eq!(body["variables"]["content"], "/wA=");
        assert_eq!(body["variables"]["encoding"], "BASE64");
    }
    let invalid = GqlPutObjectInput {
        encoding: ContentEncoding::Utf8,
        ..input
    };
    assert!(matches!(
        client.graphql_put_object("b", "k", &invalid).await,
        Err(ClientError::InvalidInput(_))
    ));
    assert_eq!(mock.calls.lock().unwrap().len(), 1);
}
#[test]
fn reader_rejects_writes_and_mutations_before_http() {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let endpoint = format!("http://{}", listener.local_addr().unwrap());
    for args in [
        vec!["put", "x", "s3://b/k"],
        vec!["rm", "s3://b/k"],
        vec!["mb", "b"],
        vec!["rb", "b"],
        vec!["presign", "s3://b/k", "--method", "PUT"],
        vec!["presign", "s3://b/k", "--method", "DELETE"],
        vec!["gql", "query", "subscription { item }"],
        vec!["gql", "create-bucket", "b"],
        vec!["gql", "delete-bucket", "b"],
        vec!["gql", "put", "s3://b/k", "--data", "hi"],
        vec!["gql", "delete", "s3://b/k"],
        vec!["gql", "mutate", "mutation { deleteBucket(name:\"b\") }"],
        vec![
            "gql",
            "query",
            "# comment\nmutation { deleteBucket(name:\"b\") }",
        ],
        vec![
            "gql",
            "query",
            "query Q { buckets { name } } mutation M { deleteBucket(name:\"b\") }",
            "--operation-name",
            "Q",
        ],
    ] {
        let status = Command::new(env!("CARGO_BIN_EXE_soko-reader"))
            .args(["--endpoint", &endpoint])
            .args(&args)
            .output()
            .unwrap()
            .status;
        assert_eq!(status.code(), Some(2), "{args:?}");
    }
    assert!(matches!(listener.accept(), Err(e) if e.kind() == std::io::ErrorKind::WouldBlock));
}
#[test]
fn binary_help_exposes_expected_commands() {
    let reader = Command::new(env!("CARGO_BIN_EXE_soko-reader"))
        .arg("--help")
        .output()
        .unwrap();
    let full = Command::new(env!("CARGO_BIN_EXE_soko"))
        .arg("--help")
        .output()
        .unwrap();
    let reader = String::from_utf8(reader.stdout).unwrap();
    let full = String::from_utf8(full.stdout).unwrap();
    assert!(reader.contains("bench-read"));
    assert!(
        !reader
            .lines()
            .any(|line| line.trim_start().starts_with("put "))
    );
    assert!(
        full.lines()
            .any(|line| line.trim_start().starts_with("put "))
    );
}

#[tokio::test]
async fn typed_read_and_write_fields_round_trip() {
    let bucket = r#"{"name":"bucket","kind":"native","readOnly":false,"publicRead":false,"createdAt":"now"}"#;
    let meta = r#"{"bucket":"bucket","key":"key","size":2147483648,"etag":"e","lastModified":"now","contentType":"text/plain","userMeta":[]}"#;
    let replies = vec![
        format!(r#"{{"data":{{"buckets":[{bucket}]}}}}"#),
        format!(r#"{{"data":{{"bucket":{bucket}}}}}"#),
        r#"{"data":{"objects":{"bucket":"bucket","prefix":null,"delimiter":null,"maxKeys":1000,"isTruncated":false,"nextContinuationToken":null,"objects":[],"commonPrefixes":[]}}}"#.into(),
        format!(r#"{{"data":{{"headObject":{meta}}}}}"#),
        format!(r#"{{"data":{{"createBucket":{bucket}}}}}"#),
        r#"{"data":{"deleteBucket":true}}"#.into(),
        r#"{"data":{"deleteObject":true}}"#.into(),
        r#"{"data":{"bucket":null}}"#.into(),
    ];
    let replies: Vec<(u16, &'static str)> = replies
        .into_iter()
        .map(|v| (200, Box::leak(v.into_boxed_str()) as &'static str))
        .collect();
    let mock = make_mock(&replies);
    let client = builder(mock.clone()).build().unwrap();
    assert_eq!(
        client.graphql_list_buckets().await.unwrap()[0].name,
        "bucket"
    );
    assert!(client.graphql_bucket("bucket").await.unwrap().is_some());
    assert!(
        client
            .graphql_list_objects("bucket", &Default::default())
            .await
            .unwrap()
            .objects
            .is_empty()
    );
    assert_eq!(
        client
            .graphql_head_object("bucket", "key")
            .await
            .unwrap()
            .unwrap()
            .size,
        2147483648
    );
    assert_eq!(
        client
            .graphql_create_bucket("bucket", false)
            .await
            .unwrap()
            .name,
        "bucket"
    );
    assert!(client.graphql_delete_bucket("bucket").await.unwrap());
    assert!(client.graphql_delete_object("bucket", "key").await.unwrap());
    client
        .graphql_query(
            "query { bucket(name: \"mutation\") { name } } # mutation",
            None,
            None,
        )
        .await
        .unwrap();
    assert_eq!(mock.calls.lock().unwrap().len(), 8);
}

#[test]
fn malformed_graphql_base64_response_is_runtime_error() {
    use std::io::{Read, Write};
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let endpoint = format!("http://{}", listener.local_addr().unwrap());
    let server = std::thread::spawn(move || {
        let (mut socket, _) = listener.accept().unwrap();
        let mut request = [0u8; 4096];
        let _ = socket.read(&mut request).unwrap();
        let body = r#"{"data":{"object":{"bucket":"bucket","key":"key","size":1,"etag":"e","lastModified":"now","contentType":"application/octet-stream","userMeta":[],"encoding":"BASE64","byteLength":1,"content":"!!!not-base64!!!"}}}"#;
        write!(socket, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", body.len(), body).unwrap();
    });
    let result = Command::new(env!("CARGO_BIN_EXE_soko-reader"))
        .args([
            "--endpoint",
            &endpoint,
            "gql",
            "get",
            "s3://bucket/key",
            "--encoding",
            "base64",
        ])
        .output()
        .unwrap();
    server.join().unwrap();
    assert_eq!(result.status.code(), Some(1));
    assert!(result.stdout.is_empty());
    assert!(!result.stderr.is_empty());
}

#[tokio::test]
async fn execute_selects_operation_without_weakening_read_only_query() {
    let document = "query Q { buckets { name } } mutation M { deleteBucket(name: \"bucket\") }";
    let mock = make_mock(&[(503, "{}"), (200, r#"{"data":{"buckets":[]}}"#)]);
    let client = builder(mock.clone()).read_and_list().build().unwrap();
    let response = client
        .graphql_execute(document, None, Some("Q"))
        .await
        .unwrap();
    assert_eq!(response.data.unwrap()["buckets"], serde_json::json!([]));
    assert_eq!(mock.calls.lock().unwrap().len(), 2);

    let mock = make_mock(&[]);
    let client = builder(mock.clone()).read_and_list().build().unwrap();
    let reader = ReadOnlyClient::new(client.clone());
    assert!(matches!(
        client.graphql_execute(document, None, Some("M")).await,
        Err(ClientError::CapabilityDenied(_))
    ));
    assert!(matches!(
        client.graphql_query(document, None, Some("Q")).await,
        Err(ClientError::InvalidInput(_))
    ));
    assert!(matches!(
        reader.graphql_query(document, None, Some("Q")).await,
        Err(ClientError::InvalidInput(_))
    ));
    assert!(matches!(
        client
            .graphql_execute("subscription S { item }", None, Some("S"))
            .await,
        Err(ClientError::InvalidInput(_))
    ));
    assert!(mock.calls.lock().unwrap().is_empty());

    let mock = make_mock(&[(500, r#"{"errors":[{"message":"failed"}]}"#)]);
    let client = builder(mock.clone()).build().unwrap();
    assert!(
        client
            .graphql_execute(document, None, Some("M"))
            .await
            .is_err()
    );
    assert_eq!(mock.calls.lock().unwrap().len(), 1);
}
