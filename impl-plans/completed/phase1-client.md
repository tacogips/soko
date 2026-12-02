# Phase 1 `soko-client` Async SDK & CLI Implementation Plan

**Plan ID**: `phase1-client`
**Status**: Completed
**Design Reference**: `design-docs/specs/design-soko-client.md#layer-2-soko-client-async-sdk`, `design-docs/specs/command.md#soko-client-client-cli`
**Created**: 2026-12-02
**Last Updated**: 2026-12-02

---

## Design Document Reference

**Sources**: `design-docs/specs/design-soko-client.md`, `design-docs/specs/command.md`, `verification/ClientRangePlan.lean`, `verification/AuthCapability.lean`

### Intent & Context
Implement the first-class async S3 client SDK (`soko_client` library) and `soko-client` CLI binary on top of `soko-s3-core`. Runs in Wave 3 in parallel with `phase1-server` with zero compile-time dependency on `soko-storage` or `soko-server`.

### Scope
**Included**:
- Pluggable `AsyncTransport` trait + default Tokio + Hyper HTTP/1.1 Keep-Alive pooled transport (`max_idle_per_host >= concurrency`).
- `SokoClientBuilder` with coarse `Capabilities` guardrail (`.read_only()`, rejected in `soko-s3-core` before signing/I/O) and compile-time `ReadOnlyClient` wrapper.
- Full Phase 1 S3 client operations (`list_buckets`, `head_bucket`, `create_bucket`, `delete_bucket`, `list_objects_v2`, `head_object`, `get_object`, `get_object_stream`, `put_object`, `delete_object`, `delete_objects`, `copy_object`, `presign_url`), bodyless `HEAD` error handling (`DESIGN-005`), and retry/backoff using `RetryClass`.
- Version-safe parallel ranged download (`download_file`) with strict per-chunk `206` + `Content-Range` + `ETag` + length validation, `pwrite` into sibling temp staging file (`<dest>.soko-part-<id>`), `412` cancel/drain/discard/retry, sync + atomic rename.
- Session-pinned `AsyncObjectReader` (`read_range`, `read_ranges_batch` with bounded coalescing and exact caller order, `prefetch_tail`).
- Auto-scaling concurrent multipart uploader (`upload_file`, scaling `part_size` for >10,000 parts, HTTP `200 <Error>` detection, `AbortMultipartUpload` on unrecoverable failure).
- Opt-in `CachedClient` on-disk ETag cache (`--cache-dir`, SHA-256 key of `(endpoint, auth_scope, bucket, key, range)`, atomic rename, `If-None-Match` -> `304`).
- `soko-client` CLI binary (`get`, `cat`, `head`, `put`, `rm`, `ls`, `mb`, `rb`, `presign`, `bench-read`, exit codes `0..=6`, `--json`).
- Deterministic `MockTransport` SDK tests and CLI unit tests.

**Excluded (Non-Goals)**:
- Built-in `rustls` TLS and HTTP/2 transport (deferred/pluggable behind `AsyncTransport`).
- Running live `soko-server` in `soko-client` tests (covered by Wave 4 `phase1-e2e-integration`).

---

## Modules & Pinned Contracts

Keep every `.rs` file under 1000 lines; follow `.claude/skills/rust-coding-standards/SKILL.md`.

### 1. `crates/soko-client/src/transport.rs`
```rust
pub struct TransportRequest { pub head: HttpRequestHead, pub body: Bytes }
pub struct TransportResponse { pub head: HttpResponseHead, pub body: BoxByteStream }

pub trait AsyncTransport: Send + Sync {
    fn send(&self, req: TransportRequest) -> Pin<Box<dyn Future<Output = Result<TransportResponse, ClientError>> + Send + '_>>;
}
```
- `HyperTransport`: Tokio + `hyper_util::client::legacy::Client` (HTTP/1.1 Keep-Alive pool with `pool_max_idle_per_host(max_idle_per_host)` >= read concurrency).
- Define `ClientError` (`thiserror::Error`: `Core(CoreError)`, `S3(S3Error)`, `CapabilityDenied(S3Op)`, `NotModified304`, `ChunkValidation(String)`, `Transport(String)`, `Io(std::io::Error)`, `InvalidUri(String)`).

### 2. `crates/soko-client/src/client.rs`
```rust
pub struct SokoClientBuilder { /* endpoint, credentials, capabilities, concurrency, max_retries, transport, clock */ }
impl SokoClientBuilder {
    pub fn new(endpoint: EndpointConfig) -> Self;
    pub fn credentials(self, creds: Credentials) -> Self;
    pub fn capabilities(self, caps: Capabilities) -> Self;
    pub fn read_only(self) -> Self;
    pub fn concurrency(self, n: usize) -> Self;
    pub fn max_retries(self, n: u32) -> Self;
    pub fn transport(self, transport: Arc<dyn AsyncTransport>) -> Self;
    pub fn clock(self, clock: Arc<dyn Fn() -> Timestamp + Send + Sync>) -> Self;
    pub fn build(self) -> Result<SokoClient, ClientError>;
}

pub struct ReadOnlyClient(SokoClient); // exposes ONLY head_bucket, head_object, get_object, get_object_stream, download_file, open_reader, presign_get
```
- Every operation calls `check_client_guardrail(self.caps, op)` FIRST before signing or invoking `AsyncTransport`.
- **SigV4 payload signing default**: `SokoClient` signs ALL header-authenticated requests using `PayloadHashMode::ExactSha256(sha256_hex(&body))` by default (including `PUT`, `UploadPart`, `DeleteObjects` with `Content-MD5`, `CompleteMultipartUpload`, and empty-body SHA-256 on `GET`/`HEAD`/`DELETE`) so writes succeed against default `soko-server` without `--allow-unsigned-payload`.
- Error parsing: for `HEAD` requests (`head_bucket`, `head_object`), call `soko_s3_core::xml::parse_head_error` (**DESIGN-005**, zero body read); for non-`HEAD`, parse XML `<Error>` body via `parse_error_xml`.
- Retry loop obeys `classify_retry` up to `max_retries` with bounded exponential backoff (skipping retry on `NonRetryable`).
- `presign_url(&self, method, bucket, key, expires_secs)` delegates to `soko_s3_core::sigv4::presign_url` (rejecting `expires_secs` outside `1..=604_800` — **DESIGN-003**).

### 3. `crates/soko-client/src/download.rs`
```rust
pub struct DownloadOptions {
    pub range: Option<RangeSpec>,
    pub chunk_size: u64,          // default 4 MiB
    pub parallel_threshold: u64,  // default 8 MiB
    pub concurrency: usize,       // default 8 (clamped 1..=64)
    pub if_none_match: Option<String>,
    pub retry_on_etag_change: bool,
    pub max_retries: u32,
}
```
- `download_file(&self, bucket, key, dest: &Path, opts: &DownloadOptions) -> Result<DownloadOutcome, ClientError>`:
  - Performs `HEAD` (handling `304 Not Modified` without touching existing `dest`).
  - If `target_len <= parallel_threshold`: single streaming `GET` with `If-Match: <etag>` into sibling staging file `<dest>.soko-part-<id>`, sync, atomic `rename`.
  - If `target_len > parallel_threshold`: partitions `[start, stop]` via `plan_range_chunks`, schedules up to `concurrency` parallel chunk tasks sending `Range` + `If-Match: <etag>`.
  - Strict validation on EVERY chunk via `validate_range_chunk`: status `206` (reject `200`), exact `Content-Range`, matching strong `ETag`, exact byte count. Writes validated bytes via positioned `pwrite` (`write_all_at` on Unix) into the sibling staging file.
  - On `412 Precondition Failed` or validator mismatch: cancels and drains all in-flight chunk workers, removes staging file, and retries from fresh `HEAD` within `max_retries` if `retry_on_etag_change`.
  - Syncs staging file and atomically renames to `dest` ONLY after all chunks pass validation. Existing `dest` is never clobbered on `304` or error.

### 4. `crates/soko-client/src/reader.rs`
```rust
pub struct AsyncObjectReader { /* client, bucket, key, size: u64, etag: ETag, coalesce_cfg, tail_cache: Option<(u64, Bytes)> */ }
impl AsyncObjectReader {
    pub async fn open(client: SokoClient, bucket: BucketName, key: ObjectKey, coalesce_cfg: CoalesceConfig) -> Result<Self, ClientError>;
    pub async fn read_range(&self, offset: u64, len: u64) -> Result<Bytes, ClientError>;
    pub async fn read_ranges_batch(&self, ranges: &[(u64, u64)]) -> Result<Vec<Bytes>, ClientError>;
    pub async fn prefetch_tail(&mut self, tail_bytes: u64) -> Result<Bytes, ClientError>;
}
```
- Attaches `If-Match: <pinned etag>` to EVERY request so Parquet footer and Row Groups never mix object versions.
- `read_ranges_batch` calls `plan_coalesced_ranges`, fetches merged spans concurrently (validating each `206` span), and slices back into exact caller order including overlaps/duplicates.

### 5. `crates/soko-client/src/upload.rs`
```rust
pub struct UploadOptions { pub part_size: u64, pub multipart_threshold: u64, pub concurrency: usize, pub content_type: Option<String> }
```
- `upload_file(&self, src: &Path, bucket, key, opts)`:
  - Single-shot `put_object` when `file_size <= multipart_threshold` (default `8 MiB`).
  - Multipart when larger: computes `effective_part_size = max(opts.part_size.max(5_242_880), file_size.div_ceil(10_000))` to guarantee `<= 10_000` parts.
  - Bounded concurrent `UploadPart` workers reading replayable file slices via `pread`/`seek` and signing each part slice and `CompleteMultipartUpload` XML body with `PayloadHashMode::ExactSha256` so retries never consume a non-replayable stream and succeed against default `soko-server`.
  - Calls `CompleteMultipartUpload` and parses XML even on HTTP `200` to catch embedded `<Error>`.
  - On any unrecoverable failure after `CreateMultipartUpload`, calls `AbortMultipartUpload` best-effort before returning the error.

### 6. `crates/soko-client/src/cache.rs`
- `CachedClient { inner: SokoClient, cache_dir: PathBuf, auth_scope_id: String }`:
  - Cache key = lowercase hex SHA-256 of `(endpoint_url, auth_scope_id, bucket, key, range_spec)`.
  - Stores `<hash>.meta.json` (`etag`, `content_type`, `last_modified`, `size`) and `<hash>.data` via atomic sibling temp-file + `rename`.
  - On read hit: sends `If-None-Match: <cached_etag>`; on `304`, serves cached payload with zero transfer; on `200`/`206`, atomically updates cache entry.

### 7. `crates/soko-client/src/cli.rs`, `src/lib.rs`, `src/main.rs`
- Subcommands matching `design-docs/specs/command.md:75-109`:
  - `get <s3-uri> [dest]` (default `dest` = sanitized basename of `<key>`, rejecting `..` / `/` / empty path traversal)
  - `cat <s3-uri>` (streams bytes strictly to `stdout`; warnings/errors strictly to `stderr`; mid-stream failure logs key + failed byte interval to `stderr` and exits `1`)
  - `head <s3-uri>`, `put <src> <s3-uri>` (supports `-` for stdin), `rm <s3-uri>`, `ls [s3-uri]`, `mb <bucket>`, `rb <bucket>`
  - `presign <s3-uri> [--method GET|PUT|HEAD|DELETE] [--expires <sec>]` (default `GET`, `3600`; rejects outside `1..=604800` with exit code `2` — **DESIGN-003**)
  - `bench-read <s3-uri> [--iterations <n>]` (reports throughput MB/s and p50/p99 latency; supports `--json`)
- Global flags (`--endpoint`, `--bucket`, `--region`, `--addressing`, `--range`, `--concurrency` `1..=64`, `--chunk-size`, `--parallel-threshold`, `--max-retries`, `--if-none-match`, `--fail-on-304`, `--cache-dir`, `--json`) and env vars (`SOKO_ENDPOINT`/`AWS_ENDPOINT_URL`, `SOKO_ACCESS_KEY_ID`/`AWS_ACCESS_KEY_ID`, `SOKO_SECRET_ACCESS_KEY`/`AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`, `AWS_REGION`).
- Exit codes (`command.md:101-111`): `0` success (and `304` unless `--fail-on-304`), `1` runtime/network/IO, `2` invalid CLI/URI/range/expires, `3` auth `403`, `4` not found `404`, `5` precondition/range `412`/`416`, `6` `304` with `--fail-on-304`.
- Export `pub async fn run_cli<I, T>(args: I) -> ExitCode` from `soko_client::cli` for both `main.rs` and tests.

---

## Pitfalls & What Not To Do

- Do NOT accept HTTP `200` as a valid partial chunk in `download_file`; reject or fall back explicitly, never write `200` bytes at a chunk offset.
- Do NOT clobber an existing destination file on `304 Not Modified`, `412`, or mid-download error.
- Do NOT emit any diagnostic text to `stdout` in `soko-client cat`.
- Do NOT attempt to parse XML bodies on `HEAD` errors (`DESIGN-005`).
- Do NOT touch `Cargo.toml`, `Cargo.lock`, or any file outside `crates/soko-client/`.

---

## Test Cases & Verification

### Required Tests
- `crates/soko-client/tests/sdk_mock_transport.rs`:
  - `ReadOnlyClient` / `SokoClientBuilder::read_only()` rejects `put_object` / `delete_object` / `create_bucket` locally with `CapabilityDenied` and zero transport calls.
  - `DESIGN-005`: `head_object` / `head_bucket` receiving bodyless `404`/`403`/`304` returns structured `S3Error` / `NotModified304` without XML parsing failure.
  - `download_file`: parallel chunk assembly verified byte-for-byte; unexpected `200` on chunk fails; `412` mid-download cancels remaining chunks, discards staging file, retries from fresh `HEAD`, and writes new version atomically; existing `dest` untouched on `304` or unrecoverable failure.
  - `AsyncObjectReader`: `read_ranges_batch` merges adjacent ranges within bounds, handles overlapping/duplicate requests in exact caller order, attaches `If-Match` on every call, `prefetch_tail` caches trailing bytes.
  - `upload_file`: auto-scales part size above 10,000-part boundary; detects HTTP `200 <Error>` on `CompleteMultipartUpload` and invokes `AbortMultipartUpload`.
  - `CachedClient`: second read sends `If-None-Match` and serves cached bytes on `304`; different `auth_scope` / `endpoint` never cross-contaminates cache.
- `crates/soko-client/tests/client_cli.rs`:
  - URI parser (`s3://bucket/key`, bare key + `--bucket`, missing bucket -> exit `2`).
  - Default `get` destination path traversal (`../evil`, `a/../../evil`) rejected with exit `2`.
  - `presign --expires 0` and `--expires 604801` exit `2`; valid `presign --expires 3600` exits `0` with `X-Amz-Expires=3600`.
  - Exit code mapping for `403 -> 3`, `404 -> 4`, `412/416 -> 5`, `304` -> `0` (default) / `6` (`--fail-on-304`).

### Verification Commands
All Cargo/`mise` commands for this plan MUST set:
`CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-client" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-client/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-client"`

1. `CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-client" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-client/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-client" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p soko-client` -> exits `0`, all SDK & CLI tests pass.
2. `CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-client" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-client/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-client" mise exec -- cargo clippy -p soko-client --all-targets -- -D warnings` -> exits `0` with zero warnings.
3. `CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-client" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-client/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-client" mise exec -- cargo fmt -p soko-client -- --check` -> exits `0`.

## Amendment 2026-12-02 (blocked-wave-scope-or-contract, round 1)

- **Blocker addressed**: Authorized isolated generated build and sccache output locations for Wave 3 parallel execution without clashing with sibling `phase1-server` or `target/riela-runs`.
- **Decision**: Authorized per-plan `artifactRoots` (and matching `writePaths`) at `target/plans/phase1-client` and `.mise/cache/sccache-plans/phase1-client`, and pinned `CARGO_TARGET_DIR`, `CARGO_BUILD_BUILD_DIR`, and `SCCACHE_DIR` on all verification commands.

## Amendment 2026-12-02 (blocked-wave-scope-or-contract, round 2)

- **Cross-wave contract alignment with `phase1-s3-core` round 2**:
  - Consume fallible `encode_delete_objects_request_xml` and `encode_complete_multipart_request_xml` returning `Result<String, CoreError>` (propagating errors as `ClientError::Core`), and surface `ObjectKey` XML-1.0-illegal character rejection as `ClientError::Core` (CLI exit code `2`).
  - Consume `ResolvedRange::length() -> Option<u64>` and `Chunk::length() -> Option<u64>` without `.unwrap()` (mapping unexpected `None` to `ClientError::Core` / `ClientError::ChunkValidation`).

---

## Module Status

| Module | File Path | Status | Tests |
|--------|-----------|--------|-------|
| Transport | `crates/soko-client/src/transport.rs` | IMPLEMENTED; package checks passed | `sdk_mock_transport.rs` |
| Client & guardrails | `crates/soko-client/src/client.rs` | IMPLEMENTED; package checks passed | `sdk_mock_transport.rs` |
| Parallel downloader | `crates/soko-client/src/download.rs` | IMPLEMENTED; package checks passed | `sdk_mock_transport.rs` |
| AsyncObjectReader | `crates/soko-client/src/reader.rs` | IMPLEMENTED; package checks passed | `sdk_mock_transport.rs` |
| Multipart uploader | `crates/soko-client/src/upload.rs` | IMPLEMENTED; package checks passed | `sdk_mock_transport.rs` |
| Conditional cache | `crates/soko-client/src/cache.rs` | IMPLEMENTED; package checks passed | `sdk_mock_transport.rs` |
| CLI subcommands | `crates/soko-client/src/cli.rs` | IMPLEMENTED; package checks passed | `client_cli.rs` |
| Facade & entry | `crates/soko-client/src/lib.rs`, `crates/soko-client/src/main.rs` | IMPLEMENTED; package checks passed | `client_cli.rs` |

---

## Completion Criteria
- [x] All modules implemented under 1000 lines each.
- [x] All SDK read/write/cache/guardrail APIs and all 10 `soko-client` CLI subcommands tested and passing.
- [x] `cargo nextest run -p soko-client` and `cargo clippy -p soko-client --all-targets -- -D warnings` pass.
- [x] Progress log updated.

---

## Progress Log

### Session: 2026-12-02
**Tasks Completed**: Plan created
**Tasks In Progress**: None
**Blockers**: None
**Notes**: Ready for Wave 3 parallel execution alongside `phase1-server`.

### Session: 2026-12-02 (implementation)
**Tasks Completed**: Implemented SDK transport, client operations, download, reader, multipart upload, cache, CLI, and package tests.
**Tasks In Progress**: Formal reviews and integration are downstream.
**Blockers**: None identified.
**Notes**: Final package run passed 21 tests, clippy, and formatting; see `nextest-integration-9.log`, `clippy-integration-9.log`, and `fmt-integration-9.log` under `tmp/phase1-core-read-optimized-mvp-20261202-1/phase1-client/`. Earlier runs intermittently reported leaked output handles without an identified source; the last two runs reported none.

### Session: 2026-12-02 (CLIENT-ADV-001 repair)
**Tasks Completed**: Validate ranged response headers before reading, bound body frames in the shared transport helper, and preserve only 412 and validator mismatch download retries. Added four streaming-body regression tests.
**Verification**: `adv001-nextest-rerun.log` passed 25 tests without skips or reported leaks; `adv001-final-clippy.log` and `adv001-final-fmt.log` passed. An earlier unchanged-source run reported one intermittent leaky test in `adv001-final-nextest.log`. Logs are under `tmp/phase1-core-read-optimized-mvp-20261202-1/phase1-client/`.
**Next**: Independent review of the repair and downstream integration.

## Related Plans
- **Depends On**: `impl-plans/completed/phase1-s3-core.md`
- **Next**: `impl-plans/completed/phase1-e2e-integration.md`
