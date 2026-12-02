# soko-client Design

Detailed design of `soko-s3-core` (Sans I/O protocol core) and `soko-client` (async Rust SDK and CLI binary), inspired by `shiguredo/s3-rs` and extended with first-class async read orchestration.

## Overview

`shiguredo/s3-rs` provides a clean Sans I/O S3 protocol design with minimal dependencies, AWS Signature V4, presigning, path-style addressing, multipart upload, and a Tokio CLI example without forcing an async runtime in its core crate. `soko-client` adopts that Sans I/O boundary in `soko-s3-core` and differentiates itself by providing a supported, production async SDK (`soko-client`) and CLI focused on high-throughput, version-safe file reads, plus a shared protocol core with the `soko` server.

### Comparison with `shiguredo/s3-rs`

| Aspect | `shiguredo/s3-rs` | `soko-s3-core` + `soko-client` |
|--------|-------------------|--------------------------------|
| Protocol Core | Sans I/O, minimal deps, SigV4, presigning, path-style, multipart | Same (`soko-s3-core`), shared with `soko-server` |
| Async SDK | Bring-your-own transport (Tokio example in repo) | First-class supported Tokio + Hyper SDK (`soko-client`) with pluggable `AsyncTransport` |
| Read Orchestration | Caller-managed `GetObject` / `Range` | ETag-pinned parallel ranged downloads, bounded range coalescing, session-pinned tail prefetch, atomic staged file writes |
| CLI | Example binary | Supported `soko-client` operational & read-benchmark CLI |

---

## Layer 1: `soko-s3-core` (Sans I/O)

### Responsibilities & Ownership Boundary

`soko-s3-core` has **zero async runtime dependencies** (`tokio`, `hyper`, and async executors are forbidden in `soko-s3-core/Cargo.toml`) and **never owns streaming I/O bodies**:
- **Core owns**:
  - Domain types & validation: `BucketName` (S3 DNS-compatible `3..=63` chars), `ObjectKey` (non-empty UTF-8 `<= 1024` bytes), `ByteRange`, `ResolvedRange`, `ETag` (opaque validator with RFC 9110 strong/weak comparison), `Credentials` (including optional `session_token` for `X-Amz-Security-Token`), `EndpointConfig` (region, endpoint URL, addressing mode `PathStyle | VirtualHost`), `Capabilities`, `BucketScope`, and `S3Op`.
  - AWS Signature V4 (both client signing and server verification): canonical request construction, payload hash modes (`Sha256(bytes)`, `UnsignedPayload`, `StreamingAws4HmacSha256`), header signing/verification, and presigned URL generation/verification using an explicit caller-supplied `Timestamp`.
  - Server-side pure protocol logic: path-style/virtual-host routing, RFC 9110 `Range` resolution, RFC 9110 conditional evaluation (`If-Match`, `If-None-Match`, `If-Modified-Since`, `If-Unmodified-Since`, `If-Range`), and coarse capability authorization (`authorize_server`, `authorize_copy`, `check_client_guardrail`).
  - Runtime-neutral `HttpRequestHead { method, uri, headers }` and `HttpResponseHead { status, headers }` builders/parsers, XML request/response/error codecs (including embedded `<Error>` parsing on HTTP `200` `CompleteMultipartUpload` responses), bodyless `HEAD` error classification strictly from HTTP status and response headers (`x-amz-request-id`, `404` -> `NotFound`/`NoSuchKey`/`NoSuchBucket`, `403` -> `AccessDenied`, `412` -> `PreconditionFailed`, `304` -> `NotModified`, never expecting an XML body on `HEAD`), and `RetryClass` classification.
  - Pure read planning: `plan_range_chunks`, `plan_coalesced_ranges`, `validate_chunk_response`.
- **Async SDK (`soko-client`) owns**:
  - Streaming bodies, replayable body sources for retries, connection pooling, concurrency scheduling, cancellation, timeouts, backoff budgets, and disk staging.

### SigV4 Transport & Routing Contract

- Preserve exact RFC 3986 S3 path encoding (`/` unencoded, all other non-unreserved bytes percent-encoded), sorted signed query parameters, and exact signed `Host` authority through SDK, reverse proxies, and `soko-server`.
- Server authorization must verify the signature against the exact `(bucket, key)` resolved by routing (preventing path-normalization mismatch).
- Separate header-auth and presigned query-auth time validation:
  - **Header-auth (`Authorization`)**: enforce `±15 minute` (`±900s`) clock-skew tolerance around `now` (`RequestTimeTooSkewed` outside bounds).
  - **Presigned query-auth (`X-Amz-Date` + `X-Amz-Expires`)**: enforce `1 <= X-Amz-Expires <= 604800` seconds on both signer and verifier, reject future-dated URLs when `t_signed > now + 900s` (`RequestTimeTooSkewed`), and reject expired URLs when `now > t_signed + X-Amz-Expires` (`AccessDenied`).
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

- Default transport (`HyperTransport`): `hyper` + `hyper-util` supporting both plaintext HTTP/1.1 Keep-Alive and `rustls` HTTPS (`https://` endpoints) with ALPN `["h2", "http/1.1"]` for automatic HTTP/2 multiplexing and HTTP/1.1 fallback.
- `SokoClientBuilder` accepts both `http://` and `https://` endpoint URLs (preserving the endpoint scheme in all signed requests and presigned URLs) and provides optional custom PEM CA trust (`ca_cert_pem` / `ca_cert_path`, CLI `--ca-cert` / `SOKO_CA_CERT`) for self-hosted `soko` TLS deployments while keeping strict TLS certificate verification enabled by default.
- Over HTTP/2, `HyperTransport` preserves the exact URI authority signed as `host` in SigV4 so requests interoperate cleanly with `soko-server`'s HTTP/2 `:authority` normalization in both `PathStyle` and `VirtualHost` modes.
- Pluggable `AsyncTransport` trait for custom proxies, alternative async runtimes, TLS transports, or deterministic mock tests.
- Connection pool sized to match read concurrency (`max_idle_per_host >= concurrency`).
- **SDK Builder Capability Guardrails**:
  - `SokoClientBuilder` accepts a coarse `Capabilities` bitmask (`READ | WRITE | DELETE | LIST | ADMIN`, plus convenience `.read_only()`).
  - Any operation outside the configured capabilities fails immediately in `soko-s3-core` before signing or issuing I/O.
  - A thin `ReadOnlyClient` wrapper exposes only read/head/range/streaming methods at compile time for read-only consumer services.
  - Note: SDK capability restrictions are an application-side guardrail against accidental misuse; actual security enforcement is performed on the server via per-key capability bitmasks verified after SigV4 authentication.

### Read-Optimized APIs

1. **Streaming `GetObject` (`get_object_stream`)**
   - Streams response bytes directly without buffering the full object in RAM.
   - Supports `ByteRange` and conditional headers (`If-None-Match`, `If-Match`).

2. **Version-Safe Parallel Ranged Download (`download_file`)**
   - Performs `HEAD` (or uses caller-provided size + strong `ETag`).
   - **Small objects** (`size <= parallel_threshold`, default `8 MiB`): issues a single streaming `GET` with `If-Match: <etag>` (if `HEAD` was issued) or skips `HEAD` altogether in single-shot mode.
   - **Large objects** (`size > parallel_threshold`): partitions `[0, size - 1]` via `plan_range_chunks` (default `4 MiB` chunks, concurrency `8`).
   - **Strict Per-Chunk Validation**: Every chunk request sends `If-Match: <etag>` (or `VersionId` when supported). Before accepting any chunk into the destination staging file, the SDK verifies:
     1. HTTP status is `206 Partial Content` (an unexpected `200` is treated as an error or explicit single-stream fallback, never written as a partial slice).
     2. `Content-Range` exactly matches `bytes <chunk.first>-<chunk.last>/<total_size>`.
     3. Response `ETag` matches the pinned strong `ETag`.
     4. Actual received body byte count equals `chunk.length`.
   - **Atomic Staging & Retry on `412`**:
     - Chunks are written via positioned `pwrite` into a sibling temporary staging file (`<dest>.soko-part-<ulid>`).
     - On `412 Precondition Failed` or validator mismatch, all in-flight chunk workers are cancelled and drained, the staging file is discarded, and (if `retry_on_etag_change` is enabled within retry budget) a fresh attempt starts from a new `HEAD` and new staging file.
     - The destination file is published via atomic `rename` **only after** all chunks pass validation and the staging file is synced. Existing destination files are never clobbered on `304` or failure.

3. **Session-Pinned Random-Access Reader (`AsyncObjectReader`)**
   - Designed for DuckDB/Parquet and PDF.js-style random-access workloads:
   - Acquires a single pinned `(size, etag)` on open and attaches `If-Match: <etag>` to **every** `read_range`, `read_ranges_batch`, and `prefetch_tail` call so a Parquet footer and its Row Groups can never come from two different object versions.
   - `read_ranges_batch(&[(offset, len)])`:
     - Uses checked `u64` arithmetic to reject overflowing or out-of-bounds intervals.
     - Sorts and merges nearby ranges subject to strict upper bounds: `coalesce_gap_bytes` (default `64 KiB`), `max_merged_span_bytes` (default `8 MiB`), and `max_overfetch_bytes` (default `256 KiB`), with a bounded reorder buffer.
     - Slices validated merged responses back into **exact caller order**, including overlapping or duplicate requested intervals.
   - `prefetch_tail(bytes)`: fetches and caches trailing bytes pinned to the session's `ETag`.

4. **Conditional ETag Cache (`CachedClient` wrapper, opt-in)**
   - Cache key is the SHA-256 digest of `(endpoint, auth_scope, bucket, key, range)` so credentials/endpoints never cross-contaminate cached data.
   - Persists metadata (`ETag`, `Content-Type`, `Last-Modified`, `size`) and payload bytes under `--cache-dir` using atomic sibling temp-file + rename writes.
   - Sends `If-None-Match: <etag>`; on `304 Not Modified`, serves from local cache with zero payload transfer.

5. **Write & Multipart Upload Support**
   - `put_object` for single-shot uploads.
   - `upload_file` / `multipart_upload`:
     - Starts from default `8 MiB` part size and **automatically scales up** `part_size = ceil(file_size / 10_000)` when needed to stay within the S3 10,000-part limit.
     - Bounded concurrent `UploadPart` calls with replayable file slices on retry.
     - Parses `CompleteMultipartUpload` XML even on HTTP `200` to detect S3's embedded `<Error>` responses.
     - Issues `AbortMultipartUpload` on unrecoverable failure.

---

## Consistency & Formal Verification

- [ClientRangePlan.lean](../../verification/ClientRangePlan.lean) proves:
  1. `planChunks_exactTiling` and `planChunks_totalBytes`: exact, disjoint, contiguous coverage of `[start, stop]`.
  2. `assembled_bytes_from_single_representation`: every byte written to the staging file from validated `206` chunks matches a single server representation.
  3. `coalesced_slice_preserves_request`: slicing a validated merged span recovers every original requested byte interval exactly.

## References

See [design-docs/references/README.md](../references/README.md).
