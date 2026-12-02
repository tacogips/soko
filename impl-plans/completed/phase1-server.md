# Phase 1 `soko-server` HTTP Server & CLI Implementation Plan

**Plan ID**: `phase1-server`
**Status**: Completed
**Design Reference**: `design-docs/specs/architecture.md#server-architecture-soko`, `design-docs/specs/command.md#soko-server-cli`
**Created**: 2026-12-02
**Last Updated**: 2026-12-02

---

## Design Document Reference

**Sources**: `design-docs/specs/architecture.md`, `design-docs/specs/command.md`, `design-docs/specs/design-storage-engine.md`

### Intent & Context
Implement the Hyper/Tokio HTTP/1.1 Keep-Alive S3 server and `soko` CLI binary (`crates/soko-server`) on top of `soko-s3-core` and `soko-storage`. Runs in Wave 3 in parallel with `phase1-client`; must not depend on `soko-client`.

### Scope
**Included**:
- Server configuration (`--config` TOML with `[[keys]]`, env bootstrap key, CLI > env > config > default precedence, fail-closed zero-key mode, `--domain` virtual-host domains, Phase-1 exit code `2` on `--packed-threshold > 0` or `--tls-cert`/`--tls-key`).
- All Phase 1 S3 HTTP operations: `ListBuckets`, `HeadBucket`, `CreateBucket`, `DeleteBucket`, `ListObjectsV2`, `DeleteObjects`, `GetObject` (full & single-range `206`/`416`, `If-Range` per `DESIGN-004`), `HeadObject`, `PutObject` (`ExactSha256` / `StreamingSigV4` / `UnsignedPayload`), `DeleteObject`, `CopyObject` (dual-bucket `authorize_copy`), `CreateMultipartUpload`, `UploadPart`, `CompleteMultipartUpload`, `AbortMultipartUpload`.
- HTTP/1.1 Keep-Alive, worker/disk thread pool isolation (`spawn_blocking` / dedicated blocking pool), single-block `Bytes` fast path + bounded streaming `pread` reads, zero-wire-body `HEAD` responses (`DESIGN-005`), standard XML `<Error>` for non-`HEAD` errors with `x-amz-request-id`.
- `soko` CLI binary: `serve`, `bucket create|list|delete`, `key generate [--caps] [--buckets]`, `gc`, `verify`, `compact` (Phase-1 exit code `2`).
- Server HTTP & CLI tests (using Hyper client directly, no `soko-client` dependency).

**Excluded (Non-Goals)**:
- Zero-copy `sendfile` (`--zero-copy auto` selects portable `pread` in Phase 1).
- Built-in `rustls` TLS (exit code `2` if `--tls-cert`/`--tls-key` supplied).
- Packed Object Storage (`--packed-threshold > 0` and `soko compact` exit code `2`).
- Derivative/thumbnail worker or `io_uring`.

---

## Modules & Pinned Contracts

Keep every `.rs` file under 1000 lines; follow `.claude/skills/rust-coding-standards/SKILL.md`.

### 1. `crates/soko-server/src/config.rs`
```rust
#[derive(Debug, Clone)]
pub struct ServerConfig {
    pub listen: SocketAddr,
    pub data_dir: PathBuf,
    pub region: String,
    pub virtual_host_domains: Vec<String>,
    pub public_read: bool,
    pub allow_unsigned_payload: bool,
    pub sync_mode: SyncMode,
    pub inline_read_threshold: u64,
    pub cold_write_threshold: u64,
    pub packed_threshold: u64,
    pub fd_cache_size: usize,
    pub worker_threads: usize,
    pub disk_io_threads: usize,
    pub keys: HashMap<String, KeyEntry>,
}
```
- TOML config schema (`command.md:51-66`): top-level server fields + `[[keys]]` entries (`access_key_id`, `secret_access_key`, `caps`, optional `buckets` where omitted or `["*"]` -> `BucketScope::All`).
- Env bootstrap key: `SOKO_ACCESS_KEY_ID` + `SOKO_SECRET_ACCESS_KEY` (fallback `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY`) registered with all capabilities (`read,write,delete,list,admin`) and `BucketScope::All`.
- Validation errors (exit code `2`): `--packed-threshold > 0`, `--tls-cert` / `--tls-key` provided, invalid TOML, invalid capability name.

### 2. `crates/soko-server/src/response.rs`
- `type BoxBody = http_body_util::combinators::BoxBody<Bytes, std::io::Error>;`
- `error_response(method: &http::Method, err: &S3Error, req_id: &str) -> http::Response<BoxBody>`:
  - **DESIGN-005 invariant**: When `method == http::Method::HEAD`, ALWAYS return **zero wire body bytes** (`Empty::new()`) with the error status code and `x-amz-request-id` (never emit XML body bytes on `HEAD`).
  - For all non-`HEAD` methods, emit `encode_error_xml` with `Content-Type: application/xml`, `Content-Length`, and `x-amz-request-id`.
- Helpers for `200`/`206`/`304`/`412`/`416`/`204` headers (`ETag`, `Last-Modified` IMF-fixdate, `Accept-Ranges: bytes`, `Content-Range`, `Content-Length`, `Content-Type`, `x-amz-meta-*`, `x-amz-request-id`).

### 3. `crates/soko-server/src/ops_bucket.rs`
- `handle_list_buckets`: requires `S3Op::ListBuckets` (`can_list`), filters `StorageEngine::list_buckets` by `BucketScope::AllowList` when scoped, emits `encode_list_buckets_xml`.
- `handle_head_bucket`: checks `authorize_server(public_read, ...)` with `S3Op::HeadBucket`; returns `200` (empty body) or `404` (empty body — `DESIGN-005`).
- `handle_create_bucket` / `handle_delete_bucket`: requires `can_admin` + bucket scope; maps `BucketAlreadyExists -> 409`, `BucketNotEmpty -> 409`, `NoSuchBucket -> 404`.
- `handle_list_objects_v2`: requires `can_list` + bucket scope; delegates to `StorageEngine::list_objects_v2` and emits `encode_list_objects_v2_xml`.
- `handle_delete_objects`: requires `can_delete` + bucket scope; verifies `PayloadHashMode` (`ExactSha256` digest or `StreamingSigV4Verifier`, rejecting `UnsignedPayload` unless `--allow-unsigned-payload` is true) and optional `Content-MD5` against the raw request body BEFORE XML parsing/execution; parses XML body (max 1000 keys, `400 MalformedXML` above 1000), deletes each key, emits `encode_delete_objects_result_xml`.

### 4. `crates/soko-server/src/ops_object.rs`
- `handle_get_object` & `handle_head_object`:
  - Acquires `PinnedObject` via `StorageEngine::get_pinned` (pin-at-lookup before FD open).
  - Evaluates RFC 9110 conditionals (`eval_conditional`) against the single `PinnedObject` snapshot (`304` or `412` with zero body on `304`/`HEAD`).
  - For `GET` with `Range`: evaluates `If-Range` first via `eval_if_range(..., date_is_strong = false)` (**DESIGN-004**: strong ETag match applies `Range`; HTTP-date falls back to `200` full object). Parses & resolves single range (`RangeHeaderParse::IgnoreMalformedOrUnit | IgnoreMultiRange -> 200`; `UnsatisfiableSyntax` or `resolve_range == None -> 416` with `Content-Range: bytes */<size>`; `Some(r) -> 206`).
  - Dispatches read via `choose_read_dispatch`: `Empty -> 0 bytes`, `SingleBlock -> single Bytes frame via blocking pool`, `Streamed -> bounded chunk stream holding PinnedObject lease until stream completion/drop`.
  - If blob missing on disk (`CorruptedObject`), returns `500 InternalError` (never `404`).
- `handle_put_object`:
  - Streams request body through `StagedBlobWriter`, enforcing `PayloadHashMode` (`ExactSha256` digest match, `StreamingSigV4Verifier` chunk signature chain, or `UnsignedPayload` only when `--allow-unsigned-payload` is true) and optional `Content-MD5` check before publication.
  - Under serialized publication lock, rechecks conditional write preconditions (`If-Match`, `If-None-Match`, `If-Unmodified-Since`) via `eval_conditional` and publishes `ObjectMeta`.
- `handle_delete_object`: checks `can_delete` + bucket scope; conditional recheck under publication lock; idempotent `204 No Content` on missing key unless `If-Match` fails (`412`).
- `handle_copy_object`: enforces dual-bucket `authorize_copy` (`src` `READ` or `src_public_read`, AND authenticated `dst` `WRITE` + `dst` bucket scope); supports `x-amz-metadata-directive` (`COPY | REPLACE`) and copy-source conditionals; emits `encode_copy_object_result_xml`.

### 5. `crates/soko-server/src/ops_multipart.rs`
- `handle_create_multipart`: requires `can_write` + bucket scope; calls `StorageEngine::create_multipart_upload(bucket, key, ...)` and returns `encode_create_multipart_xml`.
- `handle_upload_part`: requires `can_write` + bucket scope; validates `partNumber` (`1..=10000`), verifies `PayloadHashMode` (`ExactSha256` digest or `StreamingSigV4Verifier`, rejecting `UnsignedPayload` unless `--allow-unsigned-payload` is true) and optional `Content-MD5` before committing, passes routed `(bucket, key, upload_id)` to `StorageEngine::upload_part` / `upload_part_reader` (mapping ownership mismatch `NoSuchUpload -> 404`), returns `200` with `ETag`.
- `handle_complete_multipart`: requires `can_write` + bucket scope; verifies `PayloadHashMode` (`ExactSha256` or `StreamingSigV4Verifier`, rejecting `UnsignedPayload` unless `--allow-unsigned-payload` is true) against the raw request body BEFORE XML parsing/execution; parses `parse_complete_multipart_request_xml`, passes routed `(bucket, key, upload_id)` to `StorageEngine::complete_multipart_upload` (mapping ownership mismatch `NoSuchUpload -> 404`), emits `encode_complete_multipart_result_xml`.
- `handle_abort_multipart`: requires `can_write` + bucket scope (per `AuthCapability.lean`, `S3Op::MultipartUpload` maps to `can_write`); passes routed `(bucket, key, upload_id)` to `StorageEngine::abort_multipart_upload` (mapping ownership mismatch `NoSuchUpload -> 404`), returns `204`.

### 6. `crates/soko-server/src/server.rs`
```rust
pub struct RunningServer { pub addr: SocketAddr, shutdown_tx: oneshot::Sender<()>, handle: JoinHandle<Result<(), anyhow::Error>> }
impl RunningServer { pub async fn shutdown(self) -> Result<(), anyhow::Error>; }

pub async fn start_server(config: ServerConfig, engine: Arc<StorageEngine>) -> Result<RunningServer, anyhow::Error>;
pub async fn start_server_with_clock(config: ServerConfig, engine: Arc<StorageEngine>, clock: Arc<dyn Fn() -> Timestamp + Send + Sync>) -> Result<RunningServer, anyhow::Error>;
```
- Binds `TcpListener` (supports `127.0.0.1:0` ephemeral port for tests), serves Hyper HTTP/1.1 with `.keep_alive(true)`, runs blocking storage I/O off Tokio network workers, and supports clean shutdown.
- Export `start_server_with_clock` as `pub` (default `start_server` uses system clock) so external integration tests in `crates/soko-server/tests/http_s3_api.rs` and Wave 4 `e2e_sdk.rs` can deterministically verify `DESIGN-003` presigned expiry (`T+1800`, `T+61`) and header skew (`±900s`).

### 7. `crates/soko-server/src/cli.rs`, `src/lib.rs`, `src/main.rs`
- `clap` subcommands matching `design-docs/specs/command.md`:
  - `serve` (all flags from `command.md:28-47`, including `--config`, `--domain`, `--region`, `--packed-threshold`, `--zero-copy`, `--sync-mode`, `--public-read`, `--allow-unsigned-payload`, `--tls-cert`, `--tls-key`).
  - `bucket create <name> | list | delete <name>`.
  - `key generate [--caps <list>] [--buckets <list>]` (prints generated keys + `[[keys]]` TOML snippet).
  - `gc`, `verify`, `compact` (exits `2` explaining Phase 2 deferral).
- Map exit codes: `0` success, `1` runtime/lock error, `2` invalid CLI args / Phase-1 unsupported flags (`--packed-threshold > 0`, `--tls-cert`, `soko compact`).

---

## Pitfalls & What Not To Do

- Do NOT emit XML bytes in any `HEAD` error response (`DESIGN-005` — corrupts HTTP/1.1 Keep-Alive stream).
- Do NOT evaluate `If-Range` HTTP-date with `date_is_strong = true` (`DESIGN-004`).
- Do NOT allow unauthenticated mutations when `--public-read` is enabled (`AuthCapability.lean::publicRead_never_allows_nonRead`).
- Do NOT allow `UNSIGNED-PAYLOAD` on body-carrying plaintext requests (`PUT`, `UploadPart`, `DeleteObjects`, `CompleteMultipartUpload`, presigned `PUT`) unless `--allow-unsigned-payload` is set; ALWAYS allow `UNSIGNED-PAYLOAD` on bodyless requests (including presigned `GET`/`HEAD`).
- Do NOT release `PinnedObject` lease before the HTTP response body stream completes or drops.
- Do NOT add `soko-client` to `crates/soko-server/Cargo.toml` in Wave 3 (Wave 4 owns that).

---

## Test Cases & Verification

### Required Tests
- `crates/soko-server/tests/http_s3_api.rs` (Hyper HTTP/1.1 client against `start_server` on `127.0.0.1:0`):
  - `DESIGN-005`: Send authorized `HEAD /bucket/missing` (`404`) and `HEAD /missing-bucket` (`404`) followed by `GET` on the **same HTTP/1.1 Keep-Alive connection** -> `HEAD` responses have `0` wire body bytes and `x-amz-request-id`, subsequent `GET` parses cleanly, and `GET /bucket/missing` returns XML `<Error><Code>NoSuchKey</Code>...`.
  - `DESIGN-004`: `PUT` `"ABCD"`, read `Last-Modified` and `ETag`, immediately overwrite with `"WXYZ"` within the same second -> `GET` with `Range: bytes=2-3` and `If-Range: <Last-Modified>` returns `200` with `"WXYZ"`; `GET` with `Range: bytes=2-3` and `If-Range: <current ETag>` returns `206` with `"YZ"`.
  - `DESIGN-003`: Fixed-clock server tests: presigned `GET` (`X-Amz-Expires=3600`) succeeds at `T+1800`; presigned `GET` (`X-Amz-Expires=60`) returns `403` at `T+61`; header-auth fails at `T+901` (`403 RequestTimeTooSkewed`).
  - `Range GET` (`206`, `416`, malformed -> `200`, multi-range -> `200`), conditionals (`304`, `412`), `PutObject` exact SHA-256 mismatch -> `400`/`403` without publishing, `UNSIGNED-PAYLOAD` rejected on `PUT` by default and accepted with `--allow-unsigned-payload`.
  - `CopyObject` dual-bucket auth (private source denied to key without source `READ`; allowed when key has source `READ` + dest `WRITE` or source is `public_read`).
  - Cross-bucket & wrong-key multipart ownership isolation: a key scoped to `bucket-a` calling `UploadPart`, `CompleteMultipartUpload`, or `AbortMultipartUpload` against `/bucket-a/any?uploadId=<upload-in-bucket-b>` (or a wrong key in the same bucket) receives `404 NoSuchUpload` and leaves `bucket-b`'s upload intact.
  - Payload digest enforcement on `UploadPart`, `DeleteObjects`, and `CompleteMultipartUpload`: mismatched `ExactSha256` or `Content-MD5` is rejected without executing/committing; `UNSIGNED-PAYLOAD` is rejected unless `--allow-unsigned-payload`.
  - `ListBuckets` filtered by `BucketScope::AllowList`, `ListObjectsV2`, `DeleteObjects`, full Multipart Upload lifecycle, fail-closed zero-key startup.
- `crates/soko-server/tests/server_cli.rs`:
  - `soko key generate --caps read,write --buckets photos` exits `0` and prints valid TOML snippet.
  - `soko bucket create/list/delete`, `soko gc`, `soko verify` exit `0`.
  - `soko compact`, `soko serve --packed-threshold 1024`, `soko serve --tls-cert a --tls-key b` each exit `2`.

### Verification Commands
All Cargo/`mise` commands for this plan MUST set:
`CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-server" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-server/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-server"`

1. `CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-server" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-server/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-server" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p soko-server` -> exits `0`, all HTTP & CLI tests pass.
2. `CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-server" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-server/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-server" mise exec -- cargo clippy -p soko-server --all-targets -- -D warnings` -> exits `0` with zero warnings.
3. `CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-server" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-server/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-server" mise exec -- cargo fmt -p soko-server -- --check` -> exits `0`.

## Amendment 2026-12-02 (blocked-wave-scope-or-contract, round 1)

- **Blocker addressed**: Authorized isolated generated build and sccache output locations for Wave 3 parallel execution without clashing with sibling `phase1-client` or `target/riela-runs`.
- **Decision**: Authorized per-plan `artifactRoots` (and matching `writePaths`) at `target/plans/phase1-server` and `.mise/cache/sccache-plans/phase1-server`, and pinned `CARGO_TARGET_DIR`, `CARGO_BUILD_BUILD_DIR`, and `SCCACHE_DIR` on all verification commands.

## Amendment 2026-12-02 (blocked-wave-scope-or-contract, round 2)

- **Cross-wave contract alignment with `phase1-s3-core` round 2**:
  - Consume fallible data/protocol XML encoders (`encode_list_buckets_xml`, `encode_list_objects_v2_xml`, `encode_delete_objects_result_xml`, `encode_copy_object_result_xml`, `encode_create_multipart_xml`, `encode_complete_multipart_result_xml` returning `Result<String, CoreError>`, mapping any unexpected error to `500 InternalError`) while keeping `encode_error_xml(&S3Error) -> String` infallible; XML-1.0-illegal object keys and `ListObjectsV2` query values are rejected at routing (`400 InvalidRequest`).
  - Consume `ResolvedRange::length() -> Option<u64>` without `.unwrap()` (mapping an unexpected `None` defensively to `500 InternalError`).

---

## Module Status

| Module | File Path | Status | Tests |
|--------|-----------|--------|-------|
| Server config & keys | `crates/soko-server/src/config.rs` | IMPLEMENTED | `http_s3_api.rs`, `server_cli.rs` |
| Response & error wire | `crates/soko-server/src/response.rs` | IMPLEMENTED | `http_s3_api.rs` |
| Payload verification helper | `crates/soko-server/src/payload.rs` | IMPLEMENTED | unit tests |
| Bucket & batch ops | `crates/soko-server/src/ops_bucket.rs` | IMPLEMENTED | `http_s3_api.rs` |
| Object ops | `crates/soko-server/src/ops_object.rs` | IMPLEMENTED | `http_s3_api.rs` |
| Multipart ops | `crates/soko-server/src/ops_multipart.rs` | IMPLEMENTED | `http_s3_api.rs` |
| Hyper HTTP/1.1 server | `crates/soko-server/src/server.rs` | IMPLEMENTED | `http_s3_api.rs` |
| Server CLI | `crates/soko-server/src/cli.rs` | IMPLEMENTED | `server_cli.rs` |
| Facade & entry | `crates/soko-server/src/lib.rs`, `crates/soko-server/src/main.rs` | IMPLEMENTED | `server_cli.rs` |

---

## Completion Criteria
- [x] All modules implemented under 1000 lines each.
- [x] All Phase 1 S3 endpoints, auth rules, `DESIGN-003`, `DESIGN-004`, `DESIGN-005`, and `soko` CLI subcommands tested and passing.
- [x] `cargo nextest run -p soko-server` and `cargo clippy -p soko-server --all-targets -- -D warnings` pass.
- [x] Progress log updated.

---

## Progress Log

### Session: 2026-12-02
**Tasks Completed**: Plan created
**Tasks In Progress**: None
**Blockers**: None
**Notes**: Ready for Wave 3 parallel execution alongside `phase1-client`.

### Session: 2026-12-02 (implementation)
**Tasks In Progress**: Added configuration parsing and bootstrap-key helper, error response framing, and incremental payload verification with focused unit tests. These components are not yet connected to an HTTP server.
**Remaining**: Server and operation handlers, CLI, HTTP and CLI integration tests, and final package verification.

### Session: 2026-12-02 (server implementation)
**Tasks In Progress**: Implemented the HTTP/1.1 listener and fixed-clock authentication, bucket/object/multipart handlers, streaming and digest verification, and server CLI. Added HTTP/CLI integration tests for keep-alive HEAD, same-second If-Range, presigned expiry, conditional/range handling, copy authorization, multipart isolation and digest failures, unsigned-body policy, listings, and CLI operations.
**Remaining**: Final source-matched package verification, completion of acceptance coverage, and independent review. Existing provisional test results were obtained while implementation was changing and are not final gates.

### Session: 2026-12-02 (implementation verification)
**Tasks Completed**: Added remaining HTTP bucket/object lifecycle and scoped copy tests, streaming SigV4 verification, and multipart cancellation regressions. Final package nextest passed 24 tests with no failures; package Clippy and formatting checks passed. Evidence: `tmp/phase1-core-read-optimized-mvp-20261202-1/phase1-server/final-v4-nextest.log`, `final-v4-clippy.log`, `final-v4-fmt.log`.
**Remaining**: Independent test-integrity, adversarial and integration review; later workflow steps own final acceptance and commit.

### Session: 2026-12-02 (test-integrity revisions)
**Findings addressed**: SERVER-TI-001 and SERVER-TI-002 strengthen multipart digest and ownership tests using a valid uploaded part, completable XML, separately scoped keys, exact S3 error codes, nonpublication, and successful abort. SERVER-TI-003 strengthens signed and unsigned DeleteObjects tests with parsed results and object-state checks. Existing tests were split into `crates/soko-server/tests/body_integrity.rs` to keep files under 1000 lines.
**Verification**: Package nextest passed 24/24 tests; package Clippy and formatting checks passed. Evidence: `tmp/phase1-core-read-optimized-mvp-20261202-1/phase1-server/ti-repair-nextest.log`, `ti-repair-clippy.log`, and `ti-repair-fmt.log`.
**Remaining**: Independent re-review of these revisions and later workflow finalization.

### Session: 2026-12-02 (adversarial revisions)
**Findings addressed**: SERVER-ADV-001 reuses the reader-pinned file descriptor for bounded streaming; SERVER-ADV-002 preserves multipart ownership errors when the reader closes early; SERVER-ADV-003 authorizes copy sources before reporting a missing private bucket while honoring global public read; SERVER-ADV-004 rejects malformed ETag conditions and preserves quoted commas, weak tags, and wildcard semantics. Regression tests cover one-permit streaming, delayed multi-frame multipart requests, missing copy sources, and conditional read/write/copy behavior.
**Verification**: Package nextest passed 29/29 tests; package Clippy and formatting checks passed. Evidence: `tmp/phase1-core-read-optimized-mvp-20261202-1/phase1-server/adv-repair-v2-nextest.log`, `adv-repair-v2-clippy.log`, and `adv-repair-v2-fmt.log`.
**Remaining**: Independent re-review of these revisions and later workflow finalization.

### Session: 2026-12-02 (adversarial verification follow-up)
**Test strengthened**: The multi-frame tampered-part noncommit regression now attempts completion with the actual transmitted bytes' MD5 ETag, so an incorrectly committed part cannot satisfy the test's failure assertion.
**Verification**: Final-source package nextest passed 29/29 tests; package Clippy and formatting checks passed. Evidence: `tmp/phase1-core-read-optimized-mvp-20261202-1/phase1-server/adv-repair-v3-nextest.log`, `adv-repair-v3-clippy.log`, and `adv-repair-v3-fmt.log`.
**Remaining**: Independent re-review of the adversarial revisions and later workflow finalization.

## Related Plans
- **Depends On**: `impl-plans/completed/phase1-s3-core.md`, `impl-plans/completed/phase1-storage.md`
- **Next**: `impl-plans/completed/phase1-e2e-integration.md`
