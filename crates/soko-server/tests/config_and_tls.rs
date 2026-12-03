use std::{fs, sync::Arc};

use soko_server::{
    config::{ServerConfig, ZeroCopyMode, parse_thumbnail_sizes_csv},
    tls::{build_tls_acceptor, normalize_request_host},
};

#[test]
fn config_defaults_and_toml() {
    let defaults = ServerConfig::default();
    assert_eq!(defaults.packed_threshold, 1_048_576);
    assert_eq!(defaults.segment_max_bytes, 268_435_456);
    assert_eq!(defaults.compact_interval_secs, 60);
    assert_eq!(defaults.compact_dead_ratio, 0.5);
    assert_eq!(defaults.zero_copy, ZeroCopyMode::Auto);
    assert!(!defaults.derivatives.enabled);
    let config = ServerConfig::from_toml(
        r#"
listen = "127.0.0.1:9000"
data_dir = "./data"
region = "us-east-1"
public_read = false
allow_unsigned_payload = false
sync_mode = "strict"
packed_threshold = 1048576
segment_max_bytes = 268435456
compact_interval_secs = 60
compact_dead_ratio = 0.5
zero_copy = "auto"
virtual_host_domains = ["s3.local"]
[derivatives]
enabled = false
target_bucket = "soko-derived"
prefix = "_soko_derived/"
thumbnail_sizes = [256, 512, 1024]
max_source_bytes = 67108864
max_concurrency = 2
queue_capacity = 256
qpdf_bin = "qpdf"
qpdf_timeout_secs = 30
[[keys]]
access_key_id = "example"
secret_access_key = "example-secret"
caps = ["read", "write", "delete", "list", "admin"]
buckets = ["photos", "parquet"]
"#,
    )
    .unwrap();
    config.validate().unwrap();
    assert_eq!(config.derivatives.thumbnail_sizes, vec![256, 512, 1024]);
    assert_eq!(
        parse_thumbnail_sizes_csv("256, 512").unwrap(),
        vec![256, 512]
    );
    assert!(parse_thumbnail_sizes_csv("").is_err());
}

#[test]
fn invalid_configuration_rejected() {
    for input in [
        "tls_cert = 'cert'",
        "tls_key = 'key'",
        "segment_max_bytes = 0",
        "compact_dead_ratio = 0.0",
        "compact_dead_ratio = 1.5",
        "compact_dead_ratio = nan",
        "zero_copy = 'maybe'",
        "[derivatives]\nprefix = ''",
        "[derivatives]\ntarget_bucket = 'BAD'",
        "[derivatives]\nthumbnail_sizes = []",
        "[derivatives]\nthumbnail_sizes = [0]",
        "[derivatives]\nthumbnail_sizes = [4097]",
        "[derivatives]\nthumbnail_sizes = [1,2,3,4,5,6,7,8,9]",
        "[derivatives]\nmax_concurrency = 0",
        "[derivatives]\nunknown = 1",
    ] {
        assert!(
            ServerConfig::from_toml(input)
                .and_then(|c| c.validate())
                .is_err(),
            "accepted {input}"
        );
    }
}

#[test]
fn authority_normalization() {
    let uri: http::Uri = "https://example.com/object".parse().unwrap();
    let mut headers = vec![];
    normalize_request_host(&uri, &mut headers).unwrap();
    assert_eq!(headers, vec![("host".into(), "example.com".into())]);
    headers[0].1 = "EXAMPLE.COM".into();
    normalize_request_host(&uri, &mut headers).unwrap();
    headers[0].1 = "other.example".into();
    let error = normalize_request_host(&uri, &mut headers).unwrap_err();
    assert_eq!((error.status, error.code.as_str()), (400, "InvalidRequest"));
    headers.push(("HOST".into(), "example.com".into()));
    assert_eq!(
        normalize_request_host(&uri, &mut headers)
            .unwrap_err()
            .status,
        400
    );
}

#[tokio::test]
async fn tls_negotiates_both_alpn_protocols_and_rejects_bad_pem() {
    let generated = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
    let dir = tempfile::tempdir().unwrap();
    let cert = dir.path().join("cert.pem");
    let key = dir.path().join("key.pem");
    fs::write(&cert, generated.cert.pem()).unwrap();
    fs::write(&key, generated.key_pair.serialize_pem()).unwrap();
    let acceptor = build_tls_acceptor(&cert, &key).unwrap();
    let mut roots = rustls::RootCertStore::empty();
    roots.add(generated.cert.der().clone()).unwrap();
    for protocol in [b"h2".as_slice(), b"http/1.1".as_slice()] {
        let mut config = rustls::ClientConfig::builder_with_provider(Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_root_certificates(roots.clone())
        .with_no_client_auth();
        config.alpn_protocols = vec![protocol.to_vec()];
        let connector = tokio_rustls::TlsConnector::from(Arc::new(config));
        let (client, server) = tokio::io::duplex(4096);
        let (client, server) = tokio::join!(
            connector.connect("localhost".try_into().unwrap(), client),
            acceptor.accept(server)
        );
        assert_eq!(client.unwrap().get_ref().1.alpn_protocol(), Some(protocol));
        assert_eq!(server.unwrap().get_ref().1.alpn_protocol(), Some(protocol));
    }
    fs::write(&key, "not pem").unwrap();
    assert!(build_tls_acceptor(&cert, &key).is_err());
    assert!(build_tls_acceptor(&dir.path().join("missing"), &key).is_err());
}
