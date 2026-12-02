use bytes::Bytes;
use http::{Method, Request, StatusCode};
use http_body_util::BodyExt;
use hyper::{
    body::{Body, Frame},
    client::conn::http1,
};
use hyper_util::rt::TokioIo;
use sha2::{Digest, Sha256};
use soko_s3_core::{
    sigv4::{PayloadHashMode, sign_request},
    types::{Credentials, HttpRequestHead, Timestamp},
};
use soko_server::{config::ServerConfig, server::start_server_with_clock};
use soko_storage::{MultipartPartInput, StorageConfig, StorageEngine, StorageError};
use std::{
    collections::VecDeque,
    convert::Infallible,
    future::Future,
    pin::Pin,
    sync::Arc,
    task::{Context, Poll},
    time::Duration,
};

struct DelayedFrames {
    frames: VecDeque<Bytes>,
    delay: Pin<Box<tokio::time::Sleep>>,
}
impl Body for DelayedFrames {
    type Data = Bytes;
    type Error = Infallible;
    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, Infallible>>> {
        if self.frames.is_empty() {
            return Poll::Ready(None);
        }
        if self.delay.as_mut().poll(cx).is_pending() {
            return Poll::Pending;
        }
        let frame = self.frames.pop_front().map(|bytes| Ok(Frame::data(bytes)));
        self.delay
            .as_mut()
            .reset(tokio::time::Instant::now() + Duration::from_millis(15));
        Poll::Ready(frame)
    }
}
fn request(addr: std::net::SocketAddr, path: &str, expected: &[u8]) -> Request<DelayedFrames> {
    let mut head = HttpRequestHead {
        method: Method::PUT,
        uri: path.into(),
        headers: vec![("host".into(), addr.to_string())],
    };
    sign_request(
        &mut head,
        &Credentials {
            access_key_id: "example".into(),
            secret_access_key: "example-secret".into(),
            session_token: None,
        },
        "us-east-1",
        &PayloadHashMode::ExactSha256(hex::encode(Sha256::digest(expected))),
        Timestamp(1_445_412_480),
    )
    .expect("sign");
    let mut builder = Request::builder().method(Method::PUT).uri(path);
    for (name, value) in head.headers {
        builder = builder.header(name, value);
    }
    builder
        .body(DelayedFrames {
            frames: [b"aa".as_slice(), b"bb", b"cc", b"dd"]
                .into_iter()
                .map(Bytes::copy_from_slice)
                .collect(),
            delay: Box::pin(tokio::time::sleep(Duration::from_millis(15))),
        })
        .expect("request")
}

#[tokio::test]
async fn multi_frame_upload_preserves_ownership_errors() {
    let dir = tempfile::tempdir().expect("temporary directory");
    let engine =
        Arc::new(StorageEngine::open(StorageConfig::new(dir.path().into())).expect("storage"));
    engine.create_bucket("photos", false).expect("bucket");
    engine.create_bucket("other", false).expect("bucket");
    let id = engine
        .create_multipart_upload(
            "photos",
            "item",
            "application/octet-stream".into(),
            Default::default(),
        )
        .expect("upload");
    let mut config = ServerConfig {
        listen: "127.0.0.1:0".parse().expect("address"),
        ..ServerConfig::default()
    };
    config.add_bootstrap_key("example".into(), "example-secret".into());
    let server = start_server_with_clock(
        config,
        engine.clone(),
        Arc::new(|| Timestamp(1_445_412_480)),
    )
    .await
    .expect("server");
    for (path, expected, code, digest) in [
        (
            format!("/other/item?partNumber=1&uploadId={id}"),
            StatusCode::NOT_FOUND,
            "NoSuchUpload",
            b"aabbccdd".as_slice(),
        ),
        (
            format!("/photos/wrong?partNumber=1&uploadId={id}"),
            StatusCode::NOT_FOUND,
            "NoSuchUpload",
            b"aabbccdd".as_slice(),
        ),
        (
            "/photos/item?partNumber=1&uploadId=unknown".into(),
            StatusCode::NOT_FOUND,
            "NoSuchUpload",
            b"aabbccdd".as_slice(),
        ),
        (
            format!("/photos/item?partNumber=1&uploadId={id}"),
            StatusCode::BAD_REQUEST,
            "XAmzContentSHA256Mismatch",
            b"different".as_slice(),
        ),
    ] {
        let stream = tokio::net::TcpStream::connect(server.addr)
            .await
            .expect("connect");
        let (mut client, connection) = http1::handshake(TokioIo::new(stream))
            .await
            .expect("handshake");
        let task = tokio::spawn(connection);
        let response = tokio::time::timeout(
            Duration::from_secs(5),
            client.send_request(request(server.addr, &path, digest)),
        )
        .await
        .expect("timeout")
        .expect("request");
        assert_eq!(response.status(), expected);
        let body = response
            .into_body()
            .collect()
            .await
            .expect("body")
            .to_bytes();
        let error = soko_s3_core::xml::parse_error_xml(
            expected.as_u16(),
            std::str::from_utf8(&body).expect("UTF-8"),
        )
        .expect("error XML");
        assert_eq!(error.code, code);
        drop(client);
        let _ = task.await;
    }
    let result = engine.complete_multipart_upload(
        "photos",
        "item",
        &id,
        &[MultipartPartInput {
            part_number: 1,
            etag: format!("\"{}\"", hex::encode(md5::Md5::digest(b"aabbccdd"))),
        }],
    );
    assert!(matches!(result, Err(StorageError::InvalidPart)));
    engine
        .abort_multipart_upload("photos", "item", &id)
        .expect("abort");
    server.shutdown().await.expect("shutdown");
}
