# soko-client Design

Detailed design of `soko-s3-core` (Sans I/O protocol core) and `soko-client` (async Rust SDK plus `soko` read+write and `soko-reader` strictly read-only CLI binaries), inspired by `shiguredo/s3-rs` and extended with first-class async read orchestration and GraphQL support.

## Overview

`shiguredo/s3-rs` provides a clean Sans I/O S3 protocol design with minimal dependencies, AWS Signature V4, presigning, path-style addressing, multipart upload, and a Tokio CLI example without forcing an async runtime in its core crate. `soko-client` adopts that Sans I/O boundary in `soko-s3-core` and differentiates itself by providing a supported, production async SDK (`soko-client`) and split CLI binaries (`soko` and `soko-reader`) focused on high-throughput, version-safe file reads and GraphQL object/bucket operations, plus a shared protocol core with `soko-server`.

### Comparison with `shiguredo/s3-rs`

| Aspect | `shiguredo/s3-rs` | `soko-s3-core` + `soko-client` |
|--------|-------------------|--------------------------------|
| Protocol Core | Sans I/O, minimal deps, SigV4, presigning, path-style, multipart | Same (`soko-s3-core`), shared with `soko-server`, plus Sans I/O GraphQL parser & read-only validator |
| Async SDK | Bring-your-own transport (Tokio example in repo) | First-class supported Tokio + Hyper SDK (`soko-client`) with pluggable `AsyncTransport` and typed/raw GraphQL APIs |
| Read Orchestration | Caller-managed `GetObject` / `Range` | ETag-pinned parallel ranged downloads, bounded range coalescing, session-pinned tail prefetch, atomic staged file writes |
| CLI | Example binary | Supported `soko` (read+write) and `soko-reader` (strictly read-only) operational & read-benchmark CLIs |

---

## Layer 1: `soko-s3-core` (Sans I/O)

### Responsibilities & Ownership Boundary

`soko-s3-core` has **zero async runtime dependencies** (`tokio`, `hyper`, and async executors are forbidden in `soko-s3-core/Cargo.toml`) and **never owns streaming I/O bodies**:
- **Core owns**:
  - Domain types & validation: `BucketName` (S3 DNS-compatible `3..=63` chars, rejecting invalid label boundaries `-.` and `.-`), `ObjectKey` (non-empty UTF-8 `<= 1024` bytes, XML 1.0 valid), `ByteRange`, `ResolvedRange`, `ETag` (opaque validator with RFC 9110 strong/weak comparison), `Timestamp` (ISO 8601 + all three RFC 9110 §5.6.7 HTTP-date formats: IMF-fixdate, RFC 850, `asctime()`), `Credentials` (including optional `session_token` for `X-Amz-Security-Token`), `EndpointConfig` (region, endpoint URL rejecting userinfo and validating IPv6/host authority, addressing mode `PathStyle | VirtualHost`), `Capabilities`, `BucketScope`, and `S3Op`.
  - AWS Signature V4 (both client signing and server verification): canonical request construction (lowercase hex hashes/signatures, empty query/segment handling without emitting `"="`), payload hash modes (`Sha256(bytes)`, `UnsignedPayload`, `StreamingAws4HmacSha256` with hard per-chunk memory cap `MAX_STREAMING_CHUNK_BYTES = 16 MiB`), header signing/verification, and presigned URL generation/verification using an explicit caller-supplied `Timestamp` (with Canonical Request `HashedPayload` always `"UNSIGNED-PAYLOAD"` per AWS S3 SigV4, rejecting duplicate `X-Amz-Algorithm`/query-auth params and mixed query+header auth).
  - Server-side pure protocol logic: path-style/virtual-host routing (IPv6-safe `Host` parsing, no percent-decoding of vhost bucket labels, post-decode `.`/`..` rejection on paths and `x-amz-copy-source`, strict rejection of unsupported/conflicting subresources and `UploadPartCopy`, duplicate control query param rejection, unsigned decimal integer validation without leading `+`), RFC 9110 `Range` parsing & resolution (overflowing `first` -> `416`, overflowing `last`/`suffix` clamping to `u64::MAX` / EOF per RFC 9110 §14.1.2 and `ByteRange.lean`), RFC 9110 conditional header parsers (`parse_etag_list`, `parse_if_range`) and evaluation (`If-Match`, `If-None-Match`, `If-Modified-Since`, `If-Unmodified-Since`, `If-Range`), and coarse capability authorization (`authorize_server` aligned with `AuthCapability.lean` including `ListBuckets`, `authorize_copy`, `check_client_guardrail`).
  - Runtime-neutral `HttpRequestHead { method, uri, headers }` and `HttpResponseHead { status, headers }` builders/parsers (`S3Protocol::parse_get_head` rejecting duplicate `content-length`/`etag`/`last-modified`), strict XML 1.0 S3 codecs backed by `quick-xml >= 0.41` (enforcing `MAX_XML_DEPTH = 64`, `MAX_XML_NODES = 65_536`, strict XML 1.0 §2.3 whitespace `S` outside root, rejecting nested child elements / duplicate scalar children in leaf nodes, enforcing `DeleteObjects` `1..=1000` keys and `CompleteMultipartUpload` `1..=10000` non-empty parts, supporting optional `<Prefix>`, sibling `<Prefix>` under `<CommonPrefixes>`, and `<EncodingType>url</EncodingType>` URL-decoding in `ListObjectsV2`, plus embedded `<Error>` parsing on HTTP `200` `CompleteMultipartUpload` responses), bodyless `HEAD` error classification strictly from HTTP status and response headers (`x-amz-request-id`, `404` -> `NotFound`/`NoSuchKey`/`NoSuchBucket`, `403` -> `AccessDenied`, `412` -> `PreconditionFailed`, `304` -> `NotModified`, never expecting an XML body on `HEAD`), and `RetryClass` classification. Unused dependencies (`bytes`, `base64`) are removed from `soko-s3-core/Cargo.toml`.
  - Pure read planning: `plan_range_chunks`, `plan_coalesced_ranges` (`CoalesceConfig::default()` = `64 KiB` / `8 MiB` / `256 KiB`; always merging fully contained intervals `last <= span.last` since they add zero span growth or overfetch), `validate_range_chunk` (case-insensitive `"bytes "` unit and OWS trim while preserving strict `206`, exact bounds/total, strong `ETag`, and duplicate-header rejection).
  - Pure GraphQL document lexer, AST parser, complexity limiter, and strict read-only validator (`soko_s3_core::graphql`): zero new external crate dependencies; shared by `soko-server` (execution) and `soko-client`/`soko-reader` (client-side read-only document rejection before network I/O; see [design-graphql.md](./design-graphql.md)).
- **Async SDK (`soko-client`) owns**:
  - Streaming bodies, replayable body sources for retries, connection pooling, concurrency scheduling, cancellation, configurable connect/TLS-handshake/request timeouts, backoff budgets, and disk staging.

### SigV4 Transport & Routing Contract

- Preserve exact RFC 3986 S3 path encoding (`/` unencoded, all other non-unreserved bytes percent-encoded), sorted signed query parameters (ignoring empty query strings `?` and empty `&` segments rather than emitting `"="`), and exact signed `Host` authority through SDK, reverse proxies, and `soko-server`.
- Server authorization must verify the signature against the exact `(bucket, key)` resolved by routing (preventing path-normalization mismatch, including percent-encoded `%2e`/`%2e%2e` dot segments).
- Separate header-auth and presigned query-auth time validation:
  - **Header-auth (`Authorization`)**: enforce `±15 minute` (`±900s`) clock-skew tolerance around `now` (`RequestTimeTooSkewed` outside bounds).
  - **Presigned query-auth (`X-Amz-Date` + `X-Amz-Expires`)**: enforce `1 <= X-Amz-Expires <= 604800` unsigned decimal seconds on both signer and verifier, always canonicalize `HashedPayload` as `"UNSIGNED-PAYLOAD"` (even when `x-amz-content-sha256` is also sent), reject duplicate `X-Amz-Algorithm`/query-auth parameters or mixed query+header auth (`AuthorizationQueryParametersError`), reject future-dated URLs when `t_signed > now + 900s` (`RequestTimeTooSkewed`), and reject expired URLs when `now > t_signed + X-Amz-Expires` (`AccessDenied`).
- Verify `soko-s3-core` against official AWS Signature V4 test vectors independently of `soko`-to-`soko` round trips.

### Core API Sketch

```rust
pub struct S3Protocol {
    endpoint: EndpointConfig,
    credentials: Option<Credentials>,
}

impl S3Protocol {
    pub fn build_get_head(&self, req: &GetObjectInput, now: Timestamp) -> Result<HttpRequestHead, CoreError> { /* ... */ }
    pub fn parse_get_head(&self, head: &HttpResponseHead) -> Result<GetObjectMeta, S3Error> { /* ... */ }
    pub fn validate_range_chunk(&self, head: &HttpResponseHead, expected: &ChunkExpectation) -> Result<(), S3Error> { /* ... */ }
    pub fn build_presigned_url(&self, req: &PresignInput, now: Timestamp) -> Result<String, CoreError> { /* ... */ }
}
```

---

## Layer 2: `soko-client` (Async SDK)

`soko-client` is a **first-class `async` SDK** built on top of the Sans I/O `soko-s3-core`. Pure protocol steps (signing, range planning, XML parsing, chunk validation) execute synchronously inside `soko-s3-core` with zero runtime lock-in, while `soko-client` drives all network I/O, streaming, parallel range tasks, retries, and cancellation asynchronously on Tokio (or any custom `AsyncTransport`).

### Transport, Connection Management, and Capability Guardrails

- Default transport (`HyperTransport`): `hyper` + `hyper-util` supporting both plaintext HTTP/1.1 Keep-Alive and `rustls` HTTPS (`https://` endpoints, checked case-insensitively) with ALPN `["h2", "http/1.1"]` for automatic HTTP/2 multiplexing and HTTP/1.1 fallback. PEM CA parsing uses `rustls-pki-types` (`PemObject`) directly rather than the unmaintained `rustls-pemfile` crate.
- **Timeouts & Clean Connection Reuse**: `SokoClientBuilder` configures finite default `connect_timeout` (`10s`, covering TCP connect + TLS handshake) and `request_timeout` (`60s`), rejecting endpoint URIs containing userinfo (`user:pass@host`). `SokoClient::request` passes `(bucket, key)` to `parse_head_error` so `HEAD 404` accurately classifies `NoSuchKey`/`NoSuchBucket` and populates `resource`, caps and retries transient mid-error-body read failures, drains response bodies on `PUT`/`DELETE`/`HEAD` (and `AbortMultipartUpload`) so HTTP/1.1 Keep-Alive connections are reused cleanly and HTTP/2 avoids `RST_STREAM`, and does not retry non-transient TLS certificate failures.
- `SokoClientBuilder` accepts both `http://` and `https://` endpoint URLs (preserving the endpoint scheme in all signed requests and presigned URLs) and provides optional custom PEM CA trust (`ca_cert_pem` / `ca_cert_path`, CLI `--ca-cert` / `SOKO_CA_CERT`) for self-hosted `soko` TLS deployments while keeping strict TLS certificate verification enabled by default.
- Over HTTP/2, `HyperTransport` preserves the exact URI authority signed as `host` in SigV4 so requests interoperate cleanly with `soko-server`'s HTTP/2 `:authority` normalization in both `PathStyle` and `VirtualHost` modes.
- Pluggable `AsyncTransport` trait for custom proxies, alternative async runtimes, TLS transports, or deterministic mock tests.
- Connection pool sized to match read concurrency (`max_idle_per_host >= concurrency`).
- **SDK Builder Capability Guardrails**:
  - `SokoClientBuilder` accepts a coarse `Capabilities` bitmask (`READ | WRITE | DELETE | LIST | ADMIN`, plus convenience `.read_only()` for `can_read` and `.read_and_list()` for `can_read | can_list`).
  - Any operation outside the configured capabilities fails immediately in `soko-s3-core` before signing or issuing any network or local disk I/O (including upfront checks in `upload_file`, `CachedClient::get_object`, and GraphQL mutation APIs).
  - A thin `ReadOnlyClient` wrapper exposes only read/head/list/range/streaming/bench/read-only-GraphQL methods at compile time for read-only consumer services and the `soko-reader` CLI binary.
  - Note: SDK capability restrictions and `soko-reader` CLI restrictions are client-side guardrails; actual security enforcement is performed on `soko-server` via per-key capability bitmasks and bucket allowlists verified after SigV4 authentication.

### Read-Optimized APIs

1. **Streaming `GetObject` (`get_object_stream` & `get_object_stream_with_options`)**
   - Streams response bytes directly without buffering the full object in RAM.
   - Exposes `GetObjectStreamOptions { range: Option<RangeSpec>, if_match: Option<String>, if_none_match: Option<String> }` via `get_object_stream_with_options` on both `SokoClient` and `ReadOnlyClient` (preserving `get_object_stream` for default calls).

2. **Version-Safe Parallel Ranged Download (`download_file`)**
   - Performs `HEAD` (or uses caller-provided size + strong `ETag`).
   - **Small objects** (`size <= parallel_threshold`, default `8 MiB`): issues a single streaming `GET` with `If-Match: <etag>`, validating `status == 200`, single unambiguous strong `ETag` (rejecting duplicate `ETag` headers), and exact received byte count.
   - **Large objects** (`size > parallel_threshold`): streams chunk intervals lazily (bounded by `concurrency` without eagerly materializing all chunk descriptors in RAM, consistent with `plan_range_chunks`, default `4 MiB` chunks, concurrency `8`).
   - **Strict Per-Chunk Validation**: Every chunk request sends `If-Match: <etag>` (or `VersionId` when supported). Before accepting any chunk into the destination staging file, the SDK verifies:
     1. HTTP status is `206 Partial Content` (an unexpected `200` is treated as an error or explicit single-stream fallback, never written as a partial slice).
     2. `Content-Range` exactly matches `bytes <chunk.first>-<chunk.last>/<total_size>`.
     3. Response `ETag` matches the pinned strong `ETag`.
     4. Actual received body byte count equals `chunk.length`.
   - **Atomic Staging & Retry on `412` / Mid-Body Transport Failure**:
     - Chunks are written via positioned `pwrite` (offloaded to `spawn_blocking`) into a sibling temporary staging file (`<dest>.soko-part-<ulid>`).
     - On `412 Precondition Failed`, validator mismatch, or transient mid-body transport error, all in-flight chunk workers are cancelled and drained, the staging file is discarded, and (within `max_retries`, honoring `retry_on_etag_change` for `412`/validator changes) a fresh attempt starts from a new `HEAD` and new staging file.
     - The destination file is published via atomic `rename` **only after** all chunks pass validation and the staging file is synced (disarming the cleanup guard upon successful rename). Existing destination files are never clobbered on `304` or failure.

3. **Session-Pinned Random-Access Reader (`AsyncObjectReader`)**
   - Designed for DuckDB/Parquet and PDF.js-style random-access workloads:
   - Acquires a single pinned `(size, etag)` on open and attaches `If-Match: <etag>` to **every** `read_range`, `read_ranges_batch`, and `prefetch_tail` call so a Parquet footer and its Row Groups can never come from two different object versions.
   - `read_ranges_batch(&[(offset, len)])`:
     - Uses checked `u64` arithmetic to reject overflowing or out-of-bounds intervals.
     - Sorts and merges nearby ranges subject to strict upper bounds (`CoalesceConfig::default()` = `coalesce_gap_bytes: 64 KiB`, `max_merged_span_bytes: 8 MiB`, `max_overfetch_bytes: 256 KiB`), always merging fully contained intervals, and aborting + draining all in-flight worker tasks on first error.
     - Slices validated merged responses back into **exact caller order**, including overlapping or duplicate requested intervals.
   - `prefetch_tail(bytes)`: fetches and caches trailing bytes pinned to the session's `ETag`.

4. **Conditional ETag Cache (`CachedClient` wrapper, opt-in)**
   - Checks `S3Op::GetObject` capability guardrail before any local cache disk read.
   - Cache key is the SHA-256 digest of length-prefixed `(endpoint, auth_scope_kind_and_value, bucket, key, range)` — distinguishing unauthenticated anonymous mode from any literal key ID (such as `"anonymous"`) and eliminating delimiter collisions so credentials/endpoints never cross-contaminate cached data.
   - Validates `status == 200` (and `Content-Length` if present) on non-ranged responses before caching (never caching unexpected `204`/`206` as a full object).
   - Persists metadata (`ETag`, `Content-Type`, `Last-Modified`, `size`) and payload bytes under `--cache-dir` using `sync_all` + atomic sibling temp-file + rename writes, cleaning up temporary files on any write or rename failure.
   - Sends `If-None-Match: <etag>`; on `304 Not Modified`, serves from local cache with zero payload transfer.

5. **Listing, Write & Multipart Upload Support**
   - `list_objects_v2_page` (taking `ListObjectsV2Input { prefix, delimiter, max_keys, continuation_token, start_after }` and returning parsed `ListObjectsV2Result`, alongside backwards-compatible `list_objects_v2`) enables multi-page pagination in both SDK and `soko` / `soko-reader` `ls`.
   - `put_object` for single-shot uploads.
   - `upload_file` (known-size files) vs `upload_reader` (unknown-length streams, used by `soko put -`):
     - Both check `PutObject`/`MultipartUpload` capability guardrails upfront before disk or network I/O.
     - **Known-size file scaling (`upload_file`)**: reads file metadata size upfront; if `file_size <= multipart_threshold` (default `8 MiB`), issues a single `PutObject`; otherwise starts from default `8 MiB` part size and **automatically scales up** `part_size = max(configured_part_size, 5 MiB, ceil(file_size / 10_000))` to stay within S3's `10,000`-part ceiling, running bounded concurrent `UploadPart` calls (`O(concurrency * part_size)` peak memory) with replayable file slices on retry.
     - **Bounded unknown-length streaming contract (`upload_reader` / `soko put -`)**: because final length is unavailable once early parts are committed on a non-seekable stream, `upload_reader` does **not** apply retroactive `ceil(file_size / 10_000)` scaling. Instead, it uses a fixed stream part size `stream_part_size = max(configured_part_size, 5 MiB)` (default `8 MiB`, configurable via `UploadOptions::part_size`) and enforces strict upfront option validation **before** reading any byte from the stream:
       - **Upfront Option Validation & Exact Bounded Memory Contract**: Before reading from the stream, `upload_reader` validates `stream_part_size <= 5 GiB` (S3 maximum part size), `concurrency >= 1`, and **`options.multipart_threshold <= stream_part_size`** (rejecting configurations such as `multipart_threshold = 1 GiB` with `part_size = 8 MiB` immediately with `ClientError::InvalidInput` / CLI exit code `2` before allocating or reading). Under this validated contract, pre-multipart threshold detection buffers at most `multipart_threshold + 1 <= stream_part_size + 1` bytes (including 1-byte lookahead) and multipart streaming holds at most `concurrency * stream_part_size + 1` bytes (including 1-byte exact-cap lookahead), bounding peak RAM across both phases strictly to `<= concurrency * stream_part_size + 1` bytes.
       - **Single-PUT Threshold vs Multipart Stream Ceiling**: Single-PUT mode applies strictly to streams ending at `<= multipart_threshold` (default `8 MiB` = `8,388,608` bytes). Multipart streaming supports up to `MAX_MULTIPART_PARTS * stream_part_size` bytes: at the default `8 MiB` part size, `10_000 * 8 MiB` = **`83,886,080,000` bytes (`78.125 GiB`)** (scaling proportionally when a larger valid `part_size` up to `5 GiB` is explicitly configured).
       1. Reads incrementally up to `multipart_threshold + 1` bytes: if EOF occurs at `<= multipart_threshold`, issues a single `PutObject`.
       2. As soon as byte `multipart_threshold + 1` is observed, initiates `CreateMultipartUpload`, continues filling that initial buffer up to `stream_part_size` bytes for part `1`, and streams parts `1..=max_parts` (`max_parts = 10_000` in production, injectable in tests) in fixed `stream_part_size` chunks (the final part may be short, `1..stream_part_size` bytes).
       3. **Exact-Cap vs Excess-Byte Probe (Never Issuing Part `10_001`)**: After filling part `max_parts`, probes the reader for `1` additional byte before completing: if EOF is reached cleanly at exact capacity (`max_parts * stream_part_size`), completes the upload with intact bytes; if any excess byte exists, **never** issues illegal part `max_parts + 1`, cancels/drains in-flight part tasks, issues `AbortMultipartUpload` (draining its response), and returns an explicit part-limit-exceeded error (CLI exit code `1`) rather than silently truncating.
       4. On any mid-stream read error after initiating multipart upload, cancels/drains in-flight uploads, issues `AbortMultipartUpload`, and returns an error (CLI exit code `1`).
     - **Multipart Completion & Regression Coverage**: Parses `CompleteMultipartUpload` XML even on HTTP `200` to detect S3's embedded `<Error>` responses, retrying retryable embedded errors (per `classify_retry`) within `max_retries` before issuing `AbortMultipartUpload` (draining its response) on unrecoverable failure. Deterministic regression tests (using a reduced injectable `max_parts` cap for `upload_reader` alongside independent `upload_file` scaling tests) MUST cover: nondefault-threshold validation & bounding (rejecting `multipart_threshold > stream_part_size` such as `1 GiB` threshold with `8 MiB` part size before reading any bytes, plus a valid smaller nondefault `multipart_threshold < stream_part_size` confirming pre-multipart buffering stays within `multipart_threshold + 1` bytes), threshold boundary (`<= threshold` single PUT vs `> threshold` multipart), final short part, exact-cap EOF success with byte-for-byte verification, 1-excess-byte overflow (verifying zero illegal part `N+1` requests, `AbortMultipartUpload` execution, and no truncated object), and mid-stream read-failure abort.
   - `run_bench_read`: enforces `If-Match: <etag>` and length/ETag validation on `0`-byte sequential benchmarks, and rejects combining `BenchProfile::Tail` with `range.is_some()` in the SDK as well as the CLI.

6. **GraphQL Client APIs (`graphql.rs`) & Split CLI Binaries (`soko` / `soko-reader`)**
   - `SokoClient` exposes raw GraphQL execution (`graphql_query`, `graphql_mutate`, `graphql_execute` with optional JSON `variables` and `operation_name`) and typed bucket/object GraphQL operations (`graphql_list_buckets`, `graphql_bucket`, `graphql_list_objects`, `graphql_head_object`, `graphql_get_object`, `graphql_create_bucket`, `graphql_delete_bucket`, `graphql_put_object`, `graphql_delete_object`) signed via SigV4 (`ExactSha256`) over `AsyncTransport` (`POST <endpoint>/graphql`).
   - `ReadOnlyClient` exposes only read-only GraphQL methods (`graphql_query` + typed read queries) and never exposes mutations at compile time. `graphql_query` unconditionally runs `soko_s3_core::graphql::validate_read_only_document` before sending any HTTP request.
   - `crates/soko-client` builds two binaries (`soko` read+write and `soko-reader` strictly read-only, replacing the legacy `soko-client` binary target), backed by split `src/cli/` submodules (`mod.rs`, `common.rs`, `reader.rs`, `rw.rs`, `graphql.rs`). See [design-graphql.md](./design-graphql.md) and [command.md](./command.md).

---

## Consistency & Formal Verification

- [ClientRangePlan.lean](../../verification/ClientRangePlan.lean) proves:
  1. `planChunks_exactTiling` and `planChunks_totalBytes`: exact, disjoint, contiguous coverage of `[start, stop]`.
  2. `assembled_bytes_from_single_representation`: every byte written to the staging file from validated `206` chunks matches a single server representation.
  3. `coalesced_slice_preserves_request`: slicing a validated merged span recovers every original requested byte interval exactly.

## References

See [design-docs/references/README.md](../references/README.md).
