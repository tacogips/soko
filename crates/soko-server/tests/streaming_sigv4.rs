use bytes::Bytes;
use http::{Method, Request, StatusCode};
use http_body_util::{BodyExt, Full};
use hyper::client::conn::http1;
use hyper_util::rt::TokioIo;
use sha2::{Digest, Sha256};
use soko_s3_core::{
    sigv4::{PayloadHashMode, sign_request},
    types::{Credentials, HttpRequestHead, Timestamp},
};
use soko_server::{config::ServerConfig, server::start_server_with_clock};
use soko_storage::{StorageConfig, StorageEngine};
use std::sync::Arc;

fn hmac(key: &[u8], data: &[u8]) -> Vec<u8> {
    let mut key_block = [0u8; 64];
    if key.len() > 64 {
        key_block[..32].copy_from_slice(&Sha256::digest(key));
    } else {
        key_block[..key.len()].copy_from_slice(key);
    }
    let inner_key = key_block.map(|b| b ^ 0x36);
    let outer_key = key_block.map(|b| b ^ 0x5c);
    let mut inner = Sha256::new();
    inner.update(inner_key);
    inner.update(data);
    let mut outer = Sha256::new();
    outer.update(outer_key);
    outer.update(inner.finalize());
    outer.finalize().to_vec()
}
fn request(addr: std::net::SocketAddr, path: &str, tamper: bool) -> Request<Full<Bytes>> {
    let date = "20151021T072800Z";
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
        &PayloadHashMode::StreamingAws4HmacSha256 { content_len: 3 },
        Timestamp(1_445_412_480),
    )
    .expect("sign");
    let seed = head
        .headers
        .iter()
        .find(|(name, _)| name.eq_ignore_ascii_case("authorization"))
        .expect("authorization")
        .1
        .split("Signature=")
        .nth(1)
        .expect("signature")
        .to_owned();
    let key = hmac(b"AWS4example-secret", b"20151021");
    let key = hmac(&key, b"us-east-1");
    let key = hmac(&key, b"s3");
    let key = hmac(&key, b"aws4_request");
    let empty = hex::encode(Sha256::digest(b""));
    let signature = |previous: &str, data: &[u8]| {
        let input = format!(
            "AWS4-HMAC-SHA256-PAYLOAD\n{date}\n20151021/us-east-1/s3/aws4_request\n{previous}\n{empty}\n{}",
            hex::encode(Sha256::digest(data))
        );
        hex::encode(hmac(&key, input.as_bytes()))
    };
    let first = signature(&seed, b"abc");
    let final_signature = signature(&first, b"");
    let content = if tamper { "abd" } else { "abc" };
    let body = format!(
        "3;chunk-signature={first}\r\n{content}\r\n0;chunk-signature={final_signature}\r\n\r\n"
    );
    let mut builder = Request::builder().method(Method::PUT).uri(path);
    for (name, value) in head.headers {
        builder = builder.header(name, value);
    }
    builder.body(Full::new(Bytes::from(body))).expect("request")
}
fn signed_get(addr: std::net::SocketAddr, path: &str) -> Request<Full<Bytes>> {
    let mut head = HttpRequestHead {
        method: Method::GET,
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
        &PayloadHashMode::UnsignedPayload,
        Timestamp(1_445_412_480),
    )
    .expect("sign");
    let mut builder = Request::builder().method(Method::GET).uri(path);
    for (name, value) in head.headers {
        builder = builder.header(name, value);
    }
    builder.body(Full::new(Bytes::new())).expect("request")
}

#[tokio::test]
async fn streaming_sigv4_put_verifies_chunk_chain() {
    let dir = tempfile::tempdir().expect("temporary directory");
    let engine =
        Arc::new(StorageEngine::open(StorageConfig::new(dir.path().into())).expect("storage"));
    engine.create_bucket("photos", false).expect("bucket");
    let mut config = ServerConfig {
        listen: "127.0.0.1:0".parse().expect("address"),
        ..ServerConfig::default()
    };
    config.add_bootstrap_key("example".into(), "example-secret".into());
    let server = start_server_with_clock(config, engine, Arc::new(|| Timestamp(1_445_412_480)))
        .await
        .expect("server");
    let stream = tokio::net::TcpStream::connect(server.addr)
        .await
        .expect("connect");
    let (mut client, connection) = http1::handshake(TokioIo::new(stream))
        .await
        .expect("handshake");
    let task = tokio::spawn(connection);
    for (path, tamper, expected) in [
        ("/photos/good", false, StatusCode::OK),
        ("/photos/bad", true, StatusCode::FORBIDDEN),
    ] {
        let response = client
            .send_request(request(server.addr, path, tamper))
            .await
            .expect("put");
        assert_eq!(response.status(), expected);
        response.into_body().collect().await.expect("body");
    }
    let response = client
        .send_request(signed_get(server.addr, "/photos/good"))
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
        b"abc"
    );
    let response = client
        .send_request(signed_get(server.addr, "/photos/bad"))
        .await
        .expect("get");
    assert_eq!(response.status(), StatusCode::NOT_FOUND);
    response.into_body().collect().await.expect("body");
    drop(client);
    task.await.expect("connection task").expect("connection");
    server.shutdown().await.expect("shutdown");
}
