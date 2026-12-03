# Audit Plan 5: `soko-client` SDK & CLI Hardening, Bounded Stdin Multipart & Cache/Transport Fixes

**Plan ID**: `audit-plan-5-client-hardening`
**Wave**: 3 (Depends on `audit-plan-0-deps-foundation`, `audit-plan-2-s3-core-hardening`; runs in parallel with `audit-plan-4-server-hardening`)
**Status**: In Progress
**Design Reference**: `design-docs/specs/design-soko-client.md#layer-2-soko-client-async-sdk`, `design-docs/specs/command.md#soko-client-client-cli`
**Created**: 2026-12-03
**Last Updated**: 2026-12-03

---

## Intent and Repository Context

Fix all audited async SDK and CLI defects in `crates/soko-client/`:
1. Transport timeouts (`connect_timeout` 10s, `request_timeout` 60s), case-insensitive `https://`, non-retry of TLS cert errors, `(bucket, key)` `HEAD 404` classification, capped error-body reads, and response draining for clean Keep-Alive/H2 reuse.
2. `get_object_stream_with_options` (`GetObjectStreamOptions`) on `SokoClient` + `ReadOnlyClient` and multi-page `list_objects_v2_page` (`ListObjectsV2Input` -> `ListObjectsV2Result`).
3. Bounded unknown-length streaming multipart upload (`upload_reader` / `soko-client put -`, `DESIGN-004`) separated cleanly from known-size `upload_file` scaling, with upfront option validation (`multipart_threshold <= stream_part_size <= 5 GiB`, `concurrency >= 1`), `83,886,080,000`-byte (`78.125 GiB`) default multipart ceiling, exact-cap 1-byte probe preventing illegal part `10_001`, clean `AbortMultipartUpload`, and HTTP `200` embedded `<Error>` detection/retry.
4. `download_file` lazy chunk streaming + worker cancellation + strong ETag validation, `AsyncObjectReader` error cancellation, `CachedClient` capability guardrail + strict `200` + length-prefixed `auth_scope` key + atomic temp cleanup, `bench-read` fixes, and CLI `ls`/`cat --range`/`put -`/`AWS_SESSION_TOKEN=""`/`RUST_LOG`/exit code `1` vs `2` fixes.

### Non-Goals
- Do **not** modify `Cargo.toml`, `Cargo.lock`, or `crates/soko-client/Cargo.toml` (all manifests are read-only after Plan 0).
- Do **not** touch `crates/soko-s3-core/`, `crates/soko-storage/`, `crates/soko-server/`, `verification/*.lean`, `design-docs/`, or `README.md`.
- Do **not** break backwards-compatible signatures (`get_object_stream`, `list_objects_v2`, `upload_file`).

---

## Ownership & Worker Hygiene

- **Exclusive `writePaths`**:
  - `crates/soko-client/src/bench.rs`
  - `crates/soko-client/src/cache.rs`
  - `crates/soko-client/src/cli.rs`
  - `crates/soko-client/src/client.rs`
  - `crates/soko-client/src/download.rs`
  - `crates/soko-client/src/lib.rs`
  - `crates/soko-client/src/main.rs`
  - `crates/soko-client/src/reader.rs`
  - `crates/soko-client/src/transport.rs`
  - `crates/soko-client/src/upload.rs`
  - `crates/soko-client/tests/audit_client_regressions.rs`
  - `impl-plans/active/audit-plan-5-client-hardening.md`
- **`sharedPaths`**: `[]`
- **`artifactRoots`**: `[]`
- Re-read each owned file before editing; run Cargo with `--locked` and external `CARGO_TARGET_DIR`/`CARGO_BUILD_BUILD_DIR`/`RUSTC_WRAPPER=`; keep every `.rs` file strictly `< 1000` lines; update only this plan's progress log.

---

## Target Files and Exact Contracts

### 1. Transport Timeouts, TLS Classification & Response Draining (`transport.rs`, `client.rs`)
- `crates/soko-client/src/transport.rs`:
  - `HttpOrHttpsConnector::call`: check `uri.scheme_str().is_some_and(|s| s.eq_ignore_ascii_case("https"))`.
  - Support finite default timeouts on `HyperTransport` / `SokoClientBuilder`: `connect_timeout` (default `10s`, wrapping TCP connect + TLS handshake) and `request_timeout` (default `60s`, wrapping send/header wait), configurable via `.connect_timeout(Duration)` and `.request_timeout(Duration)` on `SokoClientBuilder`.
  - Distinguish non-transient TLS certificate/handshake validation errors from transient network errors so `SokoClient::request` does NOT retry certificate verification failures.
- `crates/soko-client/src/client.rs`:
  - `SokoClientBuilder::build` (`client.rs:108-120`): validate `self.endpoint` via `EndpointConfig::validate()` (from Plan 2) or equivalent scheme/authority check — accept `http`/`https` case-insensitively (`eq_ignore_ascii_case`) and reject endpoint URIs containing userinfo (authority containing `'@'`, e.g., `http://user:pass@host`) with `ClientError::InvalidUri`.
  - `SokoClient::request`: pass `(bucket, key)` context into `parse_head_error` so `HEAD 404` accurately classifies `NoSuchKey`/`NoSuchBucket` and populates `S3Error.resource`.
  - Cap error response body reads (e.g., `<= 1 MiB`) and retry transient mid-error-body transport errors within `max_retries`.
  - Drain response bodies cleanly on `put_object`, `delete_object`, `head_object`, `head_bucket`, `create_bucket`, `delete_bucket`, `abort_multipart_upload` so HTTP/1.1 Keep-Alive connections reuse cleanly and HTTP/2 avoids `RST_STREAM`.

### 2. Streaming Options & Multi-Page `ListObjectsV2` (`client.rs`, `lib.rs`)
- Export exact additive APIs:
```rust
#[derive(Debug, Clone, Default)]
pub struct GetObjectStreamOptions {
    pub range: Option<RangeSpec>,
    pub if_match: Option<String>,
    pub if_none_match: Option<String>,
}

#[derive(Debug, Clone, Default)]
pub struct ListObjectsV2Input {
    pub prefix: Option<String>,
    pub delimiter: Option<String>,
    pub max_keys: Option<u32>,
    pub continuation_token: Option<String>,
    pub start_after: Option<String>,
}
```
- Add `get_object_stream_with_options(&self, bucket, key, options: &GetObjectStreamOptions) -> Result<(HttpResponseHead, TransportResponse), ClientError>` on BOTH `SokoClient` and `ReadOnlyClient` (keeping `get_object_stream` calling it with defaults).
- Add `list_objects_v2_page(&self, bucket: &BucketName, input: &ListObjectsV2Input) -> Result<ListObjectsV2Result, ClientError>` (preserving `list_objects_v2` for backwards compatibility).

### 3. Download, Reader & `CachedClient` Hardening (`download.rs`, `reader.rs`, `cache.rs`)
- `crates/soko-client/src/download.rs`:
  - Small-object single-stream path (`size <= parallel_threshold`): validate `status == 200`, unambiguous strong `ETag` (rejecting duplicate `ETag` headers), and exact received byte count.
  - Large-object parallel path (`size > parallel_threshold`): generate chunk intervals lazily (bounded by `concurrency`, never eagerly allocating `Vec<Chunk>` for multi-TB objects).
  - On `412`, validator mismatch, or mid-body error: abort and join/drain all in-flight chunk worker tasks before discarding the staging file and retrying. Disarm `StagingCleanup` upon successful atomic rename so the published file is never unlinked.
- `crates/soko-client/src/reader.rs`:
  - `read_ranges_batch`: abort and drain all in-flight span worker tasks on first error.
- `crates/soko-client/src/cache.rs`:
  - **Preserve** `CachedClient::new(inner, cache_dir, auth_scope_id: String)` with its exact 3-argument signature for compatibility with existing tests (do NOT change its signature).
  - Check `S3Op::GetObject` capability guardrail BEFORE any local cache disk read.
  - Build cache key as SHA-256 over length-prefixed `(endpoint, credentials_tag_and_identity, auth_scope_id, bucket, key, range)` where `credentials_tag_and_identity` incorporates the inner client's credentials state (`0` = anonymous vs `1` + `access_key_id` + optional `session_token`) alongside length-prefixed `auth_scope_id`, so anonymous mode can never collide with a literal `"anonymous"` key ID or delimiter collisions.
  - Validate `status == 200` (and `Content-Length` if present) on non-ranged responses before caching (never caching `204`/`206` as a full object).
  - Persist metadata and payload via atomic sibling temp-file + `sync_all` + rename, always cleaning up temp files on write or rename failure.

### 4. Known-Size `upload_file` vs Bounded Unknown-Length `upload_reader` (`upload.rs`, `DESIGN-004`)
- Upfront `PutObject` / `MultipartUpload` capability guardrail check before opening files or reading streams.
- **Known-size file (`upload_file`)**: preserve `file_size <= multipart_threshold` single `PutObject` and `part_size = max(configured_part_size, 5 MiB, ceil(file_size / 10_000))` scaling.
- **Unknown-length stream (`upload_reader` & test-injectable cap helper)**:
```rust
pub const MAX_MULTIPART_PARTS: usize = 10_000;
pub const MIN_MULTIPART_PART_SIZE: u64 = 5 * 1024 * 1024;
pub const MAX_MULTIPART_PART_SIZE: u64 = 5 * 1024 * 1024 * 1024;

impl SokoClient {
    pub async fn upload_reader<R: tokio::io::AsyncRead + Unpin>(
        &self,
        reader: R,
        bucket: &BucketName,
        key: &ObjectKey,
        options: &UploadOptions,
    ) -> Result<(), ClientError>

    pub async fn upload_reader_with_limits<R: tokio::io::AsyncRead + Unpin>(
        &self,
        reader: R,
        bucket: &BucketName,
        key: &ObjectKey,
        options: &UploadOptions,
        min_part_size: u64,
        max_parts: usize,
    ) -> Result<(), ClientError>
}
```
  - **Upfront Validation (Before Reading Any Stream Bytes)**: compute `stream_part_size = options.part_size.max(min_part_size)`; reject immediately with `ClientError::InvalidInput` if `stream_part_size == 0 || stream_part_size > MAX_MULTIPART_PART_SIZE || options.concurrency == 0 || options.multipart_threshold > stream_part_size || max_parts == 0` (so e.g. `multipart_threshold = 1 GiB` with `part_size = 8 MiB` fails immediately before reading a single byte!).
  - **Exact State Machine & Peak Memory (`<= concurrency * stream_part_size + 1` bytes)**:
    1. Read incrementally up to `multipart_threshold + 1` bytes: if EOF occurs at `<= multipart_threshold`, issue single `PutObject`.
    2. Once byte `multipart_threshold + 1` arrives, initiate `CreateMultipartUpload`, continue filling that initial buffer up to `stream_part_size` for part `1`, and stream parts `1..=max_parts` in fixed `stream_part_size` chunks (final part may be short `1..stream_part_size`).
    3. **Exact-Cap vs Excess-Byte Probe**: After filling full part `max_parts`, probe the reader for `1` additional byte BEFORE completing:
       - If EOF is reached immediately -> complete via `CompleteMultipartUpload` with `max_parts` parts (default `10_000 * 8 MiB = 83,886,080,000` bytes = `78.125 GiB`).
       - If any excess byte exists -> **never** issue part `max_parts + 1`; cancel/drain in-flight part tasks, call `AbortMultipartUpload` (draining its response), and return an explicit runtime/upload error (CLI exit code `1`) rather than silently truncating.
    4. On any mid-stream read error after initiating multipart upload -> cancel/drain in-flight tasks, call `AbortMultipartUpload` (draining its response), and return error (CLI exit code `1`).
  - **HTTP `200` Embedded `<Error>` on `CompleteMultipartUpload`**: in BOTH `upload_file` and `upload_reader`, parse `CompleteMultipartUpload` XML using `soko_s3_core::xml::parse_complete_multipart_result_or_error_xml`; retry retryable embedded errors (per `classify_retry`) within `max_retries` before issuing `AbortMultipartUpload`.

### 5. Bench & CLI Contracts (`bench.rs`, `cli.rs`, `main.rs`)
- `bench.rs`: enforce `If-Match: <etag>` and length/ETag validation on `0`-byte sequential benchmarks; reject combining `BenchProfile::Tail` with `range.is_some()` in SDK (`ClientError::InvalidInput`) as well as CLI.
- `main.rs` / `cli.rs`:
  - Initialize `tracing_subscriber::fmt().with_writer(std::io::stderr)` honoring `RUST_LOG` (default `info`) without polluting `stdout`.
  - Treat empty `AWS_SESSION_TOKEN=""` as unset (`None`).
  - `soko-client ls [s3-uri]`: honor `--bucket <name>` when `[s3-uri]` is omitted or bare; paginate through ALL `ListObjectsV2` pages via `list_objects_v2_page` until `!page.is_truncated`.
  - `soko-client cat <s3-uri>`: when `--range` is given, validate `206 Partial Content` and `Content-Range` before writing any bytes to `stdout` (never silently dumping `200` full object); on mid-transfer stream or `stdout` error after emitting bytes, log object key and exact failed byte interval on `stderr` and exit `1`.
  - `soko-client put - <s3-uri>`: stream stdin via `upload_reader` (no unbounded `read_to_end` in RAM; exit `2` on invalid options, exit `1` on overflow/read failure).
  - Exit-code mapping (`status_code`): malformed server XML/ETag/protocol responses MUST map to exit code `1` (reserve exit code `2` strictly for invalid CLI args, config, URI, or byte-range syntax).

---

## Required Test Cases (`crates/soko-client/tests/audit_client_regressions.rs`)

- **Nondefault-threshold validation & pre-multipart bounding (`DESIGN-004`)**: `multipart_threshold = 1 GiB, part_size = 8 MiB, concurrency = 1` -> `Err(ClientError::InvalidInput)` before reading any byte from reader (reader bytes read == `0`); valid nondefault `multipart_threshold < stream_part_size` -> transitions cleanly to multipart without reading beyond `multipart_threshold + 1` before `CreateMultipartUpload`.
- **Bounded unknown-length `upload_reader_with_limits` (reduced `max_parts = 3`, `min_part_size = 64`)**:
  - `<= threshold` -> single `PutObject`.
  - `> threshold` with final short part -> multipart upload completes with exact bytes.
  - Exact-cap EOF (`3 * 64 = 192` bytes) -> completes cleanly with exact bytes.
  - Excess-byte overflow (`193` bytes) -> zero part `4` requests issued, `AbortMultipartUpload` invoked, returns error, no truncated object committed.
  - Mid-stream reader I/O failure -> `AbortMultipartUpload` invoked, returns error.
  - HTTP `200` `CompleteMultipartUpload` returning `<Error><Code>InternalError</Code>...</Error>` -> retried per `max_retries` and aborted on exhaustion.
- **SDK & Cache**: `get_object_stream_with_options` on `SokoClient` & `ReadOnlyClient` sends `Range`/`If-Match`/`If-None-Match`; `list_objects_v2_page` paginates across 2+ pages; `CachedClient` rejects read when capability lacks `READ`, separates anonymous from `"anonymous"` access key, refuses to cache `206`/`204` on non-ranged GET, cleans up temp files on rename error.
- **Transport & CLI**: `SokoClientBuilder::build` rejects `http://user:pass@127.0.0.1:9000` with `ClientError::InvalidUri` and accepts `HTTPS://127.0.0.1:9000`; `HEAD 404` classifies `NoSuchKey`/`NoSuchBucket` with populated `resource`; TLS cert failure is NOT retried; `connect_timeout` / `request_timeout` fires cleanly; `AWS_SESSION_TOKEN=""` omitted from signing; `cat --range` receiving `200` fails without dumping body to stdout; malformed server XML exits `1` (not `2`); `bench-read` `Tail` + `range` rejected in SDK; `0`-byte sequential bench enforces `If-Match`.

---

## Verification Commands

```bash
CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-audit-plan-5 CARGO_BUILD_BUILD_DIR=/tmp/soko-audit-plan-5 RUSTC_WRAPPER= NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run --locked -p soko-client
CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-audit-plan-5 CARGO_BUILD_BUILD_DIR=/tmp/soko-audit-plan-5 RUSTC_WRAPPER= cargo clippy --locked -p soko-client --all-targets -- -D warnings
CARGO_TERM_QUIET=true mise exec -- rustfmt --edition 2024 --check crates/soko-client/src/*.rs crates/soko-client/tests/audit_client_regressions.rs
```

---

## Completion Criteria

- [x] Transport timeouts, case-insensitive HTTPS, non-retry TLS cert errors, `HEAD 404` classification, and response draining implemented
- [x] `get_object_stream_with_options` and `list_objects_v2_page` implemented
- [x] Bounded `upload_reader` / `put -` with upfront `multipart_threshold <= stream_part_size` validation, exact-cap probe, abort before illegal part `10_001`, and HTTP `200` embedded `<Error>` handling implemented
- [x] `download_file`, `AsyncObjectReader`, `CachedClient`, `bench-read`, and CLI (`ls`, `cat --range`, `put -`, `AWS_SESSION_TOKEN=""`, `RUST_LOG`, exit `1` vs `2`) fixes implemented
- [x] `cargo nextest run --locked -p soko-client` passes (`0` failed, `0` skipped)
- [x] `cargo clippy --locked -p soko-client --all-targets -- -D warnings` exits `0`
- [x] Every file under `crates/soko-client/` is strictly `< 1000` lines and passes `rustfmt --edition 2024 --check`

## Progress Log

### Session: 2026-12-03
- **Status**: Planned (ready for Wave 3 execution after Plans 0, 2).

### Session: 2026-12-03 — implementation in progress
- Added transport timeouts, endpoint and HEAD error validation, stream options and listing pagination APIs, bounded reader upload and completion retry, cache and download safeguards, reader cancellation, and CLI hardening.
- Added focused client regressions; the full suite passed 42 tests with zero skipped before a subsequent abort-draining edit. Clippy passed after that edit. Final-source tests and the remaining specified regression matrix are pending.
- Earlier nextest fixture failures were corrected by supplying required XML fields. See plan-local evidence logs.

### Session: 2026-12-03 — client hardening verification
- Added regression coverage for bounded uploads, aborts and embedded completion errors, TLS certificate non-retry, connection/request timeouts, HEAD resources, listing/stream options, cache identity and cleanup, CLI errors, and empty-object benchmark validation. The TLS regression exposed and verified repair of rustls errors wrapped inside `std::io::Error`.
- `cargo nextest run --locked -p soko-client` passed 57 tests with zero skipped; clippy and rustfmt passed. One preceding run encountered two deadline-sensitive CLI fixture failures and a subsequent exact rerun passed. Complete plan-local logs retain both outcomes.
- Review and remaining detailed behavior checks are pending; completion criteria remain unchecked until the implementation is independently assessed.

### Session: 2026-12-03 — review follow-up
- Retried downloads after body stream failures only after in-flight workers are aborted and joined; added a failed-body-then-success regression. Cat now tracks actual partial writes and reports object-relative failed intervals when response length is known; a truncated range regression checks the interval.
- Final source verification passed: 59 tests, zero skipped; clippy and rustfmt exited zero; all client Rust files are below 1000 lines. Formal independent review remains pending.

### Session: 2026-12-03 — final implementation verification
- Added the exact 1 GiB threshold / 8 MiB part pre-read rejection regression and a two-page CLI listing regression with `--bucket` and no URI.
- Final-source checks passed: 61/61 client tests with zero skipped; clippy with `-D warnings`; rustfmt on all client source and test files; every client Rust file is under 1000 lines (largest: `audit_client_regressions.rs`, 997 lines). Independent review remains pending.

### Session: 2026-12-03 — test integrity repairs
- TEST-INTEGRITY-PLAN5-001: hold accepted connections until timeout responses and assert bounded, distinct connect and request timeout behavior.
- TEST-INTEGRITY-PLAN5-002: use nonuniform payloads, reassemble parts by part number and assert exact bytes plus create, completion and abort outcomes at exact and overflow limits.
- TEST-INTEGRITY-PLAN5-003: assert the 90-byte threshold-boundary upload creates, completes and publishes exactly two ordered parts after reading only threshold plus one before initiation.
- Final-source verification passed 61 tests with zero skipped, clippy and rustfmt exited zero, and all client Rust files are below 1000 lines. Independent re-review remains pending.

### Session: 2026-12-03 — timeout finding follow-up
- Tightened the TLS connect-timeout test to explicitly reject a request-timeout error. Final-source nextest passed 61/61 with zero skipped; clippy, rustfmt and the strict line limit check exited zero. Independent re-review remains pending.

### Session: 2026-12-03 — adversarial review repairs
- ADV-PLAN5-001: validate unique Content-Range and optional unique Content-Length against the requested 206 range before stdout, accept case-insensitive bytes and HTTP whitespace, bound the streamed body, and reject short or excess data with object-relative diagnostics. Regression cases cover duplicate, mismatched and whitespace headers and short/excess chunked bodies.
- ADV-PLAN5-002: duplicate stdin via safe Unix descriptor APIs, supporting socketpair input; an end-to-end socketpair upload test half-closes input and bounds server waits.
- Final-source verification passed 63 client tests with zero skipped; clippy, rustfmt and the strict line-count gate exited zero. Independent re-review remains pending.

### Session: 2026-12-03 — range diagnostic test follow-up
- Strengthened short and overlong chunked response regressions to assert object-relative intervals 7–8 and 9–9, and added malformed Content-Length coverage. Final-source nextest passed 63/63 with zero skipped; clippy, rustfmt and the strict line limit check exited zero. Independent re-review remains pending.

### Session: 2026-12-03 — macOS socket test repair
- ADV-PLAN5-003: restored blocking mode on the accepted socket before setting its read timeout, avoiding inherited nonblocking behavior. The socketpair regression passed 10/10 focused runs; final-source nextest passed 63/63 with zero skipped, and clippy, rustfmt and the strict line-count gate exited zero. Independent re-review remains pending.
