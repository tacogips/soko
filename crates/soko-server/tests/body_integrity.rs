use bytes::Bytes;
use http::{Method, Request, StatusCode, header};
use http_body_util::{BodyExt, Full};
use hyper::client::conn::http1;
use hyper_util::rt::TokioIo;
use sha2::{Digest, Sha256};
use soko_s3_core::{
    sigv4::{PayloadHashMode, sign_request},
    types::{BucketScope, Capabilities, Credentials, HttpRequestHead, KeyEntry, Timestamp},
};
use soko_server::{config::ServerConfig, server::start_server_with_clock};
use soko_storage::{StorageConfig, StorageEngine};
use std::sync::Arc;

const NOW: Timestamp = Timestamp(1_445_412_480);
fn credentials() -> Credentials {
    Credentials {
        access_key_id: "test-key".into(),
        secret_access_key: "test-secret".into(),
        session_token: None,
    }
}
fn signed(
    addr: std::net::SocketAddr,
    method: Method,
    path: &str,
    body: &[u8],
    extra: &[(&str, String)],
) -> Request<Full<Bytes>> {
    let mut head = HttpRequestHead {
        method: method.clone(),
        uri: path.into(),
        headers: vec![("host".into(), addr.to_string())],
    };
    head.headers.extend(
        extra
            .iter()
            .map(|(name, value)| ((*name).to_owned(), value.clone())),
    );
    let digest = hex::encode(Sha256::digest(body));
    sign_request(
        &mut head,
        &credentials(),
        "us-east-1",
        &PayloadHashMode::ExactSha256(digest),
        NOW,
    )
    .expect("sign");
    let mut builder = Request::builder().method(method).uri(path);
    for (name, value) in head.headers {
        builder = builder.header(name, value);
    }
    builder
        .body(Full::new(Bytes::copy_from_slice(body)))
        .expect("request")
}

fn signed_as(
    addr: std::net::SocketAddr,
    credentials: &Credentials,
    method: Method,
    path: &str,
    body: &[u8],
    extra: &[(&str, String)],
) -> Request<Full<Bytes>> {
    let mut head = HttpRequestHead {
        method: method.clone(),
        uri: path.into(),
        headers: vec![("host".into(), addr.to_string())],
    };
    head.headers.extend(
        extra
            .iter()
            .map(|(name, value)| ((*name).into(), value.clone())),
    );
    sign_request(
        &mut head,
        credentials,
        "us-east-1",
        &PayloadHashMode::ExactSha256(hex::encode(Sha256::digest(body))),
        NOW,
    )
    .expect("sign");
    let mut builder = Request::builder().method(method).uri(path);
    for (name, value) in head.headers {
        builder = builder.header(name, value);
    }
    builder
        .body(Full::new(Bytes::copy_from_slice(body)))
        .expect("request")
}

async fn assert_s3_error(
    response: http::Response<hyper::body::Incoming>,
    status: StatusCode,
    code: &str,
) {
    assert_eq!(response.status(), status);
    let bytes = response
        .into_body()
        .collect()
        .await
        .expect("body")
        .to_bytes();
    let error = soko_s3_core::xml::parse_error_xml(
        status.as_u16(),
        std::str::from_utf8(&bytes).expect("UTF-8"),
    )
    .expect("error XML");
    assert_eq!(error.code, code);
}

#[tokio::test]
async fn multipart_owner_and_digest_failures_do_not_commit() {
    let dir = tempfile::tempdir().expect("temporary directory");
    let engine =
        Arc::new(StorageEngine::open(StorageConfig::new(dir.path().into())).expect("storage"));
    engine.create_bucket("photos", false).expect("bucket");
    engine.create_bucket("other", false).expect("bucket");
    let mut config = ServerConfig {
        listen: "127.0.0.1:0".parse().expect("address"),
        ..ServerConfig::default()
    };
    config.keys.insert(
        "test-key".into(),
        KeyEntry {
            access_key_id: "test-key".into(),
            secret_access_key: "test-secret".into(),
            caps: Capabilities {
                can_read: true,
                can_write: true,
                ..Capabilities::default()
            },
            scope: BucketScope::AllowList(vec!["photos".into()]),
        },
    );
    config.keys.insert(
        "attacker".into(),
        KeyEntry {
            access_key_id: "attacker".into(),
            secret_access_key: "attacker-secret".into(),
            caps: Capabilities {
                can_write: true,
                ..Capabilities::default()
            },
            scope: BucketScope::AllowList(vec!["other".into()]),
        },
    );
    let attacker = Credentials {
        access_key_id: "attacker".into(),
        secret_access_key: "attacker-secret".into(),
        session_token: None,
    };
    let owner = credentials();
    let server = start_server_with_clock(config, engine, Arc::new(|| NOW))
        .await
        .expect("server");
    let stream = tokio::net::TcpStream::connect(server.addr)
        .await
        .expect("connect");
    let (mut client, connection) = http1::handshake(TokioIo::new(stream))
        .await
        .expect("handshake");
    let task = tokio::spawn(connection);
    let create = client
        .send_request(signed(
            server.addr,
            Method::POST,
            "/photos/item?uploads",
            b"",
            &[],
        ))
        .await
        .expect("create");
    assert_eq!(create.status(), StatusCode::OK);
    let body = create.into_body().collect().await.expect("body").to_bytes();
    let upload =
        soko_s3_core::xml::parse_create_multipart_xml(std::str::from_utf8(&body).expect("UTF-8"))
            .expect("upload XML");
    let part_path = format!("/photos/item?partNumber=1&uploadId={}", upload.upload_id);
    let complete = format!("/photos/item?uploadId={}", upload.upload_id);
    let response = client
        .send_request(signed(server.addr, Method::PUT, &part_path, b"part", &[]))
        .await
        .expect("valid part");
    assert_eq!(response.status(), StatusCode::OK);
    let etag = response.headers()[header::ETAG]
        .to_str()
        .expect("ETag")
        .to_owned();
    response.into_body().collect().await.expect("body");
    let xml = soko_s3_core::xml::encode_complete_multipart_request_xml(&[
        soko_s3_core::xml::CompletedPart {
            part_number: 1,
            etag,
        },
    ])
    .expect("valid completion XML");
    for (target, signer) in [("/photos/wrong", &owner), ("/other/item", &attacker)] {
        let part = format!("{target}?partNumber=1&uploadId={}", upload.upload_id);
        let path = format!("{target}?uploadId={}", upload.upload_id);
        let response = client
            .send_request(signed_as(
                server.addr,
                signer,
                Method::PUT,
                &part,
                b"part",
                &[],
            ))
            .await
            .expect("wrong upload");
        assert_s3_error(response, StatusCode::NOT_FOUND, "NoSuchUpload").await;
        let response = client
            .send_request(signed_as(
                server.addr,
                signer,
                Method::POST,
                &path,
                xml.as_bytes(),
                &[],
            ))
            .await
            .expect("wrong completion");
        assert_s3_error(response, StatusCode::NOT_FOUND, "NoSuchUpload").await;
        let response = client
            .send_request(signed_as(
                server.addr,
                signer,
                Method::DELETE,
                &path,
                b"",
                &[],
            ))
            .await
            .expect("wrong abort");
        assert_s3_error(response, StatusCode::NOT_FOUND, "NoSuchUpload").await;
    }
    let (parts, _) = signed(server.addr, Method::PUT, &part_path, b"signed", &[]).into_parts();
    let response = client
        .send_request(Request::from_parts(
            parts,
            Full::new(Bytes::from_static(b"wrong!")),
        ))
        .await
        .expect("upload");
    assert_s3_error(
        response,
        StatusCode::BAD_REQUEST,
        "XAmzContentSHA256Mismatch",
    )
    .await;
    let response = client
        .send_request(signed(
            server.addr,
            Method::PUT,
            &part_path,
            b"part",
            &[("content-md5", "AAAAAAAAAAAAAAAAAAAAAA==".into())],
        ))
        .await
        .expect("bad md5 upload");
    assert_s3_error(response, StatusCode::BAD_REQUEST, "BadDigest").await;
    let (parts, _) = signed(server.addr, Method::POST, &complete, b"signed", &[]).into_parts();
    let response = client
        .send_request(Request::from_parts(
            parts,
            Full::new(Bytes::copy_from_slice(xml.as_bytes())),
        ))
        .await
        .expect("complete");
    assert_s3_error(
        response,
        StatusCode::BAD_REQUEST,
        "XAmzContentSHA256Mismatch",
    )
    .await;
    let response = client
        .send_request(signed(
            server.addr,
            Method::POST,
            &complete,
            xml.as_bytes(),
            &[("content-md5", "AAAAAAAAAAAAAAAAAAAAAA==".into())],
        ))
        .await
        .expect("bad md5 completion");
    assert_s3_error(response, StatusCode::BAD_REQUEST, "BadDigest").await;
    let response = client
        .send_request(signed(server.addr, Method::GET, "/photos/item", b"", &[]))
        .await
        .expect("unpublished object");
    assert_s3_error(response, StatusCode::NOT_FOUND, "NoSuchKey").await;
    let response = client
        .send_request(signed(server.addr, Method::DELETE, &complete, b"", &[]))
        .await
        .expect("abort");
    assert_eq!(response.status(), StatusCode::NO_CONTENT);
    response.into_body().collect().await.expect("body");
    drop(client);
    task.await.expect("connection task").expect("connection");
    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn delete_objects_rejects_unverified_body() {
    let dir = tempfile::tempdir().expect("temporary directory");
    let engine =
        Arc::new(StorageEngine::open(StorageConfig::new(dir.path().into())).expect("storage"));
    engine.create_bucket("photos", false).expect("bucket");
    let mut config = ServerConfig {
        listen: "127.0.0.1:0".parse().expect("address"),
        ..ServerConfig::default()
    };
    config.add_bootstrap_key("test-key".into(), "test-secret".into());
    let server = start_server_with_clock(config, engine, Arc::new(|| NOW))
        .await
        .expect("server");
    let stream = tokio::net::TcpStream::connect(server.addr)
        .await
        .expect("connect");
    let (mut client, connection) = http1::handshake(TokioIo::new(stream))
        .await
        .expect("handshake");
    let task = tokio::spawn(connection);
    let response = client
        .send_request(signed(
            server.addr,
            Method::PUT,
            "/photos/item",
            b"data",
            &[],
        ))
        .await
        .expect("put");
    assert_eq!(response.status(), StatusCode::OK);
    response.into_body().collect().await.expect("body");
    let body = b"<Delete><Object><Key>item</Key></Object></Delete>";
    let (parts, _) =
        signed(server.addr, Method::POST, "/photos?delete", b"signed", &[]).into_parts();
    let response = client
        .send_request(Request::from_parts(
            parts,
            Full::new(Bytes::copy_from_slice(body)),
        ))
        .await
        .expect("delete");
    assert_s3_error(
        response,
        StatusCode::BAD_REQUEST,
        "XAmzContentSHA256Mismatch",
    )
    .await;
    let response = client
        .send_request(signed(
            server.addr,
            Method::POST,
            "/photos?delete",
            body,
            &[("content-md5", "AAAAAAAAAAAAAAAAAAAAAA==".into())],
        ))
        .await
        .expect("delete");
    assert_s3_error(response, StatusCode::BAD_REQUEST, "BadDigest").await;
    let response = client
        .send_request(signed(server.addr, Method::GET, "/photos/item", b"", &[]))
        .await
        .expect("get");
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(
        &response
            .into_body()
            .collect()
            .await
            .expect("body")
            .to_bytes()[..],
        b"data"
    );
    let response = client
        .send_request(signed(
            server.addr,
            Method::POST,
            "/photos?delete",
            body,
            &[],
        ))
        .await
        .expect("signed delete");
    assert_eq!(response.status(), StatusCode::OK);
    let bytes = response
        .into_body()
        .collect()
        .await
        .expect("body")
        .to_bytes();
    let result = soko_s3_core::xml::parse_delete_objects_result_xml(
        std::str::from_utf8(&bytes).expect("UTF-8"),
    )
    .expect("delete result");
    assert_eq!(result.deleted, vec!["item"]);
    assert!(result.errors.is_empty());
    let response = client
        .send_request(signed(server.addr, Method::GET, "/photos/item", b"", &[]))
        .await
        .expect("deleted object");
    assert_s3_error(response, StatusCode::NOT_FOUND, "NoSuchKey").await;
    drop(client);
    task.await.expect("connection task").expect("connection");
    server.shutdown().await.expect("shutdown");
}
