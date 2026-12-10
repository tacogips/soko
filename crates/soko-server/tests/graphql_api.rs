use bytes::Bytes;
use http::Method;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use soko_client::{AsyncTransport, HyperTransport, TransportRequest};
use soko_s3_core::{
    sigv4::{self, PayloadHashMode},
    types::{Credentials, HttpRequestHead, Timestamp},
};
use soko_server::{
    config::ServerConfig,
    server::{RunningServer, start_server_with_clock},
};
use soko_storage::{StorageConfig, StorageEngine};
use std::{net::SocketAddr, sync::Arc};

const NOW: Timestamp = Timestamp(1_445_412_480);

pub(crate) async fn server(config: ServerConfig, root: &std::path::Path) -> RunningServer {
    let engine = Arc::new(StorageEngine::open(StorageConfig::new(root.into())).expect("storage"));
    start_server_with_clock(config, engine, Arc::new(|| NOW))
        .await
        .expect("server")
}

pub(crate) fn config() -> ServerConfig {
    let mut config = ServerConfig {
        listen: "127.0.0.1:0".parse().expect("address"),
        compact_interval_secs: 0,
        ..Default::default()
    };
    config.add_bootstrap_key("test-key".into(), "test-secret".into());
    config
}

pub(crate) async fn request(
    addr: SocketAddr,
    method: Method,
    path: &str,
    body: Vec<u8>,
    signed: bool,
    extra: &[(&str, &str)],
) -> (u16, Bytes) {
    let body = Bytes::from(body);
    let mut head = HttpRequestHead {
        method,
        uri: format!("http://{addr}{path}"),
        headers: vec![("host".into(), addr.to_string())],
    };
    head.headers
        .extend(extra.iter().map(|(k, v)| ((*k).into(), (*v).into())));
    if signed {
        let creds = Credentials {
            access_key_id: "test-key".into(),
            secret_access_key: "test-secret".into(),
            session_token: None,
        };
        sigv4::sign_request(
            &mut head,
            &creds,
            "us-east-1",
            &PayloadHashMode::ExactSha256(hex::encode(Sha256::digest(&body))),
            NOW,
        )
        .expect("sign");
    }
    let response = HyperTransport::new(4)
        .send(TransportRequest { head, body })
        .await
        .expect("request");
    let (head, body) = response.bytes().await.expect("body");
    (head.status, body)
}

pub(crate) async fn graphql(
    addr: SocketAddr,
    query: &str,
    variables: Value,
    signed: bool,
) -> (u16, Value) {
    let body = serde_json::to_vec(&json!({"query": query, "variables": variables})).expect("json");
    let (status, body) = request(
        addr,
        Method::POST,
        "/graphql",
        body,
        signed,
        &[("content-type", "application/json")],
    )
    .await;
    (
        status,
        serde_json::from_slice(&body).expect("JSON response"),
    )
}

#[tokio::test]
async fn graphql_crud_variables_fragments_and_s3_round_trip() {
    let dir = tempfile::tempdir().expect("tempdir");
    let server = server(config(), dir.path()).await;
    let addr = server.addr;
    let (status, response) = graphql(
        addr,
        "mutation { createBucket(name: \"photos\") { name } }",
        json!({}),
        true,
    )
    .await;
    assert_eq!(status, 200, "{response}");
    assert_eq!(response["data"]["createBucket"]["name"], "photos");
    let (status, response) = graphql(addr, "mutation { putObject(bucket: \"photos\", key: \"a.txt\", content: \"hello\", contentType: \"text/plain\", userMeta: [{key: \"author\", value: \"test\"}]) { key size contentType } }", json!({}), true).await;
    assert_eq!(status, 200, "{response}");
    assert_eq!(response["data"]["putObject"]["size"], 5);
    let (status, response) = graphql(addr, "query Read($off: UInt64!, $show: Boolean!) { alias: object(bucket: \"photos\", key: \"a.txt\", offset: $off, length: 3) { ...Slice content @include(if: $show) } bucket(name: \"photos\") { __typename name } } fragment Slice on ObjectData { size byteLength }", json!({"off": 1, "show": true}), true).await;
    assert_eq!(status, 200, "{response}");
    assert_eq!(response["data"]["alias"]["size"], 5);
    assert_eq!(response["data"]["alias"]["byteLength"], 3);
    assert_eq!(response["data"]["alias"]["content"], "ell");
    assert_eq!(response["data"]["bucket"]["__typename"], "Bucket");
    let (status, body) = request(addr, Method::GET, "/photos/a.txt", vec![], true, &[]).await;
    assert_eq!(status, 200);
    assert_eq!(body, Bytes::from_static(b"hello"));
    let (status, response) = graphql(addr, "{ buckets { name } objects(bucket: \"photos\") { objects { key size } } headObject(bucket: \"photos\", key: \"a.txt\") { size userMeta { key value } } }", json!({}), true).await;
    assert_eq!(status, 200, "{response}");
    assert_eq!(response["data"]["objects"]["objects"][0]["key"], "a.txt");
    assert_eq!(
        response["data"]["headObject"]["userMeta"][0]["value"],
        "test"
    );
    let (_, response) = graphql(addr, "mutation { deleteObject(bucket: \"photos\", key: \"a.txt\") deleteBucket(name: \"photos\") }", json!({}), true).await;
    assert_eq!(response["data"]["deleteObject"], true, "{response}");
    assert_eq!(response["data"]["deleteBucket"], true, "{response}");
    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn exact_route_coexists_with_graphql_bucket() {
    let dir = tempfile::tempdir().expect("tempdir");
    let server = server(config(), dir.path()).await;
    let addr = server.addr;
    assert_eq!(
        request(addr, Method::PUT, "/graphql", vec![], true, &[])
            .await
            .0,
        200
    );
    assert_eq!(
        request(addr, Method::GET, "/graphql", vec![], true, &[])
            .await
            .0,
        200
    );
    let (status, body) = request(
        addr,
        Method::POST,
        "/graphql?delete",
        b"<Delete></Delete>".to_vec(),
        true,
        &[],
    )
    .await;
    assert_ne!(status, 415, "S3 route was intercepted: {body:?}");
    let (status, response) = graphql(
        addr,
        "{ bucket(name: \"graphql\") { name } }",
        json!({}),
        true,
    )
    .await;
    assert_eq!(status, 200, "{response}");
    assert_eq!(response["data"]["bucket"]["name"], "graphql");
    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn mounted_sparse_object_accepts_uint64_offsets() {
    use soko_adapters::{LocalDirMountConfig, MountBackendConfig};
    use soko_server::config::MountEntryConfig;
    use std::io::{Seek, SeekFrom, Write};

    let dir = tempfile::tempdir().expect("tempdir");
    let root = dir.path().join("mounted");
    std::fs::create_dir_all(&root).expect("mount root");
    let mut file = std::fs::File::create(root.join("sparse")).expect("sparse file");
    file.set_len(2_147_483_648 + 16).expect("set sparse length");
    file.seek(SeekFrom::Start(2_147_483_648)).expect("seek");
    file.write_all(b"0123456789abcdef").expect("write");
    let mut cfg = config();
    cfg.mounts.push(MountEntryConfig {
        bucket: "mount-bucket".into(),
        public_read: false,
        config: MountBackendConfig::LocalDir(LocalDirMountConfig {
            root_path: root,
            read_only: false,
        }),
    });
    let server = server(cfg, &dir.path().join("data")).await;
    let (status, response) = graphql(server.addr, "query Slice($offset: UInt64!, $length: UInt64!) { object(bucket: \"mount-bucket\", key: \"sparse\", offset: $offset, length: $length) { size byteLength content } }", json!({"offset": 2_147_483_648u64, "length": 16}), true).await;
    assert_eq!(status, 200, "{response}");
    assert_eq!(response["data"]["object"]["size"], 2_147_483_664u64);
    assert_eq!(response["data"]["object"]["byteLength"], 16);
    assert_eq!(response["data"]["object"]["content"], "0123456789abcdef");
    let (_, response) = graphql(server.addr, "{ object(bucket: \"mount-bucket\", key: \"sparse\", offset: 18446744073709551615, length: 1) { content } }", json!({}), true).await;
    assert_eq!(
        response["errors"][0]["extensions"]["code"], "RANGE_NOT_SATISFIABLE",
        "{response}"
    );
    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn mounted_read_write_and_read_only_behavior() {
    use soko_adapters::{LocalDirMountConfig, MountBackendConfig};
    use soko_server::config::MountEntryConfig;
    let dir = tempfile::tempdir().expect("tempdir");
    let rw = dir.path().join("rw");
    let ro = dir.path().join("ro");
    std::fs::create_dir_all(&rw).expect("rw directory");
    std::fs::create_dir_all(&ro).expect("ro directory");
    std::fs::write(ro.join("existing"), b"keep").expect("seed object");
    let mut cfg = config();
    for (bucket, root, read_only) in [
        ("mount-rw", rw.clone(), false),
        ("mount-ro", ro.clone(), true),
    ] {
        cfg.mounts.push(MountEntryConfig {
            bucket: bucket.into(),
            public_read: false,
            config: MountBackendConfig::LocalDir(LocalDirMountConfig {
                root_path: root,
                read_only,
            }),
        });
    }
    let server = server(cfg, &dir.path().join("data")).await;
    let (_, response) = graphql(server.addr, "mutation { putObject(bucket: \"mount-rw\", key: \"new\", content: \"hello\") { key size } }", json!({}), true).await;
    assert_eq!(response["data"]["putObject"]["size"], 5, "{response}");
    assert_eq!(
        std::fs::read(rw.join("new")).expect("mounted write"),
        b"hello"
    );
    let (_, response) = graphql(server.addr, "{ object(bucket: \"mount-ro\", key: \"existing\", offset: 4, length: 0) { byteLength content } }", json!({}), true).await;
    assert_eq!(response["data"]["object"]["byteLength"], 0, "{response}");
    assert_eq!(response["data"]["object"]["content"], "");
    let (_, response) = graphql(server.addr, "mutation { putObject(bucket: \"mount-ro\", key: \"existing\", content: \"changed\") { key } }", json!({}), true).await;
    assert_eq!(
        response["errors"][0]["extensions"]["code"], "FORBIDDEN",
        "{response}"
    );
    assert_eq!(
        std::fs::read(ro.join("existing")).expect("original"),
        b"keep"
    );
    server.shutdown().await.expect("shutdown");
}
