use std::fs;
#[cfg(unix)]
use std::os::unix::fs::symlink;

use bytes::Bytes;
use soko_adapters::{
    AdapterError, AdapterKind, AdapterListRequest, BucketAdapter, LocalDirAdapter,
    LocalDirMountConfig, MountBackendConfig, MountRegistry, MountedBucket, build_adapter,
};
use tempfile::tempdir;

#[tokio::test]
async fn crud_and_etag_consistency() {
    let dir = tempdir().expect("create tempdir");
    let adapter = LocalDirAdapter::new(LocalDirMountConfig {
        root_path: dir.path().to_path_buf(),
        read_only: false,
    })
    .expect("create adapter");

    assert_eq!(adapter.kind(), AdapterKind::LocalDir);
    assert!(!adapter.is_read_only());

    let payload = Bytes::from_static(b"hello local dir adapter");
    let put_meta = adapter
        .put_object("nested/dir/hello.txt", payload.clone(), None)
        .await
        .expect("put object");
    assert_eq!(put_meta.key, "nested/dir/hello.txt");
    assert_eq!(put_meta.size, payload.len() as u64);
    assert_eq!(put_meta.content_type, "text/plain; charset=utf-8");
    assert!(put_meta.etag.starts_with('"') && put_meta.etag.ends_with('"'));

    let head_meta = adapter
        .head_object("nested/dir/hello.txt")
        .await
        .expect("head object");
    assert_eq!(head_meta.etag, put_meta.etag);
    assert_eq!(head_meta.size, payload.len() as u64);

    let (get_meta, body) = adapter
        .get_object("nested/dir/hello.txt", None)
        .await
        .expect("get object");
    assert_eq!(get_meta.etag, put_meta.etag);
    assert_eq!(body, payload);

    adapter
        .delete_object("nested/dir/hello.txt")
        .await
        .expect("delete object");

    let err = adapter
        .head_object("nested/dir/hello.txt")
        .await
        .expect_err("deleted object should not exist");
    assert!(matches!(err, AdapterError::NotFound));
}

#[tokio::test]
async fn range_reads_and_invalid_ranges() {
    let dir = tempdir().expect("create tempdir");
    let adapter = LocalDirAdapter::new(LocalDirMountConfig {
        root_path: dir.path().to_path_buf(),
        read_only: false,
    })
    .expect("create adapter");

    adapter
        .put_object("digits.bin", Bytes::from_static(b"0123456789"), None)
        .await
        .expect("put digits");

    let (meta, slice) = adapter
        .get_object("digits.bin", Some((2, 5)))
        .await
        .expect("range 2..=5");
    assert_eq!(meta.size, 10);
    assert_eq!(slice.as_ref(), b"2345");

    let (_, clamped) = adapter
        .get_object("digits.bin", Some((7, 999)))
        .await
        .expect("clamped range");
    assert_eq!(clamped.as_ref(), b"789");

    assert!(matches!(
        adapter.get_object("digits.bin", Some((10, 12))).await,
        Err(AdapterError::RangeNotSatisfiable)
    ));
    assert!(matches!(
        adapter.get_object("digits.bin", Some((5, 2))).await,
        Err(AdapterError::RangeNotSatisfiable)
    ));

    adapter
        .put_object("empty.bin", Bytes::new(), None)
        .await
        .expect("put empty");
    assert!(matches!(
        adapter.get_object("empty.bin", Some((0, 0))).await,
        Err(AdapterError::RangeNotSatisfiable)
    ));
}

#[tokio::test]
async fn path_traversal_and_invalid_keys_rejected() {
    let dir = tempdir().expect("create tempdir");
    let adapter = LocalDirAdapter::new(LocalDirMountConfig {
        root_path: dir.path().to_path_buf(),
        read_only: false,
    })
    .expect("create adapter");

    let bad_keys = [
        "",
        "/leading.txt",
        "trailing/",
        "..",
        "../outside.txt",
        "a/../b.txt",
        "./a.txt",
        "a/./b.txt",
        "a//b.txt",
        "a\\b.txt",
        "a\0b.txt",
    ];

    for key in bad_keys {
        assert!(
            matches!(
                adapter.head_object(key).await,
                Err(AdapterError::InvalidKey(_))
            ),
            "expected InvalidKey for head({key:?})"
        );
        assert!(
            matches!(
                adapter.get_object(key, None).await,
                Err(AdapterError::InvalidKey(_))
            ),
            "expected InvalidKey for get({key:?})"
        );
        assert!(
            matches!(
                adapter
                    .put_object(key, Bytes::from_static(b"x"), None)
                    .await,
                Err(AdapterError::InvalidKey(_))
            ),
            "expected InvalidKey for put({key:?})"
        );
        assert!(
            matches!(
                adapter.delete_object(key).await,
                Err(AdapterError::InvalidKey(_))
            ),
            "expected InvalidKey for delete({key:?})"
        );
    }
}

#[cfg(unix)]
#[tokio::test]
async fn symlink_escape_rejected() {
    let root = tempdir().expect("create root tempdir");
    let outside = tempdir().expect("create outside tempdir");

    let secret_file = outside.path().join("secret.txt");
    fs::write(&secret_file, b"top-secret").expect("write secret");

    // Symlink file inside root pointing outside.
    symlink(&secret_file, root.path().join("escape.txt")).expect("create file symlink");
    // Symlink directory inside root pointing outside.
    symlink(outside.path(), root.path().join("escape_dir")).expect("create dir symlink");
    // Legitimate file inside root.
    fs::write(root.path().join("safe.txt"), b"ok").expect("write safe");

    let adapter = LocalDirAdapter::new(LocalDirMountConfig {
        root_path: root.path().to_path_buf(),
        read_only: false,
    })
    .expect("create adapter");

    assert!(matches!(
        adapter.head_object("escape.txt").await,
        Err(AdapterError::AccessDenied(_))
    ));
    assert!(matches!(
        adapter.get_object("escape.txt", None).await,
        Err(AdapterError::AccessDenied(_))
    ));
    assert!(matches!(
        adapter
            .put_object("escape.txt", Bytes::from_static(b"overwrite"), None)
            .await,
        Err(AdapterError::AccessDenied(_))
    ));
    assert!(matches!(
        adapter.delete_object("escape.txt").await,
        Err(AdapterError::AccessDenied(_))
    ));

    assert!(matches!(
        adapter.head_object("escape_dir/secret.txt").await,
        Err(AdapterError::AccessDenied(_))
    ));
    assert!(matches!(
        adapter
            .put_object("escape_dir/new.txt", Bytes::from_static(b"x"), None)
            .await,
        Err(AdapterError::AccessDenied(_))
    ));

    // Listing must skip symlinks and only return safe.txt.
    let listed = adapter
        .list_objects_v2(&AdapterListRequest::default())
        .await
        .expect("list objects");
    let keys: Vec<&str> = listed.objects.iter().map(|o| o.key.as_str()).collect();
    assert_eq!(keys, vec!["safe.txt"]);

    // Root itself being a symlink must also be rejected.
    let link_root_holder = tempdir().expect("create link holder");
    let symlink_root = link_root_holder.path().join("linked_root");
    symlink(root.path(), &symlink_root).expect("create root symlink");
    let link_adapter = LocalDirAdapter::new(LocalDirMountConfig {
        root_path: symlink_root,
        read_only: true,
    })
    .expect("create link adapter");
    assert!(matches!(
        link_adapter.health_check().await,
        Err(AdapterError::AccessDenied(_))
    ));
}

#[tokio::test]
async fn read_only_enforcement() {
    let dir = tempdir().expect("create tempdir");
    fs::write(dir.path().join("existing.txt"), b"readonly").expect("write existing");

    let adapter = LocalDirAdapter::new(LocalDirMountConfig {
        root_path: dir.path().to_path_buf(),
        read_only: true,
    })
    .expect("create adapter");

    assert!(adapter.is_read_only());
    adapter.health_check().await.expect("health check");
    let (_, body) = adapter
        .get_object("existing.txt", None)
        .await
        .expect("read existing");
    assert_eq!(body.as_ref(), b"readonly");

    assert!(matches!(
        adapter
            .put_object("new.txt", Bytes::from_static(b"nope"), None)
            .await,
        Err(AdapterError::ReadOnly)
    ));
    assert!(matches!(
        adapter.delete_object("existing.txt").await,
        Err(AdapterError::ReadOnly)
    ));
}

#[tokio::test]
async fn list_objects_v2_prefix_delimiter_and_pagination() {
    let dir = tempdir().expect("create tempdir");
    let adapter = LocalDirAdapter::new(LocalDirMountConfig {
        root_path: dir.path().to_path_buf(),
        read_only: false,
    })
    .expect("create adapter");

    for key in [
        "a.txt",
        "b.txt",
        "docs/1.md",
        "docs/2.md",
        "docs/sub/3.md",
        "images/logo.png",
    ] {
        adapter
            .put_object(key, Bytes::from(key.as_bytes().to_vec()), None)
            .await
            .expect("put seed object");
    }
    // Hidden staging file must never appear in listings.
    fs::write(dir.path().join(".soko-tmp-abandoned"), b"tmp").expect("write temp file");

    let docs_listing = adapter
        .list_objects_v2(&AdapterListRequest {
            prefix: "docs/".to_owned(),
            delimiter: Some("/".to_owned()),
            start_after: None,
            continuation_token: None,
            max_keys: 100,
        })
        .await
        .expect("list docs/");
    let doc_keys: Vec<&str> = docs_listing
        .objects
        .iter()
        .map(|o| o.key.as_str())
        .collect();
    assert_eq!(doc_keys, vec!["docs/1.md", "docs/2.md"]);
    assert_eq!(docs_listing.common_prefixes, vec!["docs/sub/".to_owned()]);
    assert!(!docs_listing.is_truncated);
    assert!(docs_listing.next_continuation_token.is_none());

    // Paginate root with max_keys = 2 and delimiter = "/".
    // Expected lexicographic items: "a.txt", "b.txt", "docs/", "images/".
    let page1 = adapter
        .list_objects_v2(&AdapterListRequest {
            prefix: String::new(),
            delimiter: Some("/".to_owned()),
            start_after: None,
            continuation_token: None,
            max_keys: 2,
        })
        .await
        .expect("page 1");
    assert_eq!(
        page1
            .objects
            .iter()
            .map(|o| o.key.as_str())
            .collect::<Vec<_>>(),
        vec!["a.txt", "b.txt"]
    );
    assert!(page1.common_prefixes.is_empty());
    assert!(page1.is_truncated);
    let token = page1
        .next_continuation_token
        .clone()
        .expect("continuation token");

    let page2 = adapter
        .list_objects_v2(&AdapterListRequest {
            prefix: String::new(),
            delimiter: Some("/".to_owned()),
            start_after: None,
            continuation_token: Some(token),
            max_keys: 2,
        })
        .await
        .expect("page 2");
    assert!(page2.objects.is_empty());
    assert_eq!(
        page2.common_prefixes,
        vec!["docs/".to_owned(), "images/".to_owned()]
    );
    assert!(!page2.is_truncated);
    assert!(page2.next_continuation_token.is_none());

    // Verify start_after skips earlier keys.
    let after = adapter
        .list_objects_v2(&AdapterListRequest {
            prefix: String::new(),
            delimiter: None,
            start_after: Some("docs/1.md".to_owned()),
            continuation_token: None,
            max_keys: 100,
        })
        .await
        .expect("start_after");
    assert_eq!(
        after
            .objects
            .iter()
            .map(|o| o.key.as_str())
            .collect::<Vec<_>>(),
        vec!["docs/2.md", "docs/sub/3.md", "images/logo.png"]
    );
}

#[tokio::test]
async fn health_check_and_mount_registry() {
    let dir = tempdir().expect("create tempdir");
    let missing_path = dir.path().join("does-not-exist");

    let missing_adapter = LocalDirAdapter::new(LocalDirMountConfig {
        root_path: missing_path,
        read_only: true,
    })
    .expect("create missing adapter");
    assert!(missing_adapter.health_check().await.is_err());

    let cfg = MountBackendConfig::LocalDir(LocalDirMountConfig {
        root_path: dir.path().to_path_buf(),
        read_only: false,
    });
    let adapter = build_adapter(&cfg).expect("build adapter");
    adapter.health_check().await.expect("valid health check");

    let registry = MountRegistry::new();
    assert!(!registry.contains("local-bucket"));
    registry.upsert(MountedBucket {
        bucket: "local-bucket".to_owned(),
        public_read: true,
        config: cfg,
        adapter,
    });
    assert!(registry.contains("local-bucket"));
    assert_eq!(registry.list().len(), 1);
    assert!(registry.get("local-bucket").is_some());
    assert!(registry.remove("local-bucket").is_some());
    assert!(!registry.contains("local-bucket"));
}

fn writable_adapter(root: &std::path::Path) -> LocalDirAdapter {
    LocalDirAdapter::new(LocalDirMountConfig {
        root_path: root.to_path_buf(),
        read_only: false,
    })
    .expect("create adapter")
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn concurrent_puts_share_new_parent_directories() {
    let dir = tempdir().expect("create tempdir");
    let adapter = writable_adapter(dir.path());

    let mut tasks = tokio::task::JoinSet::new();
    for i in 0..16 {
        let adapter = adapter.clone();
        tasks.spawn(async move {
            adapter
                .put_object(
                    &format!("a/b/{i}"),
                    Bytes::from(format!("payload-{i}")),
                    None,
                )
                .await
        });
    }
    while let Some(joined) = tasks.join_next().await {
        joined.expect("task join").expect("concurrent put");
    }

    for i in 0..16 {
        let (_, body) = adapter
            .get_object(&format!("a/b/{i}"), None)
            .await
            .expect("get object");
        assert_eq!(body, Bytes::from(format!("payload-{i}")));
    }
    let leftovers = fs::read_dir(dir.path().join("a/b"))
        .expect("read dir")
        .filter_map(Result::ok)
        .filter(|e| e.file_name().to_string_lossy().starts_with(".soko-tmp-"))
        .count();
    assert_eq!(leftovers, 0);
}

#[cfg(unix)]
#[tokio::test]
async fn put_rejects_symlink_parent_created_before_put() {
    let dir = tempdir().expect("create tempdir");
    let outside = tempdir().expect("outside dir");
    let adapter = writable_adapter(dir.path());
    symlink(outside.path(), dir.path().join("link")).expect("symlink");

    let err = adapter
        .put_object("link/file.txt", Bytes::from_static(b"x"), None)
        .await
        .expect_err("symlink parent must be rejected");
    assert!(matches!(err, AdapterError::AccessDenied(_)));
    assert!(!outside.path().join("file.txt").exists());
}

#[tokio::test]
async fn put_object_from_file_and_get_object_to_file_roundtrip() {
    let dir = tempdir().expect("create tempdir");
    let scratch = tempdir().expect("scratch dir");
    let adapter = writable_adapter(dir.path());

    // Larger than the MD5 ETag threshold to exercise the stat-derived ETag path too.
    for (name, size) in [("small.bin", 10_usize), ("large.bin", 4 * 1024 * 1024 + 17)] {
        let data: Vec<u8> = (0..size).map(|i| (i % 251) as u8).collect();
        let src = scratch.path().join(name);
        fs::write(&src, &data).expect("write src");
        let key = format!("deep/er/{name}");

        let put_meta = adapter
            .put_object_from_file(&key, &src, Some("application/x-test"))
            .await
            .expect("put from file");
        assert_eq!(put_meta.size, data.len() as u64);
        assert_eq!(put_meta.content_type, "application/x-test");

        let (_, stored) = adapter.get_object(&key, None).await.expect("get");
        assert_eq!(stored.as_ref(), data.as_slice());

        let dest = scratch.path().join(format!("out-{name}"));
        let get_meta = adapter
            .get_object_to_file(&key, &dest)
            .await
            .expect("get to file");
        assert_eq!(fs::read(&dest).expect("read dest"), data);
        assert_eq!(get_meta.size, data.len() as u64);
        assert_eq!(get_meta.key, key);

        let head = adapter.head_object(&key).await.expect("head");
        assert_eq!(head.etag, put_meta.etag);
        assert_eq!(head.etag, get_meta.etag);
    }

    // No staging files left behind in the mount or the destination directory.
    let staged = |p: &std::path::Path| {
        fs::read_dir(p)
            .expect("read dir")
            .filter_map(Result::ok)
            .any(|e| e.file_name().to_string_lossy().starts_with(".soko-tmp-"))
    };
    assert!(!staged(&dir.path().join("deep/er")));
    assert!(!staged(scratch.path()));
}

#[tokio::test]
async fn get_object_to_file_replaces_existing_dest_and_maps_not_found() {
    let dir = tempdir().expect("create tempdir");
    let scratch = tempdir().expect("scratch dir");
    let adapter = writable_adapter(dir.path());
    adapter
        .put_object("doc.txt", Bytes::from_static(b"new"), None)
        .await
        .expect("put");

    let dest = scratch.path().join("dest.txt");
    fs::write(&dest, b"old contents that are longer").expect("seed dest");
    adapter
        .get_object_to_file("doc.txt", &dest)
        .await
        .expect("get to file");
    assert_eq!(fs::read(&dest).expect("read"), b"new");

    let missing = scratch.path().join("missing.txt");
    let err = adapter
        .get_object_to_file("nope.txt", &missing)
        .await
        .expect_err("missing object");
    assert!(matches!(err, AdapterError::NotFound));
    assert!(!missing.exists());
    assert_eq!(fs::read_dir(scratch.path()).expect("read dir").count(), 1);
}

#[tokio::test]
async fn file_transfer_rejects_escaping_keys_and_read_only_mounts() {
    let dir = tempdir().expect("create tempdir");
    let scratch = tempdir().expect("scratch dir");
    let adapter = writable_adapter(dir.path());
    let src = scratch.path().join("src.txt");
    fs::write(&src, b"data").expect("write src");

    for key in ["../escape", "a/../../escape", "/abs", "a//b", "a\\b", ""] {
        let put_err = adapter
            .put_object_from_file(key, &src, None)
            .await
            .expect_err("invalid key must be rejected on put");
        assert!(matches!(put_err, AdapterError::InvalidKey(_)), "{key}");
        let get_err = adapter
            .get_object_to_file(key, &scratch.path().join("out"))
            .await
            .expect_err("invalid key must be rejected on get");
        assert!(matches!(get_err, AdapterError::InvalidKey(_)), "{key}");
    }
    assert!(!scratch.path().join("out").exists());

    let missing_src = adapter
        .put_object_from_file("ok.txt", &scratch.path().join("absent"), None)
        .await
        .expect_err("missing source");
    assert!(matches!(missing_src, AdapterError::Io(_)));
    assert!(adapter.head_object("ok.txt").await.is_err());

    let read_only = LocalDirAdapter::new(LocalDirMountConfig {
        root_path: dir.path().to_path_buf(),
        read_only: true,
    })
    .expect("create read-only adapter");
    assert!(matches!(
        read_only.put_object_from_file("ok.txt", &src, None).await,
        Err(AdapterError::ReadOnly)
    ));
}

#[cfg(unix)]
#[tokio::test]
async fn file_transfer_rejects_symlinks() {
    let dir = tempdir().expect("create tempdir");
    let outside = tempdir().expect("outside dir");
    let adapter = writable_adapter(dir.path());
    let secret = outside.path().join("secret.txt");
    fs::write(&secret, b"secret").expect("write secret");

    // Symlinked object and symlinked parent directory are both refused for reads.
    symlink(&secret, dir.path().join("obj-link.txt")).expect("symlink file");
    symlink(outside.path(), dir.path().join("dir-link")).expect("symlink dir");
    let dest = outside.path().join("dest");
    for key in ["obj-link.txt", "dir-link/secret.txt"] {
        let err = adapter
            .get_object_to_file(key, &dest)
            .await
            .expect_err("symlink read must be rejected");
        assert!(matches!(err, AdapterError::AccessDenied(_)), "{key}");
    }
    assert!(!dest.exists());

    // Writes through symlinked parents or onto symlinked objects are refused.
    let src = outside.path().join("src.txt");
    fs::write(&src, b"payload").expect("write src");
    for key in ["dir-link/new.txt", "obj-link.txt"] {
        let err = adapter
            .put_object_from_file(key, &src, None)
            .await
            .expect_err("symlink write must be rejected");
        assert!(matches!(err, AdapterError::AccessDenied(_)), "{key}");
    }
    assert_eq!(fs::read(&secret).expect("read secret"), b"secret");
}

#[tokio::test]
async fn put_object_from_file_with_digest_reports_the_streamed_bytes() {
    use sha2::{Digest as _, Sha256};
    let dir = tempdir().expect("create tempdir");
    let scratch = tempdir().expect("scratch dir");
    let adapter = writable_adapter(dir.path());
    for size in [0_usize, 10, 4 * 1024 * 1024 + 17] {
        let data: Vec<u8> = (0..size).map(|i| (i % 249) as u8).collect();
        let src = scratch.path().join(format!("f{size}"));
        fs::write(&src, &data).expect("write src");
        let (meta, digest) = adapter
            .put_object_from_file_with_digest(&format!("d/f{size}"), &src, None)
            .await
            .expect("put with digest");
        assert_eq!(meta.size, size as u64);
        assert_eq!(digest.size_bytes, size as u64);
        assert_eq!(digest.sha256_hex, hex::encode(Sha256::digest(&data)));
        let (_, stored) = adapter
            .get_object(&format!("d/f{size}"), None)
            .await
            .expect("get");
        assert_eq!(hex::encode(Sha256::digest(&stored)), digest.sha256_hex);
    }
}
