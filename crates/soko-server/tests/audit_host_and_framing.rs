use std::{collections::BTreeMap, net::SocketAddr, sync::Arc, time::Duration};

use bytes::Bytes;
use http::{Uri, Version};
use http_body_util::{BodyExt, Full};
use hyper::client::conn::http2;
use hyper_util::rt::{TokioExecutor, TokioIo};
use soko_server::{
    config::{ServerConfig, ZeroCopyMode},
    sendfile::format_http1_headers,
    server::start_server,
    tls::validate_and_normalize_request_host,
};
use soko_storage::{StorageConfig, StorageEngine};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
};

#[test]
fn raw_headers_drop_crlf_injection() {
    let headers = vec![
        ("x-safe".into(), "present".into()),
        ("x-bad\r\ninjected".into(), "value".into()),
        ("x-value".into(), "value\r\ninjected: yes".into()),
    ];
    let serialized = format_http1_headers(http::StatusCode::OK, &headers, false);
    let text = String::from_utf8(serialized).unwrap();
    assert!(text.contains("x-safe: present\r\n"));
    assert!(!text.contains("injected"));
}

#[test]
fn host_validation_respects_http_versions_and_authority() {
    let path: Uri = "/pub/item".parse().unwrap();
    for values in [
        vec![],
        vec!["example", "example"],
        vec!["example", "other"],
        vec!["example:99999"],
        vec![""],
    ] {
        let mut headers = values
            .into_iter()
            .map(|v| ("host".into(), v.into()))
            .collect();
        assert_eq!(
            validate_and_normalize_request_host(Version::HTTP_11, &path, &mut headers)
                .unwrap_err()
                .status,
            400
        );
    }
    let mut empty = vec![];
    validate_and_normalize_request_host(Version::HTTP_10, &path, &mut empty).unwrap();
    let mut ipv6 = vec![("host".into(), "[::1]:8080".into())];
    validate_and_normalize_request_host(Version::HTTP_11, &path, &mut ipv6).unwrap();
    let absolute: Uri = "https://example.com/pub/item".parse().unwrap();
    let mut h2 = vec![];
    validate_and_normalize_request_host(Version::HTTP_2, &absolute, &mut h2).unwrap();
    assert_eq!(h2, vec![("host".into(), "example.com".into())]);
    let mut conflict = vec![("host".into(), "other.example".into())];
    assert_eq!(
        validate_and_normalize_request_host(Version::HTTP_2, &absolute, &mut conflict)
            .unwrap_err()
            .status,
        400
    );
}

#[tokio::test]
async fn invalid_http11_hosts_receive_same_error_in_both_modes() {
    for mode in [ZeroCopyMode::Auto, ZeroCopyMode::Off] {
        let dir = tempfile::tempdir().unwrap();
        let engine =
            Arc::new(StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap());
        engine.create_bucket("pub", true).unwrap();
        let config = ServerConfig {
            listen: SocketAddr::from(([127, 0, 0, 1], 0)),
            data_dir: dir.path().to_path_buf(),
            zero_copy: mode,
            compact_interval_secs: 0,
            ..ServerConfig::default()
        };
        let server = start_server(config, engine).await.unwrap();
        for method in ["GET", "HEAD"] {
            for host in [
                "",
                "Host: example\r\nHost: example\r\n",
                "Host: example\r\nHost: other\r\n",
                "Host: example:99999\r\n",
                "Host: \r\n",
            ] {
                let mut stream = TcpStream::connect(server.addr).await.unwrap();
                let request =
                    format!("{method} /pub/item HTTP/1.1\r\n{host}Connection: close\r\n\r\n");
                stream.write_all(request.as_bytes()).await.unwrap();
                let mut bytes = Vec::new();
                tokio::time::timeout(Duration::from_secs(3), stream.read_to_end(&mut bytes))
                    .await
                    .unwrap()
                    .unwrap();
                let text = String::from_utf8(bytes).unwrap();
                let (headers, body) = text.split_once("\r\n\r\n").unwrap();
                assert!(
                    headers.starts_with("HTTP/1.1 400"),
                    "{mode:?} {request:?}: {text:?}"
                );
                if method == "HEAD" {
                    assert!(body.is_empty());
                } else {
                    assert!(body.contains("InvalidRequest"), "{text}");
                }
            }
        }
        server.shutdown().await.unwrap();
    }
}

#[tokio::test]
async fn ipv6_host_keepalive_and_http10_without_host_are_accepted() {
    for mode in [ZeroCopyMode::Auto, ZeroCopyMode::Off] {
        let dir = tempfile::tempdir().unwrap();
        let engine =
            Arc::new(StorageEngine::open(StorageConfig::new(dir.path().to_path_buf())).unwrap());
        engine.create_bucket("pub", true).unwrap();
        engine
            .put_packed(
                "pub",
                "item",
                b"payload",
                "text/plain".into(),
                BTreeMap::new(),
                None,
                |_| Ok(()),
            )
            .unwrap();
        let config = ServerConfig {
            listen: SocketAddr::from(([127, 0, 0, 1], 0)),
            data_dir: dir.path().to_path_buf(),
            zero_copy: mode,
            compact_interval_secs: 0,
            ..ServerConfig::default()
        };
        let server = start_server(config, engine).await.unwrap();
        let mut stream = TcpStream::connect(server.addr).await.unwrap();
        let request = format!(
            "GET /pub/item HTTP/1.1\r\nHost: [::1]:{}\r\n\r\nGET /pub/item HTTP/1.1\r\nHost: [::1]:{}\r\nConnection: close\r\n\r\n",
            server.addr.port(),
            server.addr.port()
        );
        stream.write_all(request.as_bytes()).await.unwrap();
        let mut bytes = Vec::new();
        tokio::time::timeout(Duration::from_secs(3), stream.read_to_end(&mut bytes))
            .await
            .unwrap()
            .unwrap();
        let text = String::from_utf8(bytes).unwrap();
        assert_eq!(text.matches("HTTP/1.1 200").count(), 2, "{mode:?}: {text}");
        assert_eq!(text.matches("payload").count(), 2, "{mode:?}: {text}");
        let mut stream = TcpStream::connect(server.addr).await.unwrap();
        stream
            .write_all(b"GET /pub/item HTTP/1.0\r\n\r\n")
            .await
            .unwrap();
        let mut bytes = Vec::new();
        tokio::time::timeout(Duration::from_secs(3), stream.read_to_end(&mut bytes))
            .await
            .unwrap()
            .unwrap();
        let text = String::from_utf8(bytes).unwrap();
        assert_eq!(
            text.lines().next().unwrap().split_whitespace().nth(1),
            Some("200"),
            "{mode:?}: {text}"
        );
        assert!(text.ends_with("payload"), "{mode:?}: {text}");
        server.shutdown().await.unwrap();
    }
}

#[tokio::test]
async fn tls_h2_authority_is_checked_against_host() {
    let dir = tempfile::tempdir().unwrap();
    let generated = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
    let cert_path = dir.path().join("cert.pem");
    let key_path = dir.path().join("key.pem");
    std::fs::write(&cert_path, generated.cert.pem()).unwrap();
    std::fs::write(&key_path, generated.key_pair.serialize_pem()).unwrap();
    let engine =
        Arc::new(StorageEngine::open(StorageConfig::new(dir.path().join("data"))).unwrap());
    engine.create_bucket("pub", true).unwrap();
    engine
        .put_packed(
            "pub",
            "item",
            b"payload",
            "text/plain".into(),
            BTreeMap::new(),
            None,
            |_| Ok(()),
        )
        .unwrap();
    let config = ServerConfig {
        listen: "127.0.0.1:0".parse().unwrap(),
        compact_interval_secs: 0,
        tls_cert: Some(cert_path),
        tls_key: Some(key_path),
        ..ServerConfig::default()
    };
    let server = start_server(config, engine).await.unwrap();
    let mut roots = rustls::RootCertStore::empty();
    roots.add(generated.cert.der().clone()).unwrap();
    let mut tls = rustls::ClientConfig::builder_with_provider(Arc::new(
        rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .unwrap()
    .with_root_certificates(roots)
    .with_no_client_auth();
    tls.alpn_protocols = vec![b"h2".to_vec()];
    let connector = tokio_rustls::TlsConnector::from(Arc::new(tls));
    let tcp = TcpStream::connect(server.addr).await.unwrap();
    let stream = connector
        .connect("localhost".try_into().unwrap(), tcp)
        .await
        .unwrap();
    let (mut client, connection) = http2::handshake(TokioExecutor::new(), TokioIo::new(stream))
        .await
        .unwrap();
    let task = tokio::spawn(connection);
    for (host, expected) in [(None, 200), (Some("other.example"), 400)] {
        let mut builder = http::Request::builder()
            .uri(format!("https://localhost:{}/pub/item", server.addr.port()));
        if let Some(host) = host {
            builder = builder.header("host", host);
        }
        let response = client
            .send_request(builder.body(Full::new(Bytes::new())).unwrap())
            .await
            .unwrap();
        assert_eq!(response.status(), expected);
        let body = response.into_body().collect().await.unwrap().to_bytes();
        if expected == 200 {
            assert_eq!(&body[..], b"payload");
        }
    }
    drop(client);
    task.await.unwrap().unwrap();
    server.shutdown().await.unwrap();
}

#[tokio::test]
async fn stalled_tls_handshake_releases_connection_permit() {
    let dir = tempfile::tempdir().unwrap();
    let generated = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
    let cert_path = dir.path().join("cert.pem");
    let key_path = dir.path().join("key.pem");
    std::fs::write(&cert_path, generated.cert.pem()).unwrap();
    std::fs::write(&key_path, generated.key_pair.serialize_pem()).unwrap();
    let mut storage = StorageConfig::new(dir.path().join("data"));
    storage.fd_reserve = 19;
    storage.max_write_maintenance_fds = Some(2);
    let engine = Arc::new(StorageEngine::open(storage).unwrap());
    assert_eq!(engine.max_connections(), 1);
    let config = ServerConfig {
        listen: "127.0.0.1:0".parse().unwrap(),
        compact_interval_secs: 0,
        tls_cert: Some(cert_path),
        tls_key: Some(key_path),
        ..ServerConfig::default()
    };
    let server = start_server(config, engine).await.unwrap();
    let mut stalled = TcpStream::connect(server.addr).await.unwrap();
    stalled.write_all(&[0x16]).await.unwrap();
    let mut roots = rustls::RootCertStore::empty();
    roots.add(generated.cert.der().clone()).unwrap();
    let tls = rustls::ClientConfig::builder_with_provider(Arc::new(
        rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .unwrap()
    .with_root_certificates(roots)
    .with_no_client_auth();
    let connector = tokio_rustls::TlsConnector::from(Arc::new(tls));
    let tcp = TcpStream::connect(server.addr).await.unwrap();
    let handshake = connector.connect("localhost".try_into().unwrap(), tcp);
    let stream = tokio::time::timeout(Duration::from_secs(15), handshake)
        .await
        .unwrap()
        .unwrap();
    drop(stream);
    drop(stalled);
    server.shutdown().await.unwrap();
}
