#[path = "graphql_api.rs"]
mod support;

use http::Method;
use serde_json::json;

#[tokio::test]
async fn anonymous_and_invalid_authorization_fail_closed() {
    let dir = tempfile::tempdir().expect("tempdir");
    let server = support::server(support::config(), dir.path()).await;
    let addr = server.addr;
    let (_, response) = support::graphql(
        addr,
        "mutation { createBucket(name: \"public\", publicRead: true) { name } }",
        json!({}),
        true,
    )
    .await;
    assert_eq!(
        response["data"]["createBucket"]["name"], "public",
        "{response}"
    );
    let (status, response) = support::graphql(
        addr,
        "{ bucket(name: \"public\") { name } }",
        json!({}),
        false,
    )
    .await;
    assert_eq!(status, 200, "{response}");
    assert_eq!(response["data"]["bucket"]["name"], "public");
    let (status, _) = support::graphql(
        addr,
        "mutation { createBucket(name: \"nope\") { name } }",
        json!({}),
        false,
    )
    .await;
    assert_eq!(status, 403);
    let (_, response) = support::graphql(
        addr,
        "{ bucket(name: \"missing\") { name } }",
        json!({}),
        false,
    )
    .await;
    assert_eq!(
        response["errors"][0]["extensions"]["code"], "FORBIDDEN",
        "{response}"
    );
    let body = serde_json::to_vec(&json!({"query": "{ bucket(name: \"public\") { name } }"}))
        .expect("json");
    let (status, _) = support::request(
        addr,
        Method::POST,
        "/graphql",
        body,
        false,
        &[
            ("content-type", "application/json"),
            ("authorization", "invalid"),
        ],
    )
    .await;
    assert_eq!(status, 403);
    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn read_only_key_cannot_mutate_and_limits_fail_before_execution() {
    let dir = tempfile::tempdir().expect("tempdir");
    let mut config = support::config();
    let key = config.keys.get_mut("test-key").expect("key");
    key.caps.can_write = false;
    key.caps.can_delete = false;
    key.caps.can_admin = false;
    let server = support::server(config, dir.path()).await;
    let addr = server.addr;
    let (status, _) = support::graphql(
        addr,
        "mutation { createBucket(name: \"forbidden\") { name } }",
        json!({}),
        true,
    )
    .await;
    assert_eq!(status, 403);
    let fields = (0..256)
        .map(|i| format!("a{i}: __typename "))
        .collect::<String>();
    let (status, response) =
        support::graphql(addr, &format!("{{ {fields} }}"), json!({}), true).await;
    assert_eq!(status, 400, "{response}");
    assert_eq!(
        response["errors"][0]["extensions"]["code"], "VALIDATION_ERROR",
        "{response}"
    );
    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn invalid_metadata_does_not_publish_object() {
    let dir = tempfile::tempdir().expect("tempdir");
    let server = support::server(support::config(), dir.path()).await;
    let addr = server.addr;
    let (_, response) = support::graphql(
        addr,
        "mutation { createBucket(name: \"valid-bucket\") { name } }",
        json!({}),
        true,
    )
    .await;
    assert_eq!(
        response["data"]["createBucket"]["name"], "valid-bucket",
        "{response}"
    );
    for query in [
        "mutation { putObject(bucket: \"valid-bucket\", key: \"a/../bad\", content: \"x\") { key } }",
        "mutation { putObject(bucket: \"valid-bucket\", key: \"bad\", content: \"x\", contentType: \"bad\\nvalue\") { key } }",
    ] {
        let (_, response) = support::graphql(addr, query, json!({}), true).await;
        assert_eq!(
            response["errors"][0]["extensions"]["code"], "BAD_USER_INPUT",
            "{response}"
        );
    }
    let (_, response) = support::graphql(
        addr,
        "{ headObject(bucket: \"valid-bucket\", key: \"bad\") { key } }",
        json!({}),
        true,
    )
    .await;
    assert!(response["data"]["headObject"].is_null(), "{response}");
    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn utf8_escape_failure_keeps_raw_read_budget_spent() {
    let dir = tempfile::tempdir().expect("tempdir");
    let server = support::server(support::config(), dir.path()).await;
    let addr = server.addr;
    assert_eq!(
        support::request(addr, Method::PUT, "/budget-bucket", vec![], true, &[])
            .await
            .0,
        200
    );
    let (status, _) = support::request(
        addr,
        Method::PUT,
        "/budget-bucket/nuls",
        vec![0; 4 * 1024 * 1024],
        true,
        &[],
    )
    .await;
    assert_eq!(status, 200);
    let (_, response) = support::graphql(addr, "{ first: object(bucket: \"budget-bucket\", key: \"nuls\", encoding: UTF8) { content } second: object(bucket: \"budget-bucket\", key: \"nuls\", length: 1) { content } }", json!({}), true).await;
    let errors = response["errors"].as_array().expect("errors");
    assert_eq!(errors.len(), 2, "{response}");
    assert_eq!(errors[0]["extensions"]["code"], "PAYLOAD_TOO_LARGE");
    assert_eq!(errors[1]["extensions"]["code"], "PAYLOAD_TOO_LARGE");
    let (status, response) = support::graphql(addr, "{ object(bucket: \"budget-bucket\", key: \"nuls\", encoding: BASE64) { byteLength content } }", json!({}), true).await;
    assert_eq!(status, 200, "{response}");
    assert_eq!(response["data"]["object"]["byteLength"], 4 * 1024 * 1024);
    assert_eq!(
        response["data"]["object"]["content"]
            .as_str()
            .expect("base64")
            .len(),
        5_592_408
    );
    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn bucket_scope_is_checked_before_missing_bucket_is_disclosed() {
    use soko_s3_core::types::BucketScope;
    use soko_storage::{StorageConfig, StorageEngine};
    let dir = tempfile::tempdir().expect("tempdir");
    {
        let engine = StorageEngine::open(StorageConfig::new(dir.path().into())).expect("storage");
        engine.create_bucket("alpha", false).expect("bucket");
    }
    let mut cfg = support::config();
    cfg.keys.get_mut("test-key").expect("key").scope = BucketScope::AllowList(vec!["alpha".into()]);
    let server = support::server(cfg, dir.path()).await;
    let (_, response) = support::graphql(
        server.addr,
        "{ allowed: bucket(name: \"alpha\") { name } denied: bucket(name: \"beta\") { name } }",
        json!({}),
        true,
    )
    .await;
    assert_eq!(response["data"]["allowed"]["name"], "alpha", "{response}");
    assert_eq!(
        response["errors"][0]["extensions"]["code"], "FORBIDDEN",
        "{response}"
    );
    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn escaped_request_body_cap_and_base64_boundary() {
    use base64::{Engine as _, engine::general_purpose::STANDARD};
    let dir = tempfile::tempdir().expect("tempdir");
    let server = support::server(support::config(), dir.path()).await;
    let addr = server.addr;
    assert_eq!(
        support::request(addr, Method::PUT, "/body-bucket", vec![], true, &[])
            .await
            .0,
        200
    );
    let query = "mutation Put($value: String!) { putObject(bucket: \"body-bucket\", key: \"utf8\", content: $value, encoding: UTF8) { size } }";
    let (status, _) = support::graphql(
        addr,
        query,
        json!({"value": "\n".repeat(3 * 1024 * 1024)}),
        true,
    )
    .await;
    assert_eq!(status, 413);
    let query = "mutation Put($value: String!) { putObject(bucket: \"body-bucket\", key: \"base64\", content: $value, encoding: BASE64) { size } }";
    let data = vec![b'\n'; 3 * 1024 * 1024];
    let (status, response) =
        support::graphql(addr, query, json!({"value": STANDARD.encode(data)}), true).await;
    assert_eq!(status, 200, "{response}");
    assert_eq!(response["data"]["putObject"]["size"], 3 * 1024 * 1024);
    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn invalid_mutation_selection_cannot_create_bucket() {
    let dir = tempfile::tempdir().expect("tempdir");
    let server = support::server(support::config(), dir.path()).await;
    let (status, response) = support::graphql(
        server.addr,
        "mutation { createBucket(name: \"must-not-exist\") { missingField } }",
        json!({}),
        true,
    )
    .await;
    assert_eq!(status, 400, "{response}");
    assert_eq!(
        response["errors"][0]["extensions"]["code"], "VALIDATION_ERROR",
        "{response}"
    );
    let (_, response) = support::graphql(
        server.addr,
        "{ bucket(name: \"must-not-exist\") { name } }",
        json!({}),
        true,
    )
    .await;
    assert!(response["data"]["bucket"].is_null(), "{response}");
    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn repeated_content_aliases_cannot_exceed_response_budget() {
    let dir = tempfile::tempdir().expect("tempdir");
    let server = support::server(support::config(), dir.path()).await;
    let addr = server.addr;
    assert_eq!(
        support::request(addr, Method::PUT, "/alias-bucket", vec![], true, &[])
            .await
            .0,
        200
    );
    assert_eq!(
        support::request(
            addr,
            Method::PUT,
            "/alias-bucket/data",
            vec![b'x'; 4 * 1024 * 1024],
            true,
            &[]
        )
        .await
        .0,
        200
    );
    let body = serde_json::to_vec(&json!({"query": "{ object(bucket: \"alias-bucket\", key: \"data\", encoding: BASE64) { first: content second: content third: content } }"})).expect("json");
    let (_, body) = support::request(
        addr,
        Method::POST,
        "/graphql",
        body,
        true,
        &[("content-type", "application/json")],
    )
    .await;
    assert!(
        body.len() <= 9 * 1024 * 1024,
        "response exceeded configured limit: {}",
        body.len()
    );
    let response: serde_json::Value = serde_json::from_slice(&body).expect("JSON response");
    assert!(
        response["errors"].as_array().is_some_and(|errors| errors
            .iter()
            .any(|error| error["extensions"]["code"] == "PAYLOAD_TOO_LARGE")),
        "missing budget error"
    );
    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn repeated_list_aliases_charge_each_returned_item() {
    use soko_adapters::{LocalDirMountConfig, MountBackendConfig};
    use soko_server::config::MountEntryConfig;
    let dir = tempfile::tempdir().expect("tempdir");
    let root = dir.path().join("objects");
    std::fs::create_dir_all(&root).expect("mount root");
    for i in 0..1000 {
        std::fs::write(root.join(format!("file-{i:04}")), b"").expect("object");
    }
    let mut cfg = support::config();
    cfg.mounts.push(MountEntryConfig {
        bucket: "list-bucket".into(),
        public_read: false,
        config: MountBackendConfig::LocalDir(LocalDirMountConfig {
            root_path: root,
            read_only: false,
        }),
    });
    let server = support::server(cfg, &dir.path().join("data")).await;
    let (_, response) = support::graphql(server.addr, "{ objects(bucket: \"list-bucket\", maxKeys: 1000) { first: objects { key } second: objects { key } third: objects { key } } }", json!({}), true).await;
    assert!(
        response["errors"].as_array().is_some_and(|errors| errors
            .iter()
            .any(|error| error["extensions"]["code"] == "PAYLOAD_TOO_LARGE")),
        "{response}"
    );
    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn metadata_limits_reject_before_publication_and_valid_boundary_round_trips() {
    let dir = tempfile::tempdir().expect("tempdir");
    let server = support::server(support::config(), dir.path()).await;
    let addr = server.addr;
    assert_eq!(
        support::request(addr, Method::PUT, "/meta-bucket", vec![], true, &[])
            .await
            .0,
        200
    );
    let query = "mutation Put($key: String!, $type: String!, $meta: [UserMetaInput!]) { putObject(bucket: \"meta-bucket\", key: $key, content: \"data\", contentType: $type, userMeta: $meta) { contentType userMeta { key value } } }";
    let valid_type = format!("text/plain;{}", "x".repeat(245));
    assert_eq!(valid_type.len(), 256);
    let (_, response) = support::graphql(
        addr,
        query,
        json!({"key": "valid", "type": valid_type, "meta": [{"key": "label", "value": "works"}]}),
        true,
    )
    .await;
    assert_eq!(
        response["data"]["putObject"]["contentType"]
            .as_str()
            .expect("type")
            .len(),
        256,
        "{response}"
    );
    assert_eq!(
        support::request(addr, Method::HEAD, "/meta-bucket/valid", vec![], true, &[])
            .await
            .0,
        200
    );
    let (status, body) =
        support::request(addr, Method::GET, "/meta-bucket/valid", vec![], true, &[]).await;
    assert_eq!(status, 200);
    assert_eq!(body.as_ref(), b"data");
    let entries: Vec<_> = (0..65)
        .map(|i| json!({"key": format!("key{i}"), "value": "v"}))
        .collect();
    let cases = [
        json!({"type": "x".repeat(257), "meta": []}),
        json!({"type": "x".repeat(1024 * 1024), "meta": []}),
        json!({"type": "text/plain", "meta": entries}),
        json!({"type": "text/plain", "meta": [{"key": "k", "value": "x".repeat(2048)}]}),
        json!({"type": "text/plain", "meta": [{"key": "Name", "value": "x"}, {"key": "name", "value": "y"}]}),
        json!({"type": "text/plain", "meta": [{"key": "k", "value": "bad\nvalue"}]}),
    ];
    for (i, case) in cases.into_iter().enumerate() {
        let key = format!("invalid-{i}");
        let (_, response) = support::graphql(
            addr,
            query,
            json!({"key": key, "type": case["type"], "meta": case["meta"]}),
            true,
        )
        .await;
        assert_eq!(
            response["errors"][0]["extensions"]["code"], "BAD_USER_INPUT",
            "case {i}: {response}"
        );
        assert_eq!(
            support::request(
                addr,
                Method::HEAD,
                &format!("/meta-bucket/invalid-{i}"),
                vec![],
                true,
                &[]
            )
            .await
            .0,
            404
        );
    }
    server.shutdown().await.expect("shutdown");
}

#[tokio::test]
async fn buckets_list_enforces_operation_item_limit() {
    use soko_adapters::{LocalDirMountConfig, MountBackendConfig};
    use soko_server::config::MountEntryConfig;
    let dir = tempfile::tempdir().expect("tempdir");
    let root = dir.path().join("mount");
    std::fs::create_dir_all(&root).expect("mount root");
    let mut cfg = support::config();
    for i in 0..2001 {
        cfg.mounts.push(MountEntryConfig {
            bucket: format!("bucket-{i:04}"),
            public_read: false,
            config: MountBackendConfig::LocalDir(LocalDirMountConfig {
                root_path: root.clone(),
                read_only: false,
            }),
        });
    }
    let server = support::server(cfg, &dir.path().join("data")).await;
    let (_, response) =
        support::graphql(server.addr, "{ buckets { name } }", json!({}), true).await;
    assert!(
        response["errors"].as_array().is_some_and(|errors| errors
            .iter()
            .any(|error| error["extensions"]["code"] == "PAYLOAD_TOO_LARGE")),
        "expected budget error"
    );
    server.shutdown().await.expect("shutdown");
}
