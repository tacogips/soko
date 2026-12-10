use std::{
    fs,
    io::Write,
    net::SocketAddr,
    path::{Path, PathBuf},
    process::{Command, Output, Stdio},
    sync::Arc,
    time::{SystemTime, UNIX_EPOCH},
};

use base64::Engine as _;
use bytes::Bytes;
use http::{Method, Request, StatusCode, header};
use http_body_util::{BodyExt, Full};
use hyper::client::conn::http2;
use hyper_util::rt::{TokioExecutor, TokioIo};
use md5::{Digest as _, Md5};
use sha2::Sha256;
use soko_client::{
    AsyncTransport, ClientError, SokoClient, SokoClientBuilder, TransportRequest,
    cache::CachedClient, transport::HyperTransport, upload::UploadOptions,
};
use soko_s3_core::{
    sigv4::{PayloadHashMode, sign_request},
    types::{
        AddressingMode, BucketName, BucketScope, Capabilities, Credentials, EndpointConfig,
        HttpRequestHead, HttpResponseHead, KeyEntry, ObjectKey, Timestamp,
    },
};
use soko_server::{
    config::{ServerConfig, ZeroCopyMode},
    server::{RunningServer, start_server},
};
use soko_storage::{StorageConfig, StorageEngine};

struct CertBundle {
    cert_path: PathBuf,
    key_path: PathBuf,
    cert_pem: Vec<u8>,
    cert_der: rustls::pki_types::CertificateDer<'static>,
}

fn generate_cert(dir: &Path, name: &str, sans: Vec<String>) -> CertBundle {
    let generated = rcgen::generate_simple_self_signed(sans).expect("rcgen cert");
    let cert_pem = generated.cert.pem().into_bytes();
    let key_pem = generated.key_pair.serialize_pem().into_bytes();
    let cert_path = dir.join(format!("{name}-cert.pem"));
    let key_path = dir.path_join_safe(&format!("{name}-key.pem"));
    fs::write(&cert_path, &cert_pem).expect("write cert");
    fs::write(&key_path, &key_pem).expect("write key");
    CertBundle {
        cert_path,
        key_path,
        cert_pem,
        cert_der: generated.cert.der().clone(),
    }
}

trait PathExt {
    fn path_join_safe(&self, child: &str) -> PathBuf;
}

impl PathExt for Path {
    fn path_join_safe(&self, child: &str) -> PathBuf {
        self.join(child)
    }
}

fn admin_key() -> KeyEntry {
    KeyEntry {
        access_key_id: "test-key".into(),
        secret_access_key: "test-secret".into(),
        caps: Capabilities {
            can_read: true,
            can_write: true,
            can_delete: true,
            can_list: true,
            can_admin: true,
        },
        scope: BucketScope::All,
    }
}

fn admin_creds() -> Credentials {
    Credentials {
        access_key_id: "test-key".into(),
        secret_access_key: "test-secret".into(),
        session_token: None,
    }
}

fn now_ts() -> Timestamp {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("clock")
        .as_secs();
    Timestamp(i64::try_from(secs).unwrap_or(i64::MAX))
}

async fn start_tls_server(
    dir: &Path,
    cert: &CertBundle,
    virtual_host_domains: Vec<String>,
    allow_unsigned_payload: bool,
) -> (Arc<StorageEngine>, RunningServer) {
    let engine = Arc::new(
        StorageEngine::open(StorageConfig::new(dir.join("data"))).expect("open storage engine"),
    );
    let mut config = ServerConfig {
        listen: SocketAddr::from(([127, 0, 0, 1], 0)),
        data_dir: dir.join("data"),
        virtual_host_domains,
        allow_unsigned_payload,
        compact_interval_secs: 0,
        tls_cert: Some(cert.cert_path.clone()),
        tls_key: Some(cert.key_path.clone()),
        ..ServerConfig::default()
    };
    config.keys.insert("test-key".into(), admin_key());
    let server = start_server(config, Arc::clone(&engine))
        .await
        .expect("start tls server");
    (engine, server)
}

fn build_tls_connector(
    cert_der: rustls::pki_types::CertificateDer<'static>,
) -> tokio_rustls::TlsConnector {
    let mut roots = rustls::RootCertStore::empty();
    roots.add(cert_der).expect("add root cert");
    let mut tls_cfg = rustls::ClientConfig::builder_with_provider(Arc::new(
        rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .expect("tls versions")
    .with_root_certificates(roots)
    .with_no_client_auth();
    tls_cfg.alpn_protocols = vec![b"h2".to_vec(), b"http/1.1".to_vec()];
    tokio_rustls::TlsConnector::from(Arc::new(tls_cfg))
}

fn build_sdk_client(addr: SocketAddr, ca_pem: Vec<u8>, retries: u32) -> SokoClient {
    SokoClientBuilder::new(EndpointConfig {
        endpoint_url: format!("https://{addr}"),
        region: "us-east-1".into(),
        addressing: AddressingMode::PathStyle,
    })
    .credentials(admin_creds())
    .ca_cert_pem(ca_pem)
    .max_retries(retries)
    .build()
    .expect("build https client")
}

#[tokio::test]
async fn tls_h2_sdk_operations_and_untrusted_ca_rejection() {
    let dir = tempfile::tempdir().expect("tempdir");
    let cert = generate_cert(
        dir.path(),
        "server",
        vec!["127.0.0.1".into(), "localhost".into()],
    );
    let untrusted = generate_cert(dir.path(), "other", vec!["127.0.0.1".into()]);
    let (_engine, server) = start_tls_server(dir.path(), &cert, Vec::new(), false).await;

    // 1. Verify ALPN negotiates HTTP/2 (h2).
    let connector = build_tls_connector(cert.cert_der.clone());
    let tcp = tokio::net::TcpStream::connect(server.addr)
        .await
        .expect("tcp connect");
    let tls_stream = connector
        .connect(
            rustls::pki_types::ServerName::try_from("127.0.0.1").expect("server name"),
            tcp,
        )
        .await
        .expect("tls handshake");
    assert_eq!(
        tls_stream.get_ref().1.alpn_protocol(),
        Some(b"h2".as_slice())
    );
    drop(tls_stream);

    // 2. Full SDK CRUD, Range GET 206, HEAD, CopyObject, ListObjectsV2, multipart, DELETE over HTTPS/h2.
    let client = build_sdk_client(server.addr, cert.cert_pem.clone(), 2);
    let bucket = BucketName::new("tls-bucket").expect("bucket");
    let key = ObjectKey::new("docs/hello.txt").expect("key");
    let copied = ObjectKey::new("docs/copied.txt").expect("copied key");
    let mp_key = ObjectKey::new("docs/multipart.bin").expect("mp key");

    client.create_bucket(&bucket).await.expect("create bucket");
    let payload = Bytes::from_static(b"0123456789abcdefghijklmnopqrstuvwxyz");
    client
        .put_object(&bucket, &key, payload.clone())
        .await
        .expect("put");

    assert_eq!(
        client.get_object(&bucket, &key).await.expect("get"),
        payload
    );

    // Range GET 206 via CachedClient (issues Range: bytes=4-13 and validates 206 + Content-Range).
    let cached = CachedClient::new(client.clone(), dir.path().join("cache"), "tls-scope".into());
    assert_eq!(
        cached
            .get_object(&bucket, &key, Some((4, 13)))
            .await
            .expect("range get 206"),
        payload.slice(4..=13)
    );

    let head = client.head_object(&bucket, &key).await.expect("head");
    assert_eq!(head.content_length, Some(payload.len() as u64));
    assert!(head.etag.is_some());

    client
        .copy_object(&bucket, &key, &bucket, &copied)
        .await
        .expect("copy");
    assert_eq!(
        client.get_object(&bucket, &copied).await.expect("get copy"),
        payload
    );

    let listing = String::from_utf8(
        client
            .list_objects_v2(&bucket, "docs/")
            .await
            .expect("list")
            .to_vec(),
    )
    .expect("utf8");
    assert!(listing.contains("docs/hello.txt"));
    assert!(listing.contains("docs/copied.txt"));

    // Multipart upload over HTTPS/h2 (6 MiB -> 2 parts with 5 MiB part size).
    let mp_data: Vec<u8> = (0..(5 * 1024 * 1024 + 65_536))
        .map(|i| (i % 251) as u8)
        .collect();
    let mp_input = dir.path().join("mp-input.bin");
    tokio::fs::write(&mp_input, &mp_data)
        .await
        .expect("write mp");
    let upload_opts = UploadOptions {
        part_size: 5 * 1024 * 1024,
        multipart_threshold: 4 * 1024 * 1024,
        concurrency: 2,
        ..UploadOptions::default()
    };
    client
        .upload_file(&mp_input, &bucket, &mp_key, &upload_opts)
        .await
        .expect("multipart upload over tls");
    let mp_head = client.head_object(&bucket, &mp_key).await.expect("mp head");
    assert!(mp_head.etag.expect("mp etag").opaque_tag.ends_with("-2"));
    assert_eq!(
        client.get_object(&bucket, &mp_key).await.expect("mp get"),
        mp_data
    );

    client
        .delete_object(&bucket, &key)
        .await
        .expect("delete key");
    client
        .delete_object(&bucket, &copied)
        .await
        .expect("delete copied");
    client
        .delete_object(&bucket, &mp_key)
        .await
        .expect("delete mp");
    client.delete_bucket(&bucket).await.expect("delete bucket");

    // 3. Untrusted CA on soko-client is rejected with TLS verification error.
    let bad_client = build_sdk_client(server.addr, untrusted.cert_pem, 0);
    let err = bad_client
        .list_buckets()
        .await
        .expect_err("untrusted CA must fail");
    assert!(
        matches!(err, ClientError::TlsValidation(_)),
        "expected TLS validation error, got {err:?}"
    );

    server.shutdown().await.expect("shutdown");
}

fn run_soko_client_cli(
    endpoint: &str,
    ca_cert_flag: Option<&Path>,
    ca_cert_env: Option<&Path>,
    args: &[&str],
) -> Output {
    let binary = Path::new(env!("CARGO_BIN_EXE_soko-server")).with_file_name("soko-client");
    let mut cmd = Command::new(binary);
    cmd.env("SOKO_ACCESS_KEY_ID", "test-key")
        .env("SOKO_SECRET_ACCESS_KEY", "test-secret")
        .env_remove("AWS_SESSION_TOKEN")
        .env_remove("SOKO_CA_CERT")
        .args(["--endpoint", endpoint]);
    if let Some(path) = ca_cert_flag {
        cmd.args(["--ca-cert", path.to_str().expect("utf8 path")]);
    }
    if let Some(path) = ca_cert_env {
        cmd.env("SOKO_CA_CERT", path);
    }
    cmd.args(args)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .output()
        .expect("run soko-client")
}

fn assert_exit(output: &Output, expected: i32) {
    assert_eq!(
        output.status.code(),
        Some(expected),
        "stdout={} stderr={}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn tls_cli_ca_cert_flag_and_env_var() {
    let dir = tempfile::tempdir().expect("tempdir");
    let cert = generate_cert(dir.path(), "cli-srv", vec!["127.0.0.1".into()]);
    let untrusted = generate_cert(dir.path(), "cli-bad", vec!["127.0.0.1".into()]);
    let (_engine, server) = start_tls_server(dir.path(), &cert, Vec::new(), false).await;

    let endpoint = format!("https://{}", server.addr);
    let src_file = dir.path().join("upload.txt");
    let dst_file = dir.path().join("download.txt");
    let content = b"tls-cli-payload-0123456789";
    fs::write(&src_file, content).expect("write src");

    // Test with --ca-cert flag.
    let ca = Some(cert.cert_path.as_path());
    assert_exit(
        &run_soko_client_cli(&endpoint, ca, None, &["mb", "cli-tls"]),
        0,
    );
    assert_exit(
        &run_soko_client_cli(
            &endpoint,
            ca,
            None,
            &["put", src_file.to_str().expect("path"), "s3://cli-tls/obj"],
        ),
        0,
    );
    assert_exit(
        &run_soko_client_cli(&endpoint, ca, None, &["head", "s3://cli-tls/obj"]),
        0,
    );
    assert_exit(
        &run_soko_client_cli(
            &endpoint,
            ca,
            None,
            &["get", "s3://cli-tls/obj", dst_file.to_str().expect("path")],
        ),
        0,
    );
    assert_eq!(fs::read(&dst_file).expect("read dst"), content);

    let cat_out = run_soko_client_cli(&endpoint, ca, None, &["cat", "s3://cli-tls/obj"]);
    assert_exit(&cat_out, 0);
    assert_eq!(cat_out.stdout, content);

    let ls_out = run_soko_client_cli(&endpoint, ca, None, &["ls", "s3://cli-tls/"]);
    assert_exit(&ls_out, 0);
    assert!(String::from_utf8_lossy(&ls_out.stdout).contains("obj"));

    let presign_out = run_soko_client_cli(&endpoint, ca, None, &["presign", "s3://cli-tls/obj"]);
    assert_exit(&presign_out, 0);
    let presigned_url = String::from_utf8_lossy(&presign_out.stdout)
        .trim()
        .to_owned();
    assert!(
        presigned_url.starts_with("https://"),
        "expected https:// presigned URL, got {presigned_url}"
    );

    assert_exit(
        &run_soko_client_cli(&endpoint, ca, None, &["rm", "s3://cli-tls/obj"]),
        0,
    );

    // Test with SOKO_CA_CERT env var (no --ca-cert flag).
    assert_exit(
        &run_soko_client_cli(
            &endpoint,
            None,
            ca,
            &[
                "put",
                src_file.to_str().expect("path"),
                "s3://cli-tls/env-obj",
            ],
        ),
        0,
    );
    let env_cat = run_soko_client_cli(&endpoint, None, ca, &["cat", "s3://cli-tls/env-obj"]);
    assert_exit(&env_cat, 0);
    assert_eq!(env_cat.stdout, content);
    assert_exit(
        &run_soko_client_cli(&endpoint, None, ca, &["rm", "s3://cli-tls/env-obj"]),
        0,
    );
    assert_exit(
        &run_soko_client_cli(&endpoint, None, ca, &["rb", "cli-tls"]),
        0,
    );

    // Untrusted CA via CLI fails non-zero.
    let bad_out = run_soko_client_cli(
        &endpoint,
        Some(untrusted.cert_path.as_path()),
        None,
        &["ls"],
    );
    assert_ne!(bad_out.status.code(), Some(0));

    server.shutdown().await.expect("shutdown");
}

async fn send_h2_request(
    addr: SocketAddr,
    sni: &str,
    cert_der: rustls::pki_types::CertificateDer<'static>,
    request: Request<Full<Bytes>>,
) -> (StatusCode, Bytes) {
    let connector = build_tls_connector(cert_der);
    let tcp = tokio::net::TcpStream::connect(addr)
        .await
        .expect("tcp connect");
    let tls = connector
        .connect(
            rustls::pki_types::ServerName::try_from(sni.to_owned()).expect("sni"),
            tcp,
        )
        .await
        .expect("tls connect");
    assert_eq!(tls.get_ref().1.alpn_protocol(), Some(b"h2".as_slice()));
    let (mut sender, conn) = http2::handshake(TokioExecutor::new(), TokioIo::new(tls))
        .await
        .expect("h2 handshake");
    let driver = tokio::spawn(conn);
    let response = sender.send_request(request).await.expect("h2 send");
    let status = response.status();
    let body = response
        .into_body()
        .collect()
        .await
        .expect("h2 body")
        .to_bytes();
    drop(sender);
    let _ = driver.await;
    (status, body)
}

#[tokio::test]
async fn h2_authority_normalization_path_vhost_and_conflict() {
    let dir = tempfile::tempdir().expect("tempdir");
    let cert = generate_cert(
        dir.path(),
        "vhost",
        vec![
            "127.0.0.1".into(),
            "localhost".into(),
            "s3.local".into(),
            "mybucket.s3.local".into(),
        ],
    );
    let (engine, server) =
        start_tls_server(dir.path(), &cert, vec!["s3.local".into()], false).await;

    engine.create_bucket("mybucket", false).expect("bucket");
    let mut writer = engine.begin_blob_write(Some(5)).expect("stage");
    writer.write_all(b"hello").expect("write");
    let staged = writer.finish().expect("finish");
    engine
        .publish_blob(
            "mybucket",
            "item.txt",
            staged,
            "text/plain".into(),
            Default::default(),
            |_| Ok(()),
        )
        .expect("commit");

    let build_signed_h2 = |authority: &str, path: &str, conflicting_host: Option<&str>| {
        let mut head = HttpRequestHead {
            method: Method::GET,
            uri: format!("https://{authority}{path}"),
            headers: vec![("host".into(), authority.to_owned())],
        };
        sign_request(
            &mut head,
            &admin_creds(),
            "us-east-1",
            &PayloadHashMode::ExactSha256(hex::encode(Sha256::digest(b""))),
            now_ts(),
        )
        .expect("sign");

        let mut builder = Request::builder().method(Method::GET).uri(&head.uri);
        for (name, value) in &head.headers {
            // Omit `host` header so HTTP/2 carries only `:authority`, unless testing conflict.
            if name.eq_ignore_ascii_case("host") {
                continue;
            }
            builder = builder.header(name.as_str(), value.as_str());
        }
        if let Some(conflict) = conflicting_host {
            builder = builder.header(header::HOST, conflict);
        }
        builder.body(Full::new(Bytes::new())).expect("build req")
    };

    // 1. PathStyle over h2 with `:authority` only (no `host` header).
    let path_authority = server.addr.to_string();
    let (status, body) = send_h2_request(
        server.addr,
        "127.0.0.1",
        cert.cert_der.clone(),
        build_signed_h2(&path_authority, "/mybucket/item.txt", None),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(body, Bytes::from_static(b"hello"));

    // 2. VirtualHost over h2 with `:authority` only (no `host` header).
    let vhost_authority = format!("mybucket.s3.local:{}", server.addr.port());
    let (status, body) = send_h2_request(
        server.addr,
        "mybucket.s3.local",
        cert.cert_der.clone(),
        build_signed_h2(&vhost_authority, "/item.txt", None),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(body, Bytes::from_static(b"hello"));

    // 3. Conflicting `host` header and `:authority` -> 400 InvalidRequest.
    let (status, body) = send_h2_request(
        server.addr,
        "127.0.0.1",
        cert.cert_der.clone(),
        build_signed_h2(&path_authority, "/mybucket/item.txt", Some("other.example")),
    )
    .await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert!(String::from_utf8_lossy(&body).contains("InvalidRequest"));

    server.shutdown().await.expect("shutdown");
}

#[allow(clippy::too_many_arguments)]
async fn send_signed_wire(
    transport: &HyperTransport,
    scheme: &str,
    addr: SocketAddr,
    method: Method,
    path: &str,
    body: Bytes,
    extra_headers: &[(&str, &str)],
    payload_mode: PayloadHashMode,
    creds: &Credentials,
) -> (HttpResponseHead, Bytes) {
    let mut head = HttpRequestHead {
        method,
        uri: format!("{scheme}://{addr}{path}"),
        headers: vec![("host".into(), addr.to_string())],
    };
    head.headers.extend(
        extra_headers
            .iter()
            .map(|(k, v)| ((*k).to_owned(), (*v).to_owned())),
    );
    sign_request(&mut head, creds, "us-east-1", &payload_mode, now_ts()).expect("sign");
    transport
        .send(TransportRequest { head, body })
        .await
        .expect("send")
        .bytes()
        .await
        .expect("collect")
}

#[tokio::test]
async fn unified_tls_unsigned_payload_policy_across_all_body_ops() {
    let dir = tempfile::tempdir().expect("tempdir");
    let cert = generate_cert(dir.path(), "unsigned", vec!["127.0.0.1".into()]);

    // Server A: HTTPS with allow_unsigned_payload = false.
    let (tls_engine, tls_server) = start_tls_server(dir.path(), &cert, Vec::new(), false).await;
    tls_engine.create_bucket("box", false).expect("tls bucket");

    // Server B: Plaintext HTTP/1.1 with allow_unsigned_payload = false.
    let plain_dir = dir.path().join("plain");
    let plain_engine =
        Arc::new(StorageEngine::open(StorageConfig::new(plain_dir.clone())).expect("plain open"));
    plain_engine
        .create_bucket("box", false)
        .expect("plain bucket");
    let mut plain_cfg = ServerConfig {
        listen: SocketAddr::from(([127, 0, 0, 1], 0)),
        data_dir: plain_dir,
        allow_unsigned_payload: false,
        zero_copy: ZeroCopyMode::Auto,
        compact_interval_secs: 0,
        ..ServerConfig::default()
    };
    plain_cfg.keys.insert("test-key".into(), admin_key());
    let plain_server = start_server(plain_cfg, Arc::clone(&plain_engine))
        .await
        .expect("plain server");

    let tls_tx = HyperTransport::with_ca_cert_pem(4, Some(&cert.cert_pem)).expect("tls transport");
    let plain_tx = HyperTransport::new(4);
    let creds = admin_creds();
    let bad_creds = Credentials {
        access_key_id: "test-key".into(),
        secret_access_key: "wrong-secret".into(),
        session_token: None,
    };

    // --- Over TLS with allow_unsigned_payload = false ---
    // 1. PutObject with UNSIGNED-PAYLOAD succeeds.
    let (head, _) = send_signed_wire(
        &tls_tx,
        "https",
        tls_server.addr,
        Method::PUT,
        "/box/put-unsigned",
        Bytes::from_static(b"tls-unsigned-ok"),
        &[],
        PayloadHashMode::UnsignedPayload,
        &creds,
    )
    .await;
    assert_eq!(head.status, 200);

    // 2. Content-MD5 mismatch still fails 400 BadDigest over TLS.
    let bad_md5 = base64::engine::general_purpose::STANDARD.encode(Md5::digest(b"different"));
    let (head, body) = send_signed_wire(
        &tls_tx,
        "https",
        tls_server.addr,
        Method::PUT,
        "/box/bad-md5",
        Bytes::from_static(b"actual-bytes"),
        &[("content-md5", &bad_md5)],
        PayloadHashMode::UnsignedPayload,
        &creds,
    )
    .await;
    assert_eq!(head.status, 400);
    assert!(String::from_utf8_lossy(&body).contains("BadDigest"));

    // 3. Invalid SigV4 still fails 403 over TLS.
    let (head, _) = send_signed_wire(
        &tls_tx,
        "https",
        tls_server.addr,
        Method::PUT,
        "/box/bad-sig",
        Bytes::from_static(b"data"),
        &[],
        PayloadHashMode::UnsignedPayload,
        &bad_creds,
    )
    .await;
    assert_eq!(head.status, 403);

    // 4. UploadPart + CompleteMultipartUpload with UNSIGNED-PAYLOAD succeed over TLS.
    let (head, body) = send_signed_wire(
        &tls_tx,
        "https",
        tls_server.addr,
        Method::POST,
        "/box/mp-unsigned?uploads=",
        Bytes::new(),
        &[],
        PayloadHashMode::ExactSha256(hex::encode(Sha256::digest(b""))),
        &creds,
    )
    .await;
    assert_eq!(head.status, 200);
    let upload_id =
        soko_s3_core::xml::parse_create_multipart_xml(std::str::from_utf8(&body).expect("utf8"))
            .expect("parse upload id")
            .upload_id;

    let part_path = format!("/box/mp-unsigned?partNumber=1&uploadId={upload_id}");
    let (head, _) = send_signed_wire(
        &tls_tx,
        "https",
        tls_server.addr,
        Method::PUT,
        &part_path,
        Bytes::from_static(b"part-one-body"),
        &[],
        PayloadHashMode::UnsignedPayload,
        &creds,
    )
    .await;
    assert_eq!(head.status, 200);
    let part_etag = head
        .headers
        .iter()
        .find(|(k, _)| k.eq_ignore_ascii_case("etag"))
        .expect("part etag")
        .1
        .clone();

    let complete_xml = format!(
        "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>{part_etag}</ETag></Part></CompleteMultipartUpload>"
    );
    let complete_path = format!("/box/mp-unsigned?uploadId={upload_id}");
    let (head, _) = send_signed_wire(
        &tls_tx,
        "https",
        tls_server.addr,
        Method::POST,
        &complete_path,
        Bytes::from(complete_xml.clone()),
        &[],
        PayloadHashMode::UnsignedPayload,
        &creds,
    )
    .await;
    assert_eq!(head.status, 200);

    // 5. DeleteObjects with UNSIGNED-PAYLOAD succeeds over TLS.
    let del_xml = soko_s3_core::xml::encode_delete_objects_request_xml(
        &soko_s3_core::xml::DeleteObjectsRequest {
            keys: vec!["put-unsigned".into(), "mp-unsigned".into()],
            quiet: false,
        },
    )
    .expect("del xml");
    let del_md5 = base64::engine::general_purpose::STANDARD.encode(Md5::digest(del_xml.as_bytes()));
    let (head, _) = send_signed_wire(
        &tls_tx,
        "https",
        tls_server.addr,
        Method::POST,
        "/box?delete",
        Bytes::from(del_xml.clone()),
        &[("content-md5", &del_md5)],
        PayloadHashMode::UnsignedPayload,
        &creds,
    )
    .await;
    assert_eq!(head.status, 200);

    // --- Over Plaintext HTTP/1.1 with allow_unsigned_payload = false ---
    // All 4 body-carrying ops with UNSIGNED-PAYLOAD remain rejected (403).
    let (head, _) = send_signed_wire(
        &plain_tx,
        "http",
        plain_server.addr,
        Method::PUT,
        "/box/plain-put",
        Bytes::from_static(b"nope"),
        &[],
        PayloadHashMode::UnsignedPayload,
        &creds,
    )
    .await;
    assert_eq!(head.status, 403);

    // Create a multipart upload on plaintext (using exact sha256) so we can test UploadPart & Complete.
    let (head, body) = send_signed_wire(
        &plain_tx,
        "http",
        plain_server.addr,
        Method::POST,
        "/box/plain-mp?uploads=",
        Bytes::new(),
        &[],
        PayloadHashMode::ExactSha256(hex::encode(Sha256::digest(b""))),
        &creds,
    )
    .await;
    assert_eq!(head.status, 200);
    let plain_uid =
        soko_s3_core::xml::parse_create_multipart_xml(std::str::from_utf8(&body).expect("utf8"))
            .expect("plain uid")
            .upload_id;

    let (head, _) = send_signed_wire(
        &plain_tx,
        "http",
        plain_server.addr,
        Method::PUT,
        &format!("/box/plain-mp?partNumber=1&uploadId={plain_uid}"),
        Bytes::from_static(b"part"),
        &[],
        PayloadHashMode::UnsignedPayload,
        &creds,
    )
    .await;
    assert_eq!(head.status, 403);

    let (head, _) = send_signed_wire(
        &plain_tx,
        "http",
        plain_server.addr,
        Method::POST,
        &format!("/box/plain-mp?uploadId={plain_uid}"),
        Bytes::from(complete_xml),
        &[],
        PayloadHashMode::UnsignedPayload,
        &creds,
    )
    .await;
    assert_eq!(head.status, 403);

    let (head, _) = send_signed_wire(
        &plain_tx,
        "http",
        plain_server.addr,
        Method::POST,
        "/box?delete",
        Bytes::from(del_xml),
        &[("content-md5", &del_md5)],
        PayloadHashMode::UnsignedPayload,
        &creds,
    )
    .await;
    assert_eq!(head.status, 403);

    tls_server.shutdown().await.expect("tls shutdown");
    plain_server.shutdown().await.expect("plain shutdown");
}
