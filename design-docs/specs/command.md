# Command Design

This document defines the CLI command interfaces for both binaries in this repository:
- `soko`: self-hosted, read-optimized S3-compatible object storage server and maintenance CLI.
- `soko-client`: read-optimized S3-compatible client CLI built on `soko-s3-core` and `soko-client`.

---

## `soko` (Server CLI)

### Subcommands

| Command | Description |
|---------|-------------|
| `soko serve` | Start the S3-compatible HTTP server |
| `soko bucket create <name>` | Create a bucket against the data directory |
| `soko bucket list` | List buckets in `metadata.db` |
| `soko bucket delete <name>` | Delete an empty bucket |
| `soko key generate [--caps <list>] [--buckets <list>]` | Generate a new access key / secret key pair with coarse capabilities (`read,write,delete,list,admin`) and optional bucket allowlist, printing a `[[keys]]` TOML snippet |
| `soko compact` | Run packed-segment compaction (Phase 2; exits with code `2` explaining Phase 2 deferral in Phase 1) |
| `soko gc` | Reclaim unreferenced blobs, orphan blobs outside `tmp/`, and expired multipart parts |
| `soko verify` | Verify `metadata.db` integrity against on-disk objects and packed segment lengths |

Note: `soko bucket ...`, `soko gc`, and `soko verify` open `metadata.db` directly; because `redb` uses exclusive database locking, they report a clear lock error if `soko serve` is running against the same `--data-dir`.

### `soko serve` Flags and Options

| Flag | Type | Default | Description |
|------|------|---------|-------------|
| `--listen <addr>` | `SocketAddr` | `127.0.0.1:9000` | HTTP bind address |
| `--data-dir <path>` | `PathBuf` | `./data` | Root directory for `metadata.db`, `objects/`, `segments/`, `tmp/` |
| `--config <path>` | `PathBuf` | (none) | Optional TOML configuration file (precedence: CLI flags > env vars > config file > defaults) |
| `--domain <host>` | `String` (repeatable) | (none) | Configured domain(s) enabling virtual-host-style `<bucket>.<domain>` routing |
| `--region <str>` | `String` | `us-east-1` | Expected SigV4 signing region |
| `--fd-cache-size <n>` | `usize` | `4096` | Maximum open FDs in LRU cache (enforced with 258 pinned dir FDs + active-reader headroom <= `RLIMIT_NOFILE`; budgeted behind `FdProvider` seam in Phase 1, `moka` cache lands in Phase 2) |
| `--inline-read-threshold <bytes>` | `u64` | `262144` (256 KiB) | Slices up to this size fill a single `Bytes` frame (`pread_exact` loop) on `pread`/TLS connections |
| `--worker-threads <n>` | `usize` | CPU cores | Tokio async network/HTTP worker threads |
| `--disk-io-threads <n>` | `usize` | `2 * CPU cores` | Dedicated blocking disk I/O pool threads (isolated from HTTP event loop) |
| `--cold-write-threshold <bytes>` | `u64` | `0` (off) | Use `F_NOCACHE` (macOS, set before write) / post-`fdatasync` `DONTNEED` (Linux) for writes >= threshold (`0` keeps normal writes warm) |
| `--allow-unsigned-payload` | `bool` | `false` | Permit `UNSIGNED-PAYLOAD` on body-carrying plaintext HTTP requests (always allowed on bodyless requests and over TLS) |
| `--packed-threshold <bytes>` | `u64` | `0` (Phase 1) / `1048576` (Phase 2) | Objects smaller than this threshold use packed segments (`0` disables packing; values `> 0` exit with code `2` in Phase 1) |
| `--zero-copy <mode>` | `auto\|off` | `auto` | Enable OS `sendfile()` fast path on eligible plaintext HTTP/1.1 connections (Phase 2; `auto` selects portable `pread` streaming in Phase 1) |
| `--sync-mode <mode>` | `strict\|barrier\|relaxed` | `strict` | Durability sync mode (`strict`: `fsync`/`F_FULLFSYNC` + dir sync; `barrier`: `F_BARRIERFSYNC` on macOS; `relaxed`: cache-only writes) |
| `--public-read` | `bool` | `false` | Allow unauthenticated `GET`/`HEAD`/`HeadBucket` (self-hosted static asset mode) |
| `--tls-cert <path>` | `PathBuf` | (none) | Optional TLS certificate (Phase 2 built-in `rustls`; exits with code `2` in Phase 1 — use a TLS reverse proxy) |
| `--tls-key <path>` | `PathBuf` | (none) | Optional TLS private key (Phase 2; exits with code `2` in Phase 1) |
| `--log-level <level>` | `str` | `info` | Tracing log filter (`error`, `warn`, `info`, `debug`, `trace`) |

### Server TOML Configuration (`--config`) & Key Loading

```toml
listen = "127.0.0.1:9000"
data_dir = "./data"
region = "us-east-1"
public_read = false
allow_unsigned_payload = false
sync_mode = "strict"
virtual_host_domains = ["s3.local"]

[[keys]]
access_key_id = "SOKO_READWRITE_KEY"
secret_access_key = "replace-with-secret"
caps = ["read", "write", "delete", "list", "admin"]
# Optional bucket allowlist; omit or use ["*"] for BucketScope::All
buckets = ["photos", "parquet"]
```

- **Environment bootstrap key**: When `SOKO_ACCESS_KEY_ID` + `SOKO_SECRET_ACCESS_KEY` (falling back to `AWS_ACCESS_KEY_ID` + `AWS_SECRET_ACCESS_KEY`) are set, that key is registered with full capabilities (`read,write,delete,list,admin`) and `BucketScope::All`.
- **Fail-closed default**: Starting `soko serve` with zero configured keys denies all non-public operations with `403 AccessDenied` (and permits only `GET`/`HEAD`/`HeadBucket` if `--public-read` is enabled).

---

## `soko-client` (Client CLI)

### Subcommands

| Command | Description |
|---------|-------------|
| `soko-client get <s3-uri> [dest]` | Download an object via atomic staging file (auto-selects streaming or parallel ranged download). If `[dest]` is omitted, writes to the basename of `<key>` in the current directory (rejecting path traversal). Existing `[dest]` is untouched on `304` or error. |
| `soko-client cat <s3-uri>` | Stream an object (or `--range`) directly to `stdout`. All progress, warnings, and errors are written strictly to `stderr`. If a stream fails mid-transfer after emitting bytes, exits non-zero and logs the object key and failed byte interval on `stderr`. |
| `soko-client head <s3-uri>` | Print object metadata (`Content-Length`, `ETag`, `Content-Type`, `Last-Modified`) |
| `soko-client put <src> <s3-uri>` | Upload a file or stdin (auto-selects single PUT or multipart upload, scaling part size for >10,000 parts) |
| `soko-client rm <s3-uri>` | Delete an object |
| `soko-client ls [s3-uri]` | List buckets or objects by prefix |
| `soko-client mb <bucket>` | Create a bucket |
| `soko-client rb <bucket>` | Remove an empty bucket |
| `soko-client presign <s3-uri> [--method <GET\|PUT\|HEAD\|DELETE>] [--expires <sec>]` | Generate a SigV4 presigned URL signing `X-Amz-Date` and `X-Amz-Expires` (defaults: `--method GET`, `--expires 3600`; valid `--expires` range `1..=604800` seconds, exiting with code `2` outside bounds) |
| `soko-client bench-read <s3-uri> [--iterations <n>]` | Benchmark sequential and ranged read throughput (MB/s) and p50/p99 latency (supports `--range`, `--concurrency`, `--chunk-size`, `--json`) |

URI format: `s3://<bucket>/<key>`, or `<key>` when `--bucket <name>` is supplied.

### `soko-client` Global & Read-Optimization Flags

| Flag | Type | Default | Description |
|------|------|---------|-------------|
| `--endpoint <url>` | `String` | (from env) | S3 endpoint URL (e.g., `http://127.0.0.1:9000`) |
| `--bucket <name>` | `String` | (none) | Default bucket when passing a bare `<key>` instead of `s3://<bucket>/<key>` |
| `--region <str>` | `String` | `us-east-1` | Signing region for SigV4 |
| `--addressing <mode>` | `path\|vhost` | `path` | Bucket addressing style (`path`: `http://host/bucket/key`; `vhost`: `http://bucket.host/key`) |
| `--range <spec>` | `String` | (none) | RFC 9110 byte range for `get`/`cat` (e.g., `bytes=0-65535`, `bytes=-4096`) |
| `--concurrency <n>` | `usize` | `8` | Parallel range GET / multipart upload concurrency (bounded `1..=64`) |
| `--chunk-size <bytes>` | `u64` | `4194304` (4 MiB) | Chunk size for parallel ranged downloads |
| `--parallel-threshold <bytes>` | `u64` | `8388608` (8 MiB) | Minimum object size before switching to parallel ranged download |
| `--max-retries <n>` | `u32` | `3` | Maximum retry attempts for transient errors or `412` ETag changes |
| `--if-none-match <etag>` | `String` | (none) | Conditional GET (`304 Not Modified` exits `0` by default) |
| `--fail-on-304` | `bool` | `false` | Exit with code `6` when server returns `304 Not Modified` |
| `--cache-dir <path>` | `PathBuf` | (none) | Enable local ETag-validated read cache (scoped by endpoint + auth + bucket + key + range) |
| `--json` | `bool` | `false` | Emit structured JSON output for `head`, `ls`, `bench-read` |

---

## Environment Variables

| Variable | Applies To | Required | Default | Description |
|----------|------------|----------|---------|-------------|
| `SOKO_LISTEN` | `soko` | No | `127.0.0.1:9000` | Server bind address |
| `SOKO_DATA_DIR` | `soko` | No | `./data` | Server storage root |
| `SOKO_ACCESS_KEY_ID` | `soko`, `soko-client` | No | (none) | Static access key (falls back to `AWS_ACCESS_KEY_ID`) |
| `SOKO_SECRET_ACCESS_KEY` | `soko`, `soko-client` | No | (none) | Static secret key (falls back to `AWS_SECRET_ACCESS_KEY`) |
| `AWS_SESSION_TOKEN` | `soko-client` | No | (none) | Temporary session token (`X-Amz-Security-Token`) for AWS/STS endpoints |
| `SOKO_ENDPOINT` | `soko-client` | No | (none) | S3 endpoint URL (falls back to `AWS_ENDPOINT_URL`) |
| `AWS_REGION` | `soko-client` | No | `us-east-1` | SigV4 region |
| `RUST_LOG` | Both | No | `info` | Logging filter |

---

## Exit Codes

| Code | Meaning |
|------|---------|
| `0` | Success (including `304 Not Modified` unless `--fail-on-304` is set) |
| `1` | General runtime, network, or partial-stream I/O error |
| `2` | Invalid CLI arguments, URI, or byte-range syntax |
| `3` | Authentication / SigV4 failure (`403`) |
| `4` | Resource not found (`404 NoSuchBucket` / `NoSuchKey`) |
| `5` | Precondition or range failure (`412 Precondition Failed` / `416 Range Not Satisfiable`) |
| `6` | `304 Not Modified` when `--fail-on-304` is enabled |
