use soko_s3_core::{
    auth::{ResolvedRoute, resolve_route},
    types::{BucketName, HttpRequestHead, ObjectKey},
};

fn request(host: &str, path: &str) -> HttpRequestHead {
    HttpRequestHead {
        method: http::Method::GET,
        uri: path.into(),
        headers: vec![("host".into(), host.into())],
    }
}

fn object_route(bucket: &str, key: &str) -> ResolvedRoute {
    ResolvedRoute::GetObject {
        bucket: BucketName::new(bucket).unwrap(),
        key: ObjectKey::new(key).unwrap(),
    }
}

#[test]
fn mixed_case_domains_route_to_original_bucket() {
    for (host, domain) in [
        ("mybucket.STORAGE.TEST:9000", "storage.test"),
        ("mybucket.storage.test", "Storage.Test"),
    ] {
        assert_eq!(
            resolve_route(&request(host, "/other-bucket/key"), &[domain.into()]).unwrap(),
            object_route("mybucket", "other-bucket/key")
        );
    }
}

#[test]
fn uppercase_virtual_bucket_is_rejected() {
    let error = resolve_route(
        &request("MYBUCKET.storage.test", "/other-bucket/key"),
        &["storage.test".into()],
    )
    .unwrap_err();
    assert_eq!(error.status, 400);
    assert_eq!(error.code, "InvalidRequest");
}

#[test]
fn exact_empty_and_non_boundary_domains_use_path_style() {
    for (host, domain) in [
        ("STORAGE.TEST", "storage.test"),
        ("mybucket.storage.test", ""),
        ("mybucket.notstorage.test", "storage.test"),
    ] {
        assert_eq!(
            resolve_route(&request(host, "/mybucket/key"), &[domain.into()]).unwrap(),
            object_route("mybucket", "key")
        );
    }
}
