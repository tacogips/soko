# Command Design

This document defines the CLI command interfaces for the binaries in this repository:
- `soko-server`: self-hosted, read-optimized S3-compatible and GraphQL object storage server and maintenance CLI (`crates/soko-server`).
- `soko-reader`: strictly read-only S3 + GraphQL client CLI (`crates/soko-client`), built for containers where writes must not be permitted.
- `soko`: full read+write S3 + GraphQL client CLI (`crates/soko-client`), replacing the legacy `soko-client` binary name.

For GraphQL endpoint, schema, authentication, and read-only validation details, see [design-graphql.md](./design-graphql.md).

---

## `soko-server` (Server CLI)

### Subcommands

| Command | Description |
|---------|-------------|
| `soko-server serve` | Start the S3-compatible and GraphQL (`POST /graphql`) HTTP server |
| `soko-server bucket create <name>` | Create a bucket against the data directory (validates `BucketName` before opening storage; exits `2` on invalid name) |
| `soko-server bucket list` | List buckets in `metadata.db` |
| `soko-server bucket delete <name>` | Delete an empty bucket (validates `BucketName` before opening storage; exits `2` on invalid name) |
| `soko-server key generate [--caps <list>] [--buckets <list>]` | Generate a new access key / secret key pair with coarse capabilities (`read,write,delete,list,admin`) and optional bucket allowlist (either `"*"` alone or comma-separated valid bucket names; mixing `"*"` with other names exits `2`), printing a `[[keys]]` TOML snippet |
| `soko-server user <create\|list\|passwd\|delete>` | Manage SQLite Web GUI / admin user accounts in `--auth-db` (see [design-gui-auth-adapters.md](./design-gui-auth-adapters.md)) |
| `soko-server compact [--min-dead-ratio <ratio>] [--force]` | Run offline packed-segment compaction against `--data-dir` (`--min-dead-ratio` defaults to `0.5`, valid `(0.0, 1.0]`; `--force` compacts any segment with dead bytes > 0) |
| `soko-server gc` | Reclaim unreferenced blobs, retired segments, orphan blobs outside `tmp/`, and expired multipart parts |
| `soko-server verify` | Non-mutating offline verification of `metadata.db` against on-disk objects and packed segments (uses `redb::ReadOnlyDatabase`'s writer-excluding shared lock without a separate exclusive lock, startup recovery, tail truncation, or in-place DB repair; exits `1` on writer lock conflict, exits `1` with an explicit repair-required diagnostic if `metadata.db` is unclean (`RepairAborted`), and when readable fails on missing, short, or trailing-byte segments and invalid packed headers/CRC32C while preserving all on-disk files untouched) |

Note: `soko-server bucket ...`, `soko-server compact`, and `soko-server gc` open `metadata.db` with `redb`'s exclusive database lock, and `soko-server verify` opens `metadata.db` with `redb::ReadOnlyDatabase`'s writer-excluding shared lock; all four report a clear lock error (exit code `1`) if a writer such as `soko-server serve` is running against the same `--data-dir`.

### `soko-server serve` Flags and Options

| Flag | Type | Default | Description |
|------|------|---------|-------------|
| `--listen <addr>` | `SocketAddr` | `127.0.0.1:9000` | HTTP bind address |
| `--data-dir <path>` | `PathBuf` | `./data` | Root directory for `metadata.db`, `objects/`, `segments/`, `tmp/` |
| `--config <path>` | `PathBuf` | (none) | Optional TOML configuration file (precedence: CLI flags > env vars > config file > defaults) |
| `--domain <host>` | `String` (repeatable) | (none) | Configured domain(s) enabling virtual-host-style `<bucket>.<domain>` routing |
| `--region <str>` | `String` | `us-east-1` | Expected SigV4 signing region |
| `--fd-cache-size <n>` | `usize` | `4096` | Maximum open FDs in the `moka` LRU cache (`0` disables caching; clamped at startup so `258 + fd_cache_size + max_concurrent_reads + reserve <= RLIMIT_NOFILE`) |
| `--inline-read-threshold <bytes>` | `u64` | `262144` (256 KiB) | Slices up to this size fill a single `Bytes` frame (`pread_exact` loop) on `pread`/TLS connections |
| `--worker-threads <n>` | `usize` | CPU cores | Tokio async network/HTTP worker threads |
| `--disk-io-threads <n>` | `usize` | `2 * CPU cores` | Dedicated blocking disk I/O pool threads (isolated from HTTP event loop) |
| `--cold-write-threshold <bytes>` | `u64` | `0` (off) | Use `F_NOCACHE` (macOS, set before write) / post-`fdatasync` `DONTNEED` (Linux) for writes >= threshold (`0` keeps normal writes warm) |
| `--allow-unsigned-payload` | `bool` | `false` | Permit `UNSIGNED-PAYLOAD` on body-carrying plaintext HTTP requests (always allowed on bodyless requests and over TLS) |
| `--packed-threshold <bytes>` | `u64` | `1048576` (1 MiB) | Objects smaller than this threshold use packed segments (`0` disables packing for new writes; existing packed objects remain readable) |
| `--segment-max-bytes <bytes>` | `u64` | `268435456` (256 MiB) | Target maximum packed segment file size before sealing and rolling to a new segment (must be `> 0`, exits `2` otherwise) |
| `--compact-interval-secs <secs>` | `u64` | `60` | Background online compaction sweep interval in seconds (`0` disables background compaction timer) |
| `--compact-dead-ratio <ratio>` | `f64` | `0.5` | Minimum dead-byte ratio `(committed_len - live_bytes) / committed_len` in `(0.0, 1.0]` before online compaction rewrites a segment |
| `--zero-copy <mode>` | `auto\|off` | `auto` | Enable OS `sendfile()` fast path on eligible plaintext HTTP/1.1 connections (`off` forces Hyper-managed `ReadBackend` streaming; TLS/HTTP/2 always use `ReadBackend`) |
| `--tail-cache-bytes <bytes>` | `u64` | `0` (off) | Hard synchronous byte cap for the opt-in L1 `moka` tail/footer slice cache, covering resident cached payloads, admitted in-flight fills, and evicted payloads still held by active responses (`0` disables caching; unadmitted misses bypass to bounded streaming or `sendfile`; keyed strictly by immutable `(FileKey, phys_offset, len)` after auth/provenance/conditional checks) |
| `--tail-cache-max-slice <bytes>` | `u64` | `262144` (256 KiB) | Maximum slice length eligible for the L1 tail/footer cache (must be in `1..=u32::MAX`, exits `2` otherwise; per-fill guard caps admitted fills to `min(tail_cache_max_slice, tail_cache_bytes, inline_read_threshold, 16 MiB)`, routing larger requests through bounded streaming or `sendfile`) |
| `--read-hint <mode>` | `auto\|sequential\|random\|off` | `auto` | Advisory OS read-ahead & cache-hint policy (`auto`: random+prefetch on packed/range reads, sequential on large full blobs; `sequential`/`random`: forced mode; `off`: skip hints and Linux `O_NOATIME`; never fails reads on unsupported filesystems) |
| `--io-engine <mode>` | `auto\|pread\|io_uring` | `auto` | Positioned-read backend (`auto`: `pread` on macOS, probes Linux `io_uring` setup plus a real bounded positioned `READ` completion at startup when compiled with Cargo feature `io-uring` and falls back to `pread` on any probe failure; `pread`: force portable `pread`; explicit `io_uring` exits `2` before serving when unsupported on current platform/build or if the startup positioned-`READ` probe fails) |
| `--sync-mode <mode>` | `strict\|barrier\|relaxed` | `strict` | Durability sync mode (`strict`: `fsync`/`F_FULLFSYNC` + dir sync; `barrier`: `F_BARRIERFSYNC` on macOS; `relaxed`: cache-only writes) |
| `--public-read` | `bool` | `false` | Allow unauthenticated `GET`/`HEAD`/`HeadBucket` (self-hosted static asset mode) |
| `--tls-cert <path>` | `PathBuf` | (none) | Optional PEM TLS certificate chain enabling built-in `rustls` TLS + HTTP/2 (`h2` ALPN); must be paired with `--tls-key` (exits `2` if only one is supplied) |
| `--tls-key <path>` | `PathBuf` | (none) | Optional PEM TLS private key; must be paired with `--tls-cert` (exits `2` if only one is supplied) |
| `--derivatives-enabled` | `bool` | `false` | Enable optional non-mutating background derivative worker (WebP thumbnails + optional `qpdf` PDF linearization); never overwrites ordinary non-worker-owned objects |
| `--derivatives-bucket <name>` | `String` | (none) | Optional dedicated derived bucket (`<src_bucket>/<src_key>/<artifact>`); fails closed and skips publication if `<name>`'s read audience is broader than the source bucket's, and persisted cross-bucket derivatives unconditionally require source-bucket-instance (`bucket_id`) match and source-bucket read authorization on `GET`/`HEAD`/`CopyObject` even after bucket recreation, restarts, or `--derivatives-enabled=false`. If omitted, writes under `--derivatives-prefix` in the source bucket |
| `--derivatives-prefix <prefix>` | `String` | `_soko_derived/` | Reserved key prefix in source bucket used when `--derivatives-bucket` is unset (must be non-empty; inherits exact source bucket read permissions and preserves any pre-existing ordinary objects at colliding keys) |
| `--thumbnail-sizes <csv>` | `String` | `256,512,1024` | Comma-separated max-dimension pixel sizes (`1..=4096`, up to 8 sizes) for WebP image thumbnails |
| `--qpdf-bin <path>` | `PathBuf` | `qpdf` | Path to `qpdf` executable for optional PDF linearization (gracefully skips with warning if absent) |
| `--graphql-max-object-bytes <bytes>` | `u64` | `4194304` (4 MiB) | Maximum inline object byte payload allowed on `POST /graphql` `object` reads and `putObject` writes (valid `1..=16777216`, exits `2` outside bounds) |
| `--log-level <level>` | `str` | `info` | Initializes `tracing-subscriber` log filter (`error`, `warn`, `info`, `debug`, `trace`; `RUST_LOG` overrides if explicitly set when `--log-level` is omitted; `--log-level` overrides `RUST_LOG` per CLI > env precedence) |

### Server TOML Configuration (`--config`) & Key Loading

```toml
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
tail_cache_bytes = 0
tail_cache_max_slice = 262144
read_hint = "auto"
io_engine = "auto"
graphql_max_object_bytes = 4194304
# tls_cert = "/path/to/cert.pem"
# tls_key = "/path/to/key.pem"
virtual_host_domains = ["s3.local"]

[derivatives]
enabled = false
# target_bucket = "soko-derived"   # optional; omit to use prefix in source bucket
prefix = "_soko_derived/"
thumbnail_sizes = [256, 512, 1024]
max_source_bytes = 67108864
max_concurrency = 2
queue_capacity = 256
qpdf_bin = "qpdf"
qpdf_timeout_secs = 30

[[keys]]
access_key_id = "SOKO_READWRITE_KEY"
secret_access_key = "replace-with-secret"
caps = ["read", "write", "delete", "list", "admin"]
# Optional bucket allowlist; omit or use ["*"] for BucketScope::All
buckets = ["photos", "parquet"]
```

- **Environment bootstrap key**: When `SOKO_ACCESS_KEY_ID` + `SOKO_SECRET_ACCESS_KEY` (falling back to `AWS_ACCESS_KEY_ID` + `AWS_SECRET_ACCESS_KEY`) are set, that key is registered with full capabilities (`read,write,delete,list,admin`) and `BucketScope::All`.
- **Fail-closed default**: Starting `soko-server serve` with zero configured keys denies all non-public operations (both S3 and `/graphql`) with `403 AccessDenied` / GraphQL `FORBIDDEN` (and permits only `GET`/`HEAD`/`HeadBucket` and public-bucket GraphQL `bucket`/`headObject`/`object` reads if `--public-read` is enabled).

---

## `soko-reader` (Read-Only Client CLI)

`soko-reader` is a dedicated strictly read-only client binary built for restricted containers and read-only workloads. Write subcommands (`put`, `rm`, `mb`, `rb`, `gql create-bucket`, `gql delete-bucket`, `gql put`, `gql delete`, `gql mutate`) and write presign methods (`PUT`, `DELETE`) are **not present in its CLI grammar** (exiting `2` at parse time). Internally, `soko-reader` always configures read+list-only SDK capabilities (`ReadOnlyClient`) and parses raw GraphQL documents with `soko-s3-core::graphql::validate_read_only_document`, rejecting any document containing a `mutation` or `subscription` operation with exit code `2` before sending any network request.

### S3 Read Subcommands

| Command | Description |
|---------|-------------|
| `soko-reader get <s3-uri> [dest]` | Download an object via atomic staging file (auto-selects streaming or parallel ranged download). If `[dest]` is omitted, writes to the basename of `<key>` in the current directory (rejecting path traversal). Existing `[dest]` is untouched on `304` or error. |
| `soko-reader cat <s3-uri>` | Stream an object (or `--range`) directly to `stdout`. When `--range` is supplied, validates `206 Partial Content` and `Content-Range` before emitting bytes (never silently dumping a `200` full object). All progress, warnings, and errors are written strictly to `stderr`. If a stream or `stdout` write fails mid-transfer after emitting bytes, exits non-zero (`1`) and logs the object key and exact failed object byte interval on `stderr`. |
| `soko-reader head <s3-uri>` | Print object metadata (`Content-Length`, `ETag`, `Content-Type`, `Last-Modified`) |
| `soko-reader ls [s3-uri]` | List buckets (when neither `[s3-uri]` nor `--bucket` is given) or paginate across all `ListObjectsV2` pages by bucket/prefix (using `--bucket <name>` when `[s3-uri]` is omitted or bare) |
| `soko-reader presign <s3-uri> [--method <GET\|HEAD>] [--expires <sec>]` | Generate a read-only SigV4 presigned URL (`--method` strictly restricted to `GET` or `HEAD`, default `GET`; `--expires` default `3600`, valid `1..=604800`, exiting `2` outside bounds or for `PUT`/`DELETE`) |
| `soko-reader bench-read <s3-uri> [--iterations <n>] [--profile <sequential\|range\|tail>] [--tail-bytes <n>]` | Benchmark read workloads reporting throughput (MB/s), ops/s, and p50/p95/p99 latency in text or `--json` format (supports `--range`, `--concurrency`, `--chunk-size`, `--json`) |

### GraphQL Read Subcommands (`gql`, alias `graphql`)

| Command | Description |
|---------|-------------|
| `soko-reader gql buckets` | List accessible buckets via GraphQL `buckets` query |
| `soko-reader gql bucket <name>` | Inspect a bucket via GraphQL `bucket(name)` query (exits `4` if absent) |
| `soko-reader gql ls <s3-uri\|bucket> [--prefix <p>] [--delimiter <d>] [--max-keys <n>] [--continuation-token <t>] [--start-after <k>]` | List objects in a bucket via GraphQL `objects` query |
| `soko-reader gql head <s3-uri>` | Fetch object metadata via GraphQL `headObject` query (exits `4` if absent) |
| `soko-reader gql get <s3-uri> [--encoding <utf8\|base64>] [--offset <n>] [--length <n>] [--output <path>]` | Fetch object metadata and inline content slice via GraphQL `object` query (default `--encoding utf8`; writes decoded bytes to `--output` or `stdout`, or structured JSON when `--json` is set; exits `4` if absent) |
| `soko-reader gql query <document-or-@file> [--variables <json-or-@file>] [--operation-name <name>]` | Execute a raw GraphQL **query** document (`@path` reads from file, `-` reads from `stdin`; `--variables` accepts JSON object or `@path`). Parses the document client-side and rejects any `mutation` or `subscription` operation with exit code `2` before sending any HTTP request. |

---

## `soko` (Read+Write Client CLI)

`soko` is the primary full-capability client CLI (replacing the legacy `soko-client` binary target). It exposes **all `soko-reader` subcommands** above (with `soko presign` additionally allowing `--method PUT` and `--method DELETE`, and `soko gql query` still enforcing read-only query validation), plus the write and mutation subcommands below.

### Additional S3 Write Subcommands

| Command | Description |
|---------|-------------|
| `soko put <src> <s3-uri>` | Upload a file or stdin (`-`). Known-size files auto-select single PUT (`<= multipart_threshold`, default `8 MiB`) or multipart upload scaling `part_size = max(configured_part_size, 5 MiB, ceil(file_size / 10_000))`. Unknown-length stdin (`-`) validates options upfront (`stream_part_size = max(configured_part_size, 5 MiB) <= 5 GiB`, `concurrency >= 1`, and `multipart_threshold <= stream_part_size`, exiting `2` if invalid before reading) and uses fixed `stream_part_size` (default `8 MiB`): issues single PUT if EOF occurs at `<= multipart_threshold` (`8 MiB` default single-PUT threshold, buffering at most `multipart_threshold + 1` bytes), otherwise streams multipart parts `1..=10_000` with peak RAM bounded to `concurrency * stream_part_size + 1` bytes and a deterministic default multipart stream ceiling of `83,886,080,000` bytes (`78.125 GiB` = `10_000 * 8 MiB`); after full part `10_000`, probes for 1 additional byte and completes only on exact EOF, otherwise aborts the multipart upload without issuing part `10_001` and exits `1` (never silently truncating); mid-stream read errors also abort and exit `1`. |
| `soko rm <s3-uri>` | Delete an object |
| `soko mb <bucket>` | Create a bucket |
| `soko rb <bucket>` | Remove an empty bucket |
| `soko presign <s3-uri> [--method <GET\|PUT\|HEAD\|DELETE>] [--expires <sec>]` | Generate a SigV4 presigned URL signing `X-Amz-Date` and `X-Amz-Expires` (defaults: `--method GET`, `--expires 3600`; valid `--expires` range `1..=604800` seconds, exiting with code `2` outside bounds) |

### Additional GraphQL Write Subcommands (`gql`, alias `graphql`)

| Command | Description |
|---------|-------------|
| `soko gql create-bucket <name> [--public-read]` | Create a bucket via GraphQL `createBucket` mutation |
| `soko gql delete-bucket <name>` | Delete an empty bucket via GraphQL `deleteBucket` mutation |
| `soko gql put <s3-uri> (--data <text> \| --file <path>) [--encoding <utf8\|base64>] [--content-type <mime>] [--meta <key=value>]...` | Upload an object via GraphQL `putObject` mutation (`--file -` reads stdin). `--encoding` selects the GraphQL wire `ContentEncoding` (`utf8` or `base64`): when omitted, `--data` defaults to `utf8` and `--file` defaults to `base64` (lossless for binary or escape-heavy UTF-8 up to `graphql_max_object_bytes`); when explicitly specified, the CLI honors that exact wire encoding (`--data ... --encoding base64` base64-encodes the UTF-8 text bytes losslessly so escape-heavy text fits within the server's HTTP POST body cap; `--file ... --encoding utf8` validates UTF-8 upfront and sends wire `UTF8`, which may return HTTP `413` if JSON escaping exceeds the server's HTTP POST body cap). |
| `soko gql delete <s3-uri>` | Delete an object via GraphQL `deleteObject` mutation |
| `soko gql mutate <document-or-@file> [--variables <json-or-@file>] [--operation-name <name>]` | Execute a raw GraphQL **mutation** document (`@path` reads from file, `-` reads from `stdin`; `--variables` accepts JSON object or `@path`; validates client-side that the selected operation is a `mutation`) |

URI format: `s3://<bucket>/<key>`, or `<key>` when `--bucket <name>` is supplied.

### Client (`soko` & `soko-reader`) Global & Read-Optimization Flags

| Flag | Type | Default | Description |
|------|------|---------|-------------|
| `--endpoint <url>` | `String` | (from env) | S3 endpoint URL (`http://` or `https://`, e.g., `https://127.0.0.1:9000`) |
| `--ca-cert <path>` | `PathBuf` | (none) | Optional PEM CA certificate file to trust for self-hosted `https://` endpoints (env: `SOKO_CA_CERT`) |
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
| `--json` | `bool` | `false` | Emit structured JSON output for `head`, `ls`, `bench-read`, and `gql` commands |

### `bench-read` Profiles & Output Schema

| Flag | Type | Default | Description |
|------|------|---------|-------------|
| `--iterations <n>` | `u32` | `1` | Number of benchmark iterations/operations to execute (must be `>= 1`, exits `2` otherwise) |
| `--profile <mode>` | `sequential\|range\|tail` | `sequential` | Workload profile: `sequential` reads full object (or explicit `--range`) in ETag-pinned chunks across `--iterations` (`0`-byte object without `--range` issues full `GET`); `range` executes `--iterations` concurrent ETag-pinned `Range GET` operations (using explicit `--range` if given, or deterministically striding `min(chunk_size, size)` slices across `[0, size)`; `0`-byte object exits `5`); `tail` executes `--iterations` concurrent ETag-pinned tail `Range GET` reads of the last `min(tail_bytes, size)` bytes |
| `--tail-bytes <bytes>` | `u64` | `65536` (64 KiB) | Tail slice length for `--profile tail` (must be `>= 1`, exits `2` otherwise; combining `--profile tail` with `--range` exits `2`; `0`-byte object exits `5`) |

- **Text Output**: `profile=<profile> <throughput_mb_s:.2> MB/s <ops_per_sec:.2> ops/s p50=<p50_ms:.2>ms p95=<p95_ms:.2>ms p99=<p99_ms:.2>ms`
- **JSON Output (`--json`)**:
  ```json
  {
    "profile": "tail",
    "iterations": 100,
    "bytes_transferred": 6553600,
    "elapsed_ms": 12.34,
    "throughput_mb_s": 531.09,
    "ops_per_sec": 8103.73,
    "p50_ms": 0.11,
    "p95_ms": 0.18,
    "p99_ms": 0.25
  }
  ```

---

## Environment Variables

| Variable | Applies To | Required | Default | Description |
|----------|------------|----------|---------|-------------|
| `SOKO_LISTEN` | `soko-server` | No | `127.0.0.1:9000` | Server bind address |
| `SOKO_DATA_DIR` | `soko-server` | No | `./data` | Server storage root |
| `SOKO_ACCESS_KEY_ID` | `soko-server`, `soko`, `soko-reader` | No | (none) | Static access key (falls back to `AWS_ACCESS_KEY_ID`) |
| `SOKO_SECRET_ACCESS_KEY` | `soko-server`, `soko`, `soko-reader` | No | (none) | Static secret key (falls back to `AWS_SECRET_ACCESS_KEY`) |
| `AWS_SESSION_TOKEN` | `soko`, `soko-reader` | No | (none) | Temporary session token (`X-Amz-Security-Token`) for AWS/STS endpoints (empty value `""` is treated as unset) |
| `SOKO_ENDPOINT` | `soko`, `soko-reader` | No | (none) | S3/GraphQL endpoint URL (falls back to `AWS_ENDPOINT_URL`) |
| `SOKO_CA_CERT` | `soko`, `soko-reader` | No | (none) | Custom PEM CA certificate path for self-hosted HTTPS endpoints |
| `AWS_REGION` | `soko`, `soko-reader` | No | `us-east-1` | SigV4 region |
| `RUST_LOG` | All | No | `info` | Initializes `tracing-subscriber` logging filter (emitted to `stderr` so `stdout` remains clean for `cat`/`--json`/`gql`/`key generate`) |

---

## Exit Codes

| Code | Meaning |
|------|---------|
| `0` | Success (including `304 Not Modified` unless `--fail-on-304` is set) |
| `1` | General runtime, network, malformed server XML/JSON/ETag/protocol response, GraphQL `CONFLICT`/`PAYLOAD_TOO_LARGE`/`INTERNAL_ERROR`, or partial-stream I/O error |
| `2` | Invalid CLI arguments, TOML configuration, unsupported explicit `--io-engine io_uring`, URI, byte-range syntax, disallowed write/mutation command in `soko-reader`, invalid GraphQL syntax/read-only violation, or GraphQL `BAD_USER_INPUT`/`SYNTAX_ERROR`/`VALIDATION_ERROR` (never used for malformed server responses) |
| `3` | Authentication / SigV4 failure (`403`) or GraphQL `FORBIDDEN`/`UNAUTHENTICATED` |
| `4` | Resource not found (`404 NoSuchBucket` / `NoSuchKey`) or GraphQL `NOT_FOUND` / `null` on `gql bucket`/`gql head`/`gql get` |
| `5` | Precondition or range failure (`412 Precondition Failed` / `416 Range Not Satisfiable`) or GraphQL `RANGE_NOT_SATISFIABLE` |
| `6` | `304 Not Modified` when `--fail-on-304` is enabled |
