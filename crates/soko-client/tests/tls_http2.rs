use bytes::Bytes;
use http_body_util::Full;
use hyper::{Request, Response, body::Incoming, service::service_fn};
use hyper_util::{
    rt::{TokioExecutor, TokioIo},
    server::conn::auto::Builder,
};
use soko_client::client::SokoClientBuilder;
use soko_s3_core::types::{
    AddressingMode, BucketName, BucketScope, Capabilities, Credentials, EndpointConfig,
    HttpRequestHead, KeyEntry, ObjectKey, Timestamp,
};
use std::{
    convert::Infallible,
    sync::{Arc, Mutex},
};

async fn server(
    alpn: &[&[u8]],
) -> (
    String,
    Vec<u8>,
    Arc<Mutex<Vec<http::Version>>>,
    tokio::task::JoinHandle<()>,
) {
    let cert = rcgen::generate_simple_self_signed(vec![
        "localhost".into(),
        "bucket.localhost".into(),
        "127.0.0.1".into(),
    ])
    .unwrap();
    let pem = cert.cert.pem().into_bytes();
    let key = rustls::pki_types::PrivatePkcs8KeyDer::from(cert.key_pair.serialize_der());
    let mut config = rustls::ServerConfig::builder_with_provider(Arc::new(
        rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .unwrap()
    .with_no_client_auth()
    .with_single_cert(vec![cert.cert.der().clone()], key.into())
    .unwrap();
    config.alpn_protocols = alpn.iter().map(|value| value.to_vec()).collect();
    let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(config));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = format!(
        "https://localhost:{}",
        listener.local_addr().unwrap().port()
    );
    let versions = Arc::new(Mutex::new(Vec::new()));
    let captured = versions.clone();
    let task = tokio::spawn(async move {
        while let Ok((socket, _)) = listener.accept().await {
            let acceptor = acceptor.clone();
            let versions = captured.clone();
            tokio::spawn(async move {
                if let Ok(tls) = acceptor.accept(socket).await {
                    let service = service_fn(move |req: Request<Incoming>| {
                        versions.lock().unwrap().push(req.version());
                        let mut valid = true;
                        if req.headers().contains_key("authorization") {
                            let mut headers = req
                                .headers()
                                .iter()
                                .map(|(name, value)| {
                                    (name.to_string(), value.to_str().unwrap().to_string())
                                })
                                .collect::<Vec<_>>();
                            if !req.headers().contains_key("host") {
                                headers.push((
                                    "host".into(),
                                    req.uri().authority().unwrap().to_string(),
                                ));
                            }
                            let head = HttpRequestHead {
                                method: req.method().clone(),
                                uri: req.uri().to_string(),
                                headers,
                            };
                            let entry = KeyEntry {
                                access_key_id: "key".into(),
                                secret_access_key: "secret".into(),
                                caps: Capabilities::default(),
                                scope: BucketScope::All,
                            };
                            valid = soko_s3_core::sigv4::verify_request(
                                &head,
                                "us-east-1",
                                Timestamp(1_700_000_000),
                                false,
                                true,
                                req.method() == http::Method::PUT,
                                |_| Some(&entry),
                            )
                            .is_ok();
                        }
                        async move {
                            Ok::<_, Infallible>(
                                Response::builder()
                                    .status(if valid { 200 } else { 403 })
                                    .body(Full::new(Bytes::from_static(b"hello")))
                                    .unwrap(),
                            )
                        }
                    });
                    let _ = Builder::new(TokioExecutor::new())
                        .serve_connection(TokioIo::new(tls), service)
                        .await;
                }
            });
        }
    });
    (endpoint, pem, versions, task)
}

#[tokio::test]
async fn signed_h2_path_and_virtual_host_authority_verify() {
    let (endpoint, pem, versions, task) = server(&[b"h2"]).await;
    let bucket = BucketName::new("bucket").unwrap();
    let key = ObjectKey::new("key").unwrap();
    for addressing in [AddressingMode::PathStyle, AddressingMode::VirtualHost] {
        let mut endpoint_config = config(endpoint.clone());
        endpoint_config.addressing = addressing;
        let client = SokoClientBuilder::new(endpoint_config)
            .credentials(Credentials {
                access_key_id: "key".into(),
                secret_access_key: "secret".into(),
                session_token: None,
            })
            .clock(Arc::new(|| Timestamp(1_700_000_000)))
            .ca_cert_pem(pem.clone())
            .max_retries(0)
            .build()
            .unwrap();
        assert_eq!(client.get_object(&bucket, &key).await.unwrap(), "hello");
        client
            .put_object(&bucket, &key, Bytes::from_static(b"payload"))
            .await
            .unwrap();
    }
    assert_eq!(*versions.lock().unwrap(), vec![http::Version::HTTP_2; 4]);
    task.abort();
}

fn config(endpoint: String) -> EndpointConfig {
    EndpointConfig {
        endpoint_url: endpoint,
        region: "us-east-1".into(),
        addressing: AddressingMode::PathStyle,
    }
}

#[tokio::test]
async fn trusted_tls_negotiates_h2_and_http1_and_untrusted_fails() {
    for (alpn, expected) in [
        (b"h2".as_slice(), http::Version::HTTP_2),
        (b"http/1.1".as_slice(), http::Version::HTTP_11),
    ] {
        let (endpoint, pem, versions, task) = server(&[alpn]).await;
        let bucket = BucketName::new("bucket").unwrap();
        let key = ObjectKey::new("key").unwrap();
        let client = SokoClientBuilder::new(config(endpoint.clone()))
            .ca_cert_pem(pem)
            .max_retries(0)
            .build()
            .unwrap();
        assert_eq!(client.get_object(&bucket, &key).await.unwrap(), "hello");
        client
            .put_object(&bucket, &key, Bytes::from_static(b"payload"))
            .await
            .unwrap();
        assert_eq!(*versions.lock().unwrap(), vec![expected, expected]);
        let untrusted = SokoClientBuilder::new(config(endpoint))
            .max_retries(0)
            .build()
            .unwrap();
        assert!(untrusted.get_object(&bucket, &key).await.is_err());
        task.abort();
    }
}

#[test]
fn invalid_ca_scheme_and_https_presigning() {
    for pem in [b"".as_slice(), b"invalid".as_slice()] {
        assert!(
            SokoClientBuilder::new(config("https://localhost".into()))
                .ca_cert_pem(pem.to_vec())
                .build()
                .is_err()
        );
    }
    assert!(
        SokoClientBuilder::new(config("ftp://localhost".into()))
            .build()
            .is_err()
    );
    let client = SokoClientBuilder::new(config("https://localhost".into()))
        .credentials(Credentials {
            access_key_id: "key".into(),
            secret_access_key: "secret".into(),
            session_token: None,
        })
        .build()
        .unwrap();
    let url = client
        .presign_url(
            http::Method::GET,
            &BucketName::new("bucket").unwrap(),
            &ObjectKey::new("key").unwrap(),
            60,
        )
        .unwrap();
    assert!(url.starts_with("https://"));
    assert!(url.contains("X-Amz-Signature="));
}

#[tokio::test(flavor = "multi_thread")]
async fn cli_accepts_ca_flag_and_environment() {
    let (endpoint, pem, _, task) = server(&[b"http/1.1"]).await;
    let dir = tempfile::tempdir().unwrap();
    let cert = dir.path().join("ca.pem");
    std::fs::write(&cert, pem).unwrap();
    let output = tokio::task::spawn_blocking(move || {
        for use_env in [false, true] {
            let mut cmd = std::process::Command::new(env!("CARGO_BIN_EXE_soko-client"));
            cmd.env_remove("SOKO_CA_CERT")
                .args(["--endpoint", &endpoint, "--max-retries", "0"]);
            if use_env {
                cmd.env("SOKO_CA_CERT", &cert);
            } else {
                cmd.arg("--ca-cert").arg(&cert);
            }
            assert!(
                cmd.args(["cat", "s3://bucket/key"])
                    .output()
                    .unwrap()
                    .status
                    .success()
            );
        }
        let output = std::process::Command::new(env!("CARGO_BIN_EXE_soko-client"))
            .args([
                "--endpoint",
                &endpoint,
                "--ca-cert",
                "/nonexistent/soko-ca.pem",
                "cat",
                "s3://bucket/key",
            ])
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2));
    })
    .await;
    output.unwrap();
    task.abort();
}
