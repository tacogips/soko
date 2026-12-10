use std::{
    collections::{BTreeMap, HashMap},
    io::Write,
    net::SocketAddr,
    path::{Path, PathBuf},
    process::{Command, Output, Stdio},
    sync::Arc,
};

use soko_s3_core::types::{BucketScope, Capabilities, KeyEntry};
use soko_server::{
    config::{ServerConfig, ZeroCopyMode},
    server::start_server,
};
use soko_storage::{
    DerivedSource, IoEngineMode, ObjectLocation, ObjectMeta, ReadHintPolicy, StorageConfig,
    StorageEngine,
};

fn soko_client_bin() -> PathBuf {
    Path::new(env!("CARGO_BIN_EXE_soko-server")).with_file_name("soko-client")
}

async fn run_client(endpoint: &str, access_key: &str, secret_key: &str, args: &[&str]) -> Output {
    let binary = soko_client_bin();
    let endpoint = endpoint.to_owned();
    let access_key = access_key.to_owned();
    let secret_key = secret_key.to_owned();
    let owned_args: Vec<String> = args.iter().map(|arg| (*arg).to_owned()).collect();
    tokio::task::spawn_blocking(move || {
        Command::new(binary)
            .env("SOKO_ACCESS_KEY_ID", access_key)
            .env("SOKO_SECRET_ACCESS_KEY", secret_key)
            .env_remove("AWS_SESSION_TOKEN")
            .args(["--endpoint", &endpoint])
            .args(&owned_args)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .output()
            .expect("run soko-client")
    })
    .await
    .expect("join soko-client task")
}

fn assert_code(output: &Output, expected: i32) {
    assert_eq!(
        output.status.code(),
        Some(expected),
        "stdout: {} stderr: {}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
}

fn full_caps() -> Capabilities {
    Capabilities {
        can_read: true,
        can_write: true,
        can_delete: true,
        can_list: true,
        can_admin: true,
    }
}

fn key_entry(id: &str, secret: &str, scope: BucketScope) -> KeyEntry {
    KeyEntry {
        access_key_id: id.into(),
        secret_access_key: secret.into(),
        caps: full_caps(),
        scope,
    }
}

fn make_payload(len: usize, seed: u8) -> Vec<u8> {
    (0..len)
        .map(|i| seed.wrapping_add((i.wrapping_mul(31) ^ (i >> 5)) as u8))
        .collect()
}

fn put_blob_direct(
    engine: &StorageEngine,
    bucket: &str,
    key: &str,
    data: &[u8],
    derived: Option<DerivedSource>,
) -> ObjectMeta {
    let mut writer = engine
        .begin_blob_write(Some(data.len() as u64))
        .expect("begin blob");
    writer.write_all(data).expect("write blob");
    let staged = writer.finish().expect("finish blob");
    match derived {
        Some(source) => engine
            .publish_blob_with_derived(
                bucket,
                key,
                staged,
                "application/octet-stream".into(),
                BTreeMap::new(),
                Some(source),
                |_| Ok(()),
            )
            .expect("publish derived blob"),
        None => engine
            .publish_blob(
                bucket,
                key,
                staged,
                "application/octet-stream".into(),
                BTreeMap::new(),
                |_| Ok(()),
            )
            .expect("publish blob"),
    }
}

fn assert_valid_bench_metrics(json: &serde_json::Value) {
    let throughput = json["throughput_mb_s"]
        .as_f64()
        .expect("throughput_mb_s f64");
    let ops_per_sec = json["ops_per_sec"].as_f64().expect("ops_per_sec f64");
    let p50 = json["p50_ms"].as_f64().expect("p50_ms f64");
    let p95 = json["p95_ms"].as_f64().expect("p95_ms f64");
    let p99 = json["p99_ms"].as_f64().expect("p99_ms f64");

    assert!(
        throughput.is_finite() && throughput > 0.0,
        "throughput_mb_s={throughput}"
    );
    assert!(
        ops_per_sec.is_finite() && ops_per_sec > 0.0,
        "ops_per_sec={ops_per_sec}"
    );
    assert!(p50.is_finite() && p50 >= 0.0, "p50_ms={p50}");
    assert!(p95.is_finite() && p50 <= p95, "p50={p50} p95={p95}");
    assert!(p99.is_finite() && p95 <= p99, "p95={p95} p99={p99}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn bench_read_profiles_against_live_soko_with_tail_cache_and_read_hints() {
    let dir = tempfile::tempdir().expect("tempdir");
    let mut storage_cfg = StorageConfig::new(dir.path().to_path_buf());
    storage_cfg.packed_threshold_bytes = 131_072;
    storage_cfg.tail_cache_bytes = 1_048_576;
    storage_cfg.tail_cache_max_slice = 262_144;
    storage_cfg.read_hint = ReadHintPolicy::Auto;
    storage_cfg.fd_cache_size = 32;
    let engine = Arc::new(StorageEngine::open(storage_cfg).expect("open storage"));

    let mut keys = HashMap::new();
    keys.insert(
        "admin-key".into(),
        key_entry("admin-key", "admin-secret", BucketScope::All),
    );
    let server_cfg = ServerConfig {
        listen: SocketAddr::from(([127, 0, 0, 1], 0)),
        data_dir: dir.path().to_path_buf(),
        packed_threshold: 131_072,
        compact_interval_secs: 0,
        zero_copy: ZeroCopyMode::Auto,
        tail_cache_bytes: 1_048_576,
        tail_cache_max_slice: 262_144,
        read_hint: ReadHintPolicy::Auto,
        fd_cache_size: 32,
        keys,
        ..ServerConfig::default()
    };
    let server = start_server(server_cfg, Arc::clone(&engine))
        .await
        .expect("start server");
    let endpoint = format!("http://{}", server.addr);

    assert_code(
        &run_client(&endpoint, "admin-key", "admin-secret", &["mb", "bench"]).await,
        0,
    );

    let large_path = dir.path().join("large.parquet");
    let packed_path = dir.path().join("packed.bin");
    std::fs::write(&large_path, make_payload(524_288, 0x11)).expect("write large");
    std::fs::write(&packed_path, make_payload(65_536, 0x22)).expect("write packed");

    assert_code(
        &run_client(
            &endpoint,
            "admin-key",
            "admin-secret",
            &[
                "put",
                large_path.to_str().expect("utf8 path"),
                "s3://bench/large.parquet",
            ],
        )
        .await,
        0,
    );
    assert_code(
        &run_client(
            &endpoint,
            "admin-key",
            "admin-secret",
            &[
                "put",
                packed_path.to_str().expect("utf8 path"),
                "s3://bench/packed.bin",
            ],
        )
        .await,
        0,
    );

    assert!(matches!(
        engine
            .get_pinned("bench", "large.parquet")
            .expect("get large")
            .expect("exists")
            .meta
            .location,
        ObjectLocation::Blob { .. }
    ));
    assert!(matches!(
        engine
            .get_pinned("bench", "packed.bin")
            .expect("get packed")
            .expect("exists")
            .meta
            .location,
        ObjectLocation::Packed { .. }
    ));

    // 1. Sequential profile (JSON)
    let seq_out = run_client(
        &endpoint,
        "admin-key",
        "admin-secret",
        &[
            "--json",
            "bench-read",
            "s3://bench/large.parquet",
            "--profile",
            "sequential",
            "--iterations",
            "3",
            "--concurrency",
            "4",
            "--chunk-size",
            "131072",
        ],
    )
    .await;
    assert_code(&seq_out, 0);
    let seq_json: serde_json::Value =
        serde_json::from_slice(&seq_out.stdout).expect("sequential JSON");
    assert_eq!(seq_json["profile"].as_str(), Some("sequential"));
    assert_eq!(seq_json["iterations"].as_u64(), Some(3));
    assert_eq!(seq_json["bytes_transferred"].as_u64(), Some(3 * 524_288));
    assert_valid_bench_metrics(&seq_json);

    // 2. Range profile (JSON)
    let range_out = run_client(
        &endpoint,
        "admin-key",
        "admin-secret",
        &[
            "--json",
            "bench-read",
            "s3://bench/large.parquet",
            "--profile",
            "range",
            "--iterations",
            "6",
            "--concurrency",
            "2",
            "--chunk-size",
            "32768",
        ],
    )
    .await;
    assert_code(&range_out, 0);
    let range_json: serde_json::Value =
        serde_json::from_slice(&range_out.stdout).expect("range JSON");
    assert_eq!(range_json["profile"].as_str(), Some("range"));
    assert_eq!(range_json["iterations"].as_u64(), Some(6));
    assert_eq!(range_json["bytes_transferred"].as_u64(), Some(6 * 32_768));
    assert_valid_bench_metrics(&range_json);

    // 3. Tail profile (JSON) — repeated tail reads hit RAM tail cache
    let tail_out = run_client(
        &endpoint,
        "admin-key",
        "admin-secret",
        &[
            "--json",
            "bench-read",
            "s3://bench/large.parquet",
            "--profile",
            "tail",
            "--tail-bytes",
            "16384",
            "--iterations",
            "10",
            "--concurrency",
            "2",
        ],
    )
    .await;
    assert_code(&tail_out, 0);
    let tail_json: serde_json::Value = serde_json::from_slice(&tail_out.stdout).expect("tail JSON");
    assert_eq!(tail_json["profile"].as_str(), Some("tail"));
    assert_eq!(tail_json["iterations"].as_u64(), Some(10));
    assert_eq!(tail_json["bytes_transferred"].as_u64(), Some(163_840));
    assert_valid_bench_metrics(&tail_json);
    let stats = engine.tail_cache_stats();
    assert!(
        stats.hits >= 8,
        "expected >= 8 tail cache hits on repeated tail reads, got {stats:?}"
    );

    // 4. Tail profile on packed object (text mode)
    let packed_out = run_client(
        &endpoint,
        "admin-key",
        "admin-secret",
        &[
            "bench-read",
            "s3://bench/packed.bin",
            "--profile",
            "tail",
            "--tail-bytes",
            "4096",
            "--iterations",
            "5",
        ],
    )
    .await;
    assert_code(&packed_out, 0);
    let text = String::from_utf8(packed_out.stdout).expect("utf8 stdout");
    for token in ["profile=tail", "MB/s", "ops/s", "p50=", "p95=", "p99="] {
        assert!(
            text.contains(token),
            "expected {token:?} in text output: {text}"
        );
    }

    server.shutdown().await.expect("shutdown");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn tail_cache_disabled_by_default_and_zero_copy_off_parity() {
    let dir = tempfile::tempdir().expect("tempdir");
    let mut storage_cfg = StorageConfig::new(dir.path().to_path_buf());
    storage_cfg.tail_cache_bytes = 0;
    storage_cfg.read_hint = ReadHintPolicy::Random;
    storage_cfg.io_engine = IoEngineMode::Pread;
    let engine = Arc::new(StorageEngine::open(storage_cfg).expect("open storage"));

    let mut keys = HashMap::new();
    keys.insert(
        "admin-key".into(),
        key_entry("admin-key", "admin-secret", BucketScope::All),
    );
    let server_cfg = ServerConfig {
        listen: SocketAddr::from(([127, 0, 0, 1], 0)),
        data_dir: dir.path().to_path_buf(),
        compact_interval_secs: 0,
        zero_copy: ZeroCopyMode::Off,
        tail_cache_bytes: 0,
        read_hint: ReadHintPolicy::Random,
        io_engine: IoEngineMode::Pread,
        keys,
        ..ServerConfig::default()
    };
    let server = start_server(server_cfg, Arc::clone(&engine))
        .await
        .expect("start server");
    let endpoint = format!("http://{}", server.addr);

    engine.create_bucket("bench", false).expect("create bucket");
    let payload = make_payload(131_072, 0x33);
    put_blob_direct(&engine, "bench", "obj.bin", &payload, None);

    let out = run_client(
        &endpoint,
        "admin-key",
        "admin-secret",
        &[
            "--json",
            "bench-read",
            "s3://bench/obj.bin",
            "--profile",
            "tail",
            "--tail-bytes",
            "8192",
            "--iterations",
            "5",
        ],
    )
    .await;
    assert_code(&out, 0);
    let json: serde_json::Value = serde_json::from_slice(&out.stdout).expect("bench JSON");
    assert_eq!(json["profile"].as_str(), Some("tail"));
    assert_eq!(json["iterations"].as_u64(), Some(5));
    assert_eq!(json["bytes_transferred"].as_u64(), Some(5 * 8_192));
    assert_valid_bench_metrics(&json);

    let stats = engine.tail_cache_stats();
    assert_eq!(stats.hits, 0, "tail cache must be disabled by default");
    assert_eq!(
        stats.entry_count, 0,
        "tail cache must not store entries when disabled"
    );

    server.shutdown().await.expect("shutdown");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn cross_bucket_provenance_enforced_over_http_before_tail_cache_hit() {
    let dir = tempfile::tempdir().expect("tempdir");
    let mut storage_cfg = StorageConfig::new(dir.path().to_path_buf());
    storage_cfg.tail_cache_bytes = 1_048_576;
    storage_cfg.tail_cache_max_slice = 262_144;
    storage_cfg.read_hint = ReadHintPolicy::Auto;
    storage_cfg.fd_cache_size = 32;
    let engine = Arc::new(StorageEngine::open(storage_cfg).expect("open storage"));

    let mut keys = HashMap::new();
    keys.insert(
        "admin-key".into(),
        key_entry("admin-key", "admin-secret", BucketScope::All),
    );
    keys.insert(
        "dest-only".into(),
        key_entry(
            "dest-only",
            "dest-secret",
            BucketScope::AllowList(vec!["dest".into()]),
        ),
    );
    let server_cfg = ServerConfig {
        listen: SocketAddr::from(([127, 0, 0, 1], 0)),
        data_dir: dir.path().to_path_buf(),
        compact_interval_secs: 0,
        zero_copy: ZeroCopyMode::Auto,
        tail_cache_bytes: 1_048_576,
        tail_cache_max_slice: 262_144,
        read_hint: ReadHintPolicy::Auto,
        fd_cache_size: 32,
        keys,
        ..ServerConfig::default()
    };
    let server = start_server(server_cfg, Arc::clone(&engine))
        .await
        .expect("start server");
    let endpoint = format!("http://{}", server.addr);

    engine.create_bucket("source", false).expect("source");
    engine.create_bucket("dest", false).expect("dest");
    let source_id = engine.head_bucket("source").expect("head source").bucket_id;

    let payload = make_payload(16_384, 0xA5);
    let expected_tail = &payload[payload.len() - 64..];
    put_blob_direct(
        &engine,
        "dest",
        "derived.bin",
        &payload,
        Some(DerivedSource {
            src_bucket: "source".into(),
            src_bucket_id: source_id,
            src_key: "orig.bin".into(),
            src_generation: 1,
        }),
    );

    // 1. Warm the cross-bucket derivative's tail slice with an authorized key.
    let warm = run_client(
        &endpoint,
        "admin-key",
        "admin-secret",
        &["--range", "bytes=-64", "cat", "s3://dest/derived.bin"],
    )
    .await;
    assert_code(&warm, 0);
    assert_eq!(warm.stdout.as_slice(), expected_tail);
    engine.sync_tail_cache();
    let hits_after_warm = engine.tail_cache_stats().hits;

    // 2. Repeat authorized call -> must hit tail cache.
    let repeat = run_client(
        &endpoint,
        "admin-key",
        "admin-secret",
        &["--range", "bytes=-64", "cat", "s3://dest/derived.bin"],
    )
    .await;
    assert_code(&repeat, 0);
    assert_eq!(repeat.stdout.as_slice(), expected_tail);
    let hits_after_repeat = engine.tail_cache_stats().hits;
    assert!(
        hits_after_repeat > hits_after_warm,
        "expected authorized repeat to hit tail cache: before={hits_after_warm} after={hits_after_repeat}"
    );

    // 3. Unauthorized key lacking source-bucket READ -> exit 3 (403 AccessDenied) and zero hit increment.
    let denied = run_client(
        &endpoint,
        "dest-only",
        "dest-secret",
        &["--range", "bytes=-64", "cat", "s3://dest/derived.bin"],
    )
    .await;
    assert_code(&denied, 3);
    assert!(
        !denied.stdout.windows(32).any(|w| w == &expected_tail[..32]),
        "unauthorized response must not leak cached tail bytes"
    );
    assert_eq!(
        engine.tail_cache_stats().hits,
        hits_after_repeat,
        "unauthorized request must not hit tail cache"
    );

    server.shutdown().await.expect("shutdown");
}

#[cfg(not(all(target_os = "linux", feature = "io-uring")))]
#[test]
fn soko_cli_rejects_unsupported_io_uring_with_exit_code_2() {
    let dir = tempfile::tempdir().expect("tempdir");
    let output = Command::new(env!("CARGO_BIN_EXE_soko-server"))
        .args([
            "serve",
            "--data-dir",
            dir.path().to_str().expect("utf8 path"),
            "--io-engine",
            "io_uring",
        ])
        .output()
        .expect("run soko serve");
    assert_code(&output, 2);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        stderr.contains("io_uring"),
        "expected io_uring diagnostic in stderr, got: {stderr}"
    );
}
