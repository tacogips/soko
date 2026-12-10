# Architecture Design

This document defines the system architecture for `soko`, a self-hosted, single-node, S3-compatible and GraphQL-enabled object/file storage server (`soko-server`) optimized for file reads, and `soko-client`, its companion Sans I/O + async client SDK and CLI binaries (`soko` read+write and `soko-reader` strictly read-only).

## Overview

`soko` exposes an S3-compatible HTTP API over a read-optimized local storage engine. Because S3 compatibility governs the external wire protocol rather than internal disk layout, `soko` trades away distributed storage complexity (consensus, replication, erasure coding) and search/query indexing in favor of minimal-overhead, high-throughput file reads for workloads such as images, PDFs, Parquet files, and static binary artifacts.

`soko-client` follows a layered architecture inspired by `shiguredo/s3-rs`: a minimal-dependency, runtime-agnostic Sans I/O protocol core (`soko-s3-core`) paired with a Tokio-based async SDK (`soko-client`) and CLI optimized for parallel ranged reads, streaming, and HTTP cache revalidation.

### Goals and Non-Goals

| Category | Scope |
|----------|-------|
| **Goals** | Self-hosted single-node S3-compatible and GraphQL (`POST /graphql`) server (`soko-server`); fast `GET` / `HEAD` / `Range GET`; low-copy or zero-copy read paths; RAM-resident metadata index backed by `redb`; immutable object storage with optional packed storage for small objects; HTTP caching (`ETag`, `If-None-Match`, `If-Match`, `Keep-Alive`); optional non-mutating derivative generation (thumbnails, linearized PDFs); Sans I/O + async `soko-client` SDK with `soko` (read+write) and `soko-reader` (strictly read-only) CLI binaries |
| **Non-Goals** | Full-text, tag, or secondary-index search optimization; distributed replication, sharding, or Raft/Paxos consensus; erasure coding; IAM policy engine beyond static SigV4 access keys and bucket-level policies; transparent mutation of uploaded objects |

---

## Workspace Structure

The repository is structured as a **pure virtual Cargo workspace** (removing the placeholder root `src/lib.rs` and `src/main.rs`) with `resolver = "3"`, shared `[workspace.package]` metadata (Rust edition 2024), and shared `[workspace.dependencies]`:

```text
soko/
├── Cargo.toml                  # Virtual workspace root (members = ["crates/*"])
├── mise.toml                   # Workspace tasks (build/test/clippy/fmt/verify:lean)
├── crates/
│   ├── soko-s3-core/           # Sans I/O S3 protocol, SigV4, Range parser, XML codecs, GraphQL lexer/parser/read-only validator
│   ├── soko-storage/           # Metadata engine (redb + DashMap), immutable & packed storage, FD seam
│   ├── soko-auth/              # SQLite auth, users, sessions, dynamic S3 access keys, adapter mounts
│   ├── soko-adapters/          # Pluggable LocalDir and SFTP storage adapters
│   ├── soko-server/            # Hyper/Tokio S3 + GraphQL HTTP server (bin: soko-server)
│   └── soko-client/            # Async S3 + GraphQL SDK (lib: soko_client) + CLI binaries (bin: soko, bin: soko-reader)
├── design-docs/                # Architecture, CLI, notes, references, user-qa
├── impl-plans/                 # Implementation plans
└── verification/               # Lean 4 formal specifications and proofs
```

Using a virtual workspace ensures root Cargo commands (`cargo build`, `cargo nextest run`, `cargo clippy --all-targets`, `cargo fmt`) cover all workspace crates by default, avoids binary-name collisions across `soko-server`, `soko`, and `soko-reader`, and aligns `mise.toml` (`[tasks.run]` targets `cargo run --bin soko-server`). Sharing `soko-s3-core` guarantees identical SigV4 canonicalization, RFC 9110 `Range` semantics, ETag formatting, bucket/key validation, and GraphQL document parsing across both server and client.

---

## Server Architecture (`soko-server`)

### High-Level Request Flow

```text
Client (DuckDB / PDF.js / Browser / soko / soko-reader / AWS SDK)
   │  HTTP/1.1 Keep-Alive (or built-in rustls TLS + HTTP/2 / reverse proxy)
   ▼
┌─────────────────────────────────────────────────────────────┐
│ HTTP, S3 & GraphQL Protocol Layer (hyper + tokio + rustls)  │
│  - SigV4 Auth (static + soko-auth SQLite) & Presigned URLs  │
│  - Path-style & Virtual-host-style Routing + POST /graphql  │
│  - Range Header & Conditional Request (ETag/IMS) Evaluation │
│  - HTTP/2 :authority -> Host Normalization (TLS ALPN h2)    │
└──────────────────────────┬──────────────────────────────────┘
                           ▼
┌─────────────────────────────────────────────────────────────┐
│ In-Memory Metadata Index (DashMap)                          │
│  - Bucket/Key -> ObjectMeta (location, size, etag, mtime)   │
│  - Backed by redb (metadata.db) for crash-safe persistence  │
└──────────────────────────┬──────────────────────────────────┘
                           ▼
┌─────────────────────────────────────────────────────────────┐
│ Read Engine & Storage Backend                               │
│  - FD LRU Cache (moka, immutable FileKey + FdPermit)        │
│  - Opt-In L1 Tail/Footer Slice Cache (moka, default off)    │
│  - Advisory OS Read Hints (auto|sequential|random|off)      │
│  - Fast Path: sendfile() (Linux & macOS plain HTTP/1.1)     │
│  - ReadBackend: pread() / feature-gated Linux io_uring      │
│  - Small Objects (< threshold): Packed Segment Files        │
│  - Large Objects (>= threshold): Immutable Blob Files       │
└──────────────────────────┬──────────────────────────────────┘
                           ▼
┌─────────────────────────────────────────────────────────────┐
│ OS Page Cache (L2)  ──▶  NVMe / Local Filesystem (L3)       │
└─────────────────────────────────────────────────────────────┘
```

### Layer Breakdown

1. **Sans I/O Core + Async Shell Architecture (Server & Client)**
   - Adopting Sans I/O in `soko-s3-core` does **not** mean synchronous-only execution. `soko-s3-core` contains pure, non-blocking, zero-I/O domain parsers (SigV4, `Range`, conditionals, bucket/key routing, S3 XML) and state/decision functions, while **both `soko-server` and `soko-client` are first-class `async` (Tokio + Hyper)** wrappers around it.
   - **Server decision boundary**: `Hyper` parses HTTP wire framing -> `soko-s3-core::verify_and_decide(head, key_lookup, meta_snapshot, now)` runs synchronously in nanoseconds with zero I/O -> returns a pure `ServerAction`:
     - Read actions (`SendSlice { offset, len, headers }`) are bound to the **exact `PinnedObject` lease** used to compute their headers and byte range.
     - Write actions (`StreamPut { payload_verify: ExactSha256 | StreamingSigV4 | UnsignedPayload, ... }`) carry the required payload verification mode into the async shell. The shell **must** verify the declared SHA-256 digest or streaming SigV4 chunk signature chain before publishing an object or recording a multipart part. For bodyless requests (`GET`/`HEAD`/`DELETE` without body, including presigned `GET`/`HEAD` where AWS SigV4 always signs `UNSIGNED-PAYLOAD`), `UNSIGNED-PAYLOAD` and empty SHA-256 are always accepted; for body-carrying requests (`PUT`, `UploadPart`, `DeleteObjects`, `CompleteMultipartUpload`, including presigned `PUT`), `UNSIGNED-PAYLOAD` is accepted only over TLS or when `--allow-unsigned-payload` is explicitly enabled. Conditional mutations (`PUT`/`DELETE` with `If-Match`/`If-None-Match`) recheck the current generation/precondition under the serialized publication lock.
     - Multi-GB payloads stream directly between socket and disk in the async I/O shell without entering `soko-s3-core`.
   - **Client async boundary**: `soko-client` exposes idiomatic `async fn` APIs (`get_range().await`, `download_file().await`, `upload_file().await`, `AsyncObjectReader`) on Tokio + Hyper via a pluggable `AsyncTransport` trait (users targeting alternative async runtimes can use `soko-s3-core` directly or supply transport/timer/spawner adapters).

2. **HTTP, S3 API, TLS/HTTP/2, and Coarse Capability Auth Layer (`soko-server` + `soko-s3-core`)**
   - Built on `hyper` + `tokio` with HTTP/1.1 Keep-Alive enabled by default and bounded concurrent connection/maintenance admission tied to the server's `RLIMIT_NOFILE` reserve budget (acquiring a `ConnectionPermit` before accepting each socket, holding it through TLS handshake, keep-alive/HTTP/2 multiplexing, blocking `fast_read`/`sendfile` transfers, and socket drop so `TcpStream` always drops strictly before `ConnectionPermit` releases — including on shutdown abort — pausing `accept()` under saturation, and acquiring multi-open storage/maintenance permits atomically all-or-nothing outside the publication lock; see [design-storage-engine.md](./design-storage-engine.md#reader-pinning--reclamation-safety)).
   - **Listener & Handshake Resilience**: Transient `TcpListener::accept()` OS errors (e.g., `ECONNABORTED`, `ECONNRESET`, `EMFILE`/`ENFILE`) MUST be logged (with brief backoff on FD exhaustion) and retried rather than killing the accept loop; fatal listener exit propagates to `soko-server serve` shutdown instead of leaving the process hung. TLS handshakes (`tokio-rustls` `acceptor.accept`) MUST enforce a bounded timeout (default `10s`) so stalled peers cannot pin `ConnectionPermit` slots indefinitely.
   - **Built-in TLS & HTTP/2 (Phase 2)**: Optional `--tls-cert` + `--tls-key` (PEM certificate chain and private key, required as a pair; half-specified fails with exit code `2`) enables `rustls` TLS termination via `tokio-rustls` advertising ALPN `["h2", "http/1.1"]` and serving both HTTP/2 and HTTP/1.1 through Hyper (`hyper-util` auto builder) over `pread` streaming. PEM parsing uses `rustls-pki-types` (`PemObject`) directly rather than the unmaintained `rustls-pemfile` crate.
   - **Unified TLS Unsigned-Payload Policy & Streaming Bounds**: Negotiated TLS transport state (`is_tls`, derived strictly from the server's TLS acceptor and never from untrusted request headers) combines with the explicit `--allow-unsigned-payload` opt-in into one effective decision `effective_allow_unsigned_body = is_tls || config.allow_unsigned_payload`. That single decision MUST be propagated consistently through **both** SigV4 header verification (`verify_request`) **and** request body verification (`PayloadVerifier::new`) for all four body-carrying operations (`PutObject`, `UploadPart`, `CompleteMultipartUpload`, and `DeleteObjects`) over both HTTP/1.1 and HTTP/2. Plaintext HTTP/1.1 retains its fail-closed default (`allow_unsigned_payload = false`, requiring explicit opt-in), and all `Content-MD5` checks, `ExactSha256` digest checks, `StreamingSigV4` chunk signature verification, and coarse capability authorization checks remain strictly enforced. `StreamingSigV4Verifier` enforces a hard per-chunk memory cap (`MAX_STREAMING_CHUNK_BYTES = 16 MiB`), `verified_xml` rejects `StreamingSigV4` requests whose declared `x-amz-decoded-content-length > MAX_XML_BODY` (`4 MiB`) upfront before buffering wire bytes, and `PutObject` uses the decoded length (`x-amz-decoded-content-length` under `StreamingSigV4`, `Content-Length` otherwise) for packed-vs-blob routing, preallocation, and `cold_write_threshold`.
   - **Soko-Owned HTTP-Version-Aware `Host` Validation & HTTP/2 `:authority` Normalization**: Because pinned `hyper 1.13.0`'s HTTP/1 parser does not reject origin-form HTTP/1.1 requests lacking a `Host` header, `soko-server` MUST enforce HTTP-version-aware validation of the original request's `Host` field inside `process_request` **before** `:authority` normalization (`normalize_request_host`) or S3 routing:
     - **`HTTP/1.1` (RFC 9112 §3.2)**: require **exactly one** `Host` header whose value is non-empty and a syntactically valid host/authority (DNS name, IPv4 literal, or bracketed IPv6 literal `[...]` with optional valid numeric port `0..=65535`); reject missing `Host`, **any** duplicate `Host` header (including identical same-value duplicates), or malformed authority/port with `400 InvalidRequest` before S3 handling (zero wire body on `HEAD`). The plaintext `fast_read` gate (`try_parse_eligible_request`) MUST enforce the exact same `HTTP/1.1` `Host` gate and hand off untouched bytes to Hyper before writing any response bytes when it fails, guaranteeing identical `400` behavior across `--zero-copy auto` and `--zero-copy off`.
     - **`HTTP/1.0`**: permit absent `Host`; if present, reject duplicate or malformed `Host` with `400 InvalidRequest`.
     - **`HTTP/2`**: when `:authority` is present without an explicit `host` header, `normalize_request_host` normalizes `:authority` into a single `host` header before routing and SigV4 verification (still rejecting duplicate `host`, malformed authority/port, or conflicting `host` and `:authority` values with `400 InvalidRequest`). Plaintext listeners remain HTTP/1.1 (supporting the `sendfile` zero-copy fast path when `--zero-copy auto`).
   - **Routing (`PathStyle` vs `VirtualHost`) & Strict Subresource Dispatch**: Optional configured `virtual_host_domains` (`--domain <host>`, empty by default). Host parsing strips ports cleanly for both IPv4/DNS and bracketed IPv6 literals (`[::1]:9000`), rejects malformed ports and duplicate `Host` headers (including identical same-value duplicates), never percent-decodes virtual-host bucket labels, and rejects `.`/`..` path segments **after** percent-decoding on both request paths and `x-amz-copy-source` (stripping at most one leading `/` from `x-amz-copy-source`). When the validated `Host` matches `<bucket>.<domain>` for a valid bucket label, route as virtual-host style (`bucket`, percent-decoded key without leading `/`); otherwise route as path-style (`/` -> `ListBuckets`, `/<bucket>` -> bucket ops, `/<bucket>/<key>` -> object ops). SigV4 canonical URI verification binds to the exact raw request target path and resolved `(bucket, key)` without path-normalization drift. Unsupported or conflicting S3 query subresources (such as `?acl`, `?policy`, `?lifecycle`, `?cors`, `?tagging`, `?versioning`, `?location`, `?list-type=1`, `PUT` `?partNumber` without `uploadId`, `POST` with both `uploads` and `uploadId`, or `UploadPartCopy` combining `uploadId` + `x-amz-copy-source`) and duplicate control query parameters MUST be rejected with `400 InvalidRequest` (or `501 NotImplemented`) and MUST NEVER silently fall through to `DeleteBucket`, `CreateBucket`, `PutObject`, `DeleteObject`, `UploadPart`, or `ListObjectsV2`.
   - **S3 HTTP Dispatch Matrix**:
     - Bucket: `GET /` (`ListBuckets`), `HEAD /<bucket>` (`HeadBucket`), `PUT /<bucket>` (`CreateBucket`; duplicate bucket returns `409 BucketAlreadyOwnedByYou`), `DELETE /<bucket>` (`DeleteBucket`), `GET /<bucket>?list-type=2` (and `GET /<bucket>` without conflicting subresource -> `ListObjectsV2` with `prefix`, `delimiter`, `max-keys` clamped to `<= 1000` in both results and `<MaxKeys>`, `continuation-token`, `start-after`).
     - Object Read: `GET /<bucket>/<key>` (`GetObject`, full and single-range `Range: bytes=...`), `HEAD /<bucket>/<key>` (`HeadObject`), conditional headers (`If-Match`, `If-None-Match`, `If-Modified-Since`, `If-Unmodified-Since`, `If-Range`).
     - Object Write: `PUT /<bucket>/<key>` (`PutObject`; or `CopyObject` when `x-amz-copy-source` is present without `uploadId`), `DELETE /<bucket>/<key>` (`DeleteObject`), `POST /<bucket>?delete` (`DeleteObjects` batch XML delete, `1..=1000` keys), Multipart Upload (`POST /<bucket>/<key>?uploads` `CreateMultipartUpload`, `PUT /<bucket>/<key>?partNumber=<n>&uploadId=<id>` `UploadPart`, `POST /<bucket>/<key>?uploadId=<id>` `CompleteMultipartUpload`, `DELETE /<bucket>/<key>?uploadId=<id>` `AbortMultipartUpload`).
   - **ETag & Error Wire Contract**:
     - Single-part `PutObject` ETag: quoted lowercase hex MD5 (`"<32-hex>"`). Multipart `CompleteMultipartUpload` ETag: `"<md5-of-raw-part-md5-bytes>-<part-count>"`. Both are treated as strong ETags.
     - For responses that permit a message body (non-`HEAD` requests), S3 errors return standard XML `<Error><Code>...</Code><Message>...</Message><Resource>...</Resource><RequestId>...</RequestId></Error>` with both the `x-amz-request-id` header and the matching `<RequestId>` XML element populated across all Hyper and `fast_read` error responses (including `412` and `416`).
     - For all `HEAD` requests (`HeadObject`, `HeadBucket`), responses carry **zero wire body bytes** on both success and error outcomes (RFC 9110 §9.3.2), returning the appropriate HTTP status (`200`, `304`, `400`, `403`, `404`, `412`, `500`, etc.) and headers (`x-amz-request-id`, and `ETag`/`Last-Modified` on `200`/`304`) so HTTP/1.1 Keep-Alive framing is never corrupted.
   - **Authentication & Coarse Authorization (No AWS IAM, No Per-File Authz)**:
     - AWS Signature Version 4 (`Authorization` header and presigned query URLs) detects forged or tampered requests using constant-time HMAC verification, distinct header vs query time validation, and body digest/streaming verification:
       - **Header-auth time validation**: requires `|now - X-Amz-Date| <= 15 minutes` (`±900s` clock-skew tolerance); rejects outside that window with `403 RequestTimeTooSkewed`.
       - **Presigned query-auth contract**: validates signed `X-Amz-Date` (`t_signed`) and signed `X-Amz-Expires` (`expires` unsigned decimal integer seconds, no leading `+`) with `1 <= expires <= 604800` (7-day AWS SigV4 max; out-of-range, duplicate `X-Amz-Algorithm`/query-auth parameters, mixed query+header auth, or malformed values fail with `403 AuthorizationQueryParametersError`). Rejects future-dated URLs when `t_signed > now + 900s` (`403 RequestTimeTooSkewed`) and rejects expired URLs when `now > t_signed + expires` (`403 AccessDenied`, request expired). Canonical Request `HashedPayload` for presigned URLs is **always** `"UNSIGNED-PAYLOAD"` per AWS S3 SigV4 (even if the client also sends an `x-amz-content-sha256` header, which is verified independently against the body when present and included in `SignedHeaders` if signed). Empty query strings (`?`) and empty `&` segments canonicalize cleanly without emitting `"="`.
     - Static access keys are loaded at startup into an in-memory `HashMap<AccessKeyId, KeyEntry>` containing `(secret_key, caps: Capabilities, buckets: BucketScope)`. Startup with zero keys fails closed (`403 AccessDenied` for all non-public ops).
     - Authorization is a single O(1) bitmask check in RAM (`READ | WRITE | DELETE | LIST | ADMIN`, plus optional coarse bucket allowlist). `DeleteObjects` maps to `DELETE` on the target bucket; `ListBuckets` requires `LIST` (ignoring bucket scope at request authorization time, aligned with `verification/AuthCapability.lean`) and filters returned buckets by `BucketScope::AllowList` when scoped. No AWS IAM policy engine, no ARN evaluation, and no per-file/per-object ACLs.
     - **`CopyObject` dual-bucket check & Bucket-Instance-Consistent Read/Copy Authorization**: `GET`, `HEAD` (both Hyper and `fast_read`), and the source read of `CopyObject` MUST resolve a lock-free `BucketReadSnapshot` (`MissingBucket` or `Present { bucket: BucketMeta, object: Option<PinnedObject> }`) via `StorageEngine::get_pinned_with_bucket` (verifying non-zero `bucket_id` and `public_read` stability across the publication-mutex-free `DashMap` pin, retrying on instance change, and returning `MissingBucket` rather than short-circuiting to `404` when absent initially or on retry). A missing bucket contributes **no** per-bucket public-read grant (`bucket_public_read = false`). `soko-server` MUST evaluate normal request authorization (credentials/SigV4 validity, key `Capabilities`, key `BucketScope`, and global `config.public_read || bucket_public_read`) **before** exposing `404 NoSuchBucket` or `404 NoSuchKey`, evaluating conditionals, checking cross-bucket provenance, or emitting any headers/bytes: unauthorized callers receive `403 AccessDenied` (bodyless on `HEAD`) even when the bucket or key is absent, while authorized callers receive `404 NoSuchBucket` (bodyless on `HEAD`, including `CopyObject` when global `--public-read` authorizes source read) or `404 NoSuchKey` when absent. `CopyObject` independently requires source `READ` + source bucket scope (or `config.public_read || src_bucket_public_read` from the source snapshot) AND authenticated destination `WRITE` + destination bucket scope before exposing source absence.
     - Optional `--public-read` (or per-bucket `public_read`) allows unauthenticated `READ` (`GET`/`HEAD`/`HeadBucket`) for self-hosted static media, bound strictly to the verified `BucketMeta` instance (with absent buckets contributing no per-bucket grant).
   - Single-range `Range` requests return `206 Partial Content` with exact `Content-Range: bytes start-end/total`, `Content-Length`, `Accept-Ranges: bytes`, and `ETag`. Out-of-bounds or unsatisfiable ranges return `416 Range Not Satisfiable` with `Content-Range: bytes */total`. Overflowing `last` (with valid `first`) or overflowing `suffix` clamps to EOF (`u64::MAX` -> `206` on non-empty objects, `416` on empty objects) per RFC 9110 §14.1.2 and `verification/ByteRange.lean`; overflowing `first` returns `416`. Malformed `Range` syntax, unsupported units, and multi-range requests are ignored and return `200` full content.

3. **Metadata Engine (`soko-storage`)**
   - Persistent store: `redb` (`storage/metadata.db`) providing ACID transactions without external database daemons.
   - In-memory index: loaded at startup into a concurrent map (`DashMap<(Bucket, Key), Arc<ObjectMeta>>`), eliminating disk or DB queries on every `GET`/`HEAD`.
   - `ObjectMeta` contains: `location` (immutable blob ID or packed segment `(segment_id, offset, length)`), `size`, `etag`, `last_modified`, `content_type`, `generation` (monotonic version for safe concurrent reads during overwrite/GC), and optional user metadata headers.
   - Because `ListObjectsV2` is not read-hot-path critical, prefix listing can scan `redb`'s B-tree range directly rather than maintaining a secondary sorted in-memory index.

4. **Read Engine & Caching Hierarchy (`PlatformIo`)**
   - **First-Class Host Targets**: Both **macOS (Darwin/APFS)** and **Linux (ext4/XFS/btrfs/NVMe)** are first-class host platforms with OS-specific disk/I/O optimizations (`PlatformIo`).
   - **L1 (Application Memory)**: Metadata index (`ObjectMeta`), immutable-keyed FD LRU cache (`moka` inside `FdProvider`, budgeted against `RLIMIT_NOFILE` with `FdPermit` admission control and cache invalidation on GC/compaction unlink), and an opt-in hard-byte-bounded L1 tail/footer slice cache (Phase 3, disabled by default with `--tail-cache-bytes 0` and `--tail-cache-max-slice 262144`, `moka` paired with synchronous pre-allocation byte admission covering resident and in-flight fills and a per-fill guard `<= min(tail_cache_max_slice, tail_cache_bytes, inline_read_threshold, 16 MiB)`, keyed strictly by immutable `(FileKey, phys_offset, len)` and evaluated strictly after authentication, `PinnedObject` resolution, cross-bucket derivative provenance checks, and RFC 9110 conditional/range evaluation; unadmitted or oversized misses bypass cleanly to bounded streaming or `sendfile`).
   - **L2 (OS Page Cache / macOS Unified Buffer Cache)**: Primary cache for object bytes. `soko` avoids duplicating object payloads in a large custom user-space cache to prevent double-caching memory pressure.
   - **L3 (Local Filesystem / NVMe)**: Immutable object files and packed segment files.
   - **Transfer & Disk Optimization Path**:
     - `ReadBackend` (`--io-engine auto|pread|io_uring`, default `auto`): portable `pread`/`preadv` baseline via `rustix` (safe for concurrent reads on a shared FD) into bounded pooled buffers streamed to Hyper with single-block `Bytes` fast path (`<= inline_read_threshold`), plus a feature- and runtime-gated Linux `io_uring` batched positioned-read backend (Cargo feature `io-uring` strictly gated on `target_os = "linux"`; enforces explicit per-batch `<= sq_capacity` admission routing oversized batches to `pread`, an exclusive process-wide `ProcessIoUringSlot` admission state `Available | Active | Retired` acquired before any driver construction or probing on every construction path, held through the active backend lifetime, released to `Available` only on clean closure, and permanently set to `Retired` on unsettled retirement, plus strict park-before-replenish whole-batch retention into `RETIRED_URING_SINK` on any untrusted unwind/panic or settlement failure before allocating replacements or waking pool/FD waiters; startup verifies both ring setup and a real bounded positioned `READ` completion through the runtime ring before accepting requests; `auto` uses `pread` on macOS and falls back to `pread` on Linux when uncompiled, startup probe fails, or the exclusive process slot is `Active`/`Retired`; explicit `--io-engine io_uring` exits with code `2` when unsupported, busy, or retired).
     - Zero-copy path (Phase 2, `--zero-copy auto|off`, eligible plaintext HTTP/1.1): Linux `sendfile()` (+ `TCP_CORK`) and macOS BSD `sendfile()` (completing the response header via an explicit write loop with `TCP_NOPUSH` coalescing before invoking bounded `sendfile(..., NULL, 0)` to avoid XNU's short-header-then-file-interleave hazard, while bypassing `sendfile` for `0`-byte bodies). When the opt-in L1 tail cache is enabled and a slice is tail-cache-eligible, `fast_read` serves warm hits directly from L1 RAM (zero disk syscalls) and populates admitted misses via `ReadBackend`; unadmitted misses, oversized/ineligible slices, and disabled tail-cache mode retain the unchanged `sendfile()` fast path. User-space TLS (`rustls`), HTTP/2, and `--zero-copy off` always use Hyper-managed `ReadBackend` streaming.
     - Advisory OS read-ahead & cache hints (Phase 3, `--read-hint auto|sequential|random|off`, default `auto`): Linux `posix_fadvise` (`SEQUENTIAL`/`RANDOM`/`WILLNEED`) plus `O_NOATIME` on read opens with graceful `EPERM` fallback; macOS `fcntl(F_RDAHEAD)` and `fcntl(F_RDADVISE)` for bounded range prefetch; all hints strictly advisory and never fail reads on unsupported filesystems.
     - OS-specific disk primitives: Linux `fdatasync`/`fsync`, `fallocate(FALLOC_FL_KEEP_SIZE)`, `FICLONE`/`copy_file_range` (whole-file same-FS `CopyObject`), `posix_fadvise(DONTNEED)` for cold writes and compaction; macOS `F_FULLFSYNC`/`F_BARRIERFSYNC`, `F_PREALLOCATE`, APFS `clonefile(2)`/`clonefileat`, and `F_NOCACHE` for cold writes and compaction.

5. **Hybrid Storage Engine**
   - **Immutable Blobs (`size >= packed_threshold_bytes`, or `packed_threshold_bytes == 0`)**: Stored under `storage/objects/<h0>/<object-id>` (1-level 256-shard fanout `00..ff` with permanently pinned directory FDs for `*at` syscalls, 32-char lowercase hex safe on case-insensitive APFS), written to `storage/tmp/` (with best-effort preallocation when length is known), synced via `PlatformIo`, atomically renamed via `renameat`, and published under a serialized `redb` -> `DashMap` lock. Readers acquire a `LocationLease` pin at lookup time (before opening an FD); superseded blobs are unlinked and evicted from the FD cache only once unreferenced and all reader leases drop.
   - **Packed Object Storage (`size < packed_threshold_bytes`, default `1 MiB` in `soko-server serve`, `0` disables)**: Small objects are appended with a self-describing CRC32C record header and synced to segment files (`storage/segments/seg-00000001.dat`, with `segments_dir_fd` synced on segment creation) before metadata commit. Metadata stores `(segment_id, offset, length)` with `offset` pointing to the raw payload start. Startup first runs a non-destructive preflight validating every committed `ObjectLocation::Packed` reference against `SEGMENTS` and on-disk segment files (failing fast and preserving all files untouched on missing/retired/out-of-bounds/short segment references), and only then truncates valid trailing uncommitted bytes and unlinks genuinely unreferenced retired/orphan segments. Online background compaction and offline `soko-server compact` read sealed/eligible segments with `F_NOCACHE`/`DONTNEED`, write and sync replacement segments, relocate unmodified `(generation, location)` entries in a single `redb` batch + `DashMap` update, and retire old segments only after reader leases drain. `soko-server verify` validates both blobs and packed segment bounds/headers/CRC32C checksums without mutating disk state.
   - Detailed design: see [design-storage-engine.md](./design-storage-engine.md).

6. **Derivative / Preview Pipeline (Optional, Non-Mutating, Phase 2)**
   - **Opt-in & Strictly Non-Mutating**: Disabled by default (`--derivatives-enabled` / `[derivatives] enabled = true`). Uploaded originals are never modified in place (preserving strict S3 ETag, size, and byte-for-byte immutability).
   - **Target Namespace, Trusted Ownership, and Atomic Collision Guard**:
     - Generated artifacts are published asynchronously into either a configured dedicated derived bucket (`--derivatives-bucket <bucket>`, key `<src_bucket>/<src_key>/<artifact>`) or a same-bucket reserved prefix (`--derivatives-prefix`, default `_soko_derived/`, key `<prefix><src_key>/<artifact>`).
     - Worker ownership is recorded in an **internal, storage-trusted metadata field** on `ObjectMeta` (`derived_source: Option<DerivedSource { src_bucket, src_bucket_id, src_key, src_generation }>`, defaulted to `None` for CBOR compatibility), where `src_bucket_id: [u8; 16]` binds provenance to the **exact source bucket instance** created by `create_bucket` (each bucket creation allocates a fresh non-zero random 128-bit `BucketMeta.bucket_id`, with `[0u8; 16]` serde default for legacy Phase 1 records so recreating a deleted bucket under the same name always produces a distinct `bucket_id` without blocking ordinary bucket recreation). **One-Time Durable Upgrade Assignment for Existing Phase 1 Buckets**: During normal writable startup (`StorageEngine::open`, never during read-only `soko-server verify`) AND defensively via a serialized writable `ensure_bucket_id(src_bucket)` transaction before any cross-bucket derivative job binds provenance, any existing bucket row whose decoded `bucket_id == [0u8; 16]` is assigned a single durable non-zero random 128-bit `bucket_id` once (preserving `created_at`, `public_read`, and all existing bucket objects untouched; established non-zero IDs are never reassigned). If assignment fails or the source bucket is missing, the derivative job fails closed and skips publication (never binding a zero ID). S3 HTTP write APIs (`PutObject`, `CopyObject`, `CompleteMultipartUpload`) and GraphQL `putObject` ALWAYS persist `derived_source = None`; client-supplied `x-amz-meta-*` headers (including any `x-amz-meta-soko-derived` header) are **never** trusted as proof of worker ownership.
     - **Atomic Destination & Live-Instance Precondition (Packed and Blob, Including Vacant Keys)**: Under the serialized `publication` lock and inside the same `redb` write transaction, BOTH packed (`put_packed`) and blob (`publish_blob_with_derived`) derivative publication MUST unconditionally validate — **including when publishing to a vacant destination key** — that: (1) `derived_source.src_bucket_id != [0u8; 16]` and `expected_dst_bucket_id != [0u8; 16]`, (2) the live `src_bucket` row still exists with `live_src_bucket.bucket_id == derived_source.src_bucket_id`, AND (3) the live `dst_bucket` row still exists with `live_dst_bucket.bucket_id == expected_dst_bucket_id` (captured when the worker validated same-bucket identity or dedicated-bucket audience containment). Only if those live-instance checks pass may publication proceed when either (a) no object exists at that destination key, or (b) the existing destination object carries trusted `derived_source = Some(prev)` for the same `(src_bucket, src_key)` where either `(prev.src_bucket_id == job.src_bucket_id && prev.src_generation <= job.src_generation)` (in-instance refresh) or `prev.src_bucket_id` is stale (does not match any live `src_bucket` instance, allowing a replacement bucket's new upload to replace an orphaned inaccessible worker artifact without ever touching ordinary objects). If an ordinary object (`derived_source = None`) already exists at the destination key or either bucket instance changed/disappeared, publication is rejected with a warning log and the destination bucket and any existing ordinary object (bytes and `ETag`) remain untouched.
     - **Recursion Guard**: Never enqueue derivative jobs for objects written to `target_bucket`, under the configured `prefix` (when in same-bucket mode), or published with internal `derived_source.is_some()`.
   - **Source-to-Destination Read-Audience Containment (Fail-Closed at Publication AND Serving)**:
     - In same-bucket reserved-prefix mode, derived objects reside in `<src_bucket>` and inherit the exact bucket `public_read` flag and per-key `BucketScope` read audience of the source.
     - In dedicated derived bucket mode (`--derivatives-bucket <dst_bucket>`), before publishing derivatives for `<src_bucket>` into `<dst_bucket>`, the worker enforces a fail-closed bucket-level audience containment check against `ServerConfig` and `BucketMeta`: (1) `<dst_bucket>` must exist; (2) if `<dst_bucket>` is publicly readable (`config.public_read || dst_bucket.public_read`) while `<src_bucket>` is private (`!config.public_read && !src_bucket.public_read`), publication is forbidden; and (3) every configured access key in `ServerConfig.keys` with `can_read == true` whose `BucketScope` permits `<dst_bucket>` MUST also be permitted to read `<src_bucket>`. If `<dst_bucket>`'s effective read audience is broader than `<src_bucket>`'s, publication fails closed (skipped with a security warning log, leaving the source untouched).
     - **Unconditional Source-Instance-Aware Read/Copy/List Protection for Persisted Cross-Bucket Derivatives**: Because credentials, key `BucketScope` allowlists, `public_read` flags, bucket lifecycles (delete + recreate under the same name), or `--derivatives-enabled` can change across server restarts after derivatives have already been persisted, `soko-server` **always** enforces trusted provenance authorization on reads and listings — even when `--derivatives-enabled=false`. Whenever `GetObject`, `HeadObject`, or the source read of `CopyObject` resolves a pinned object whose trusted internal `ObjectMeta.derived_source` is `Some(DerivedSource { src_bucket, src_bucket_id, .. })` with `src_bucket != target_bucket` — on both Hyper `pread` and `sendfile` fast-path handlers, before evaluating conditionals (`304`/`412`) or emitting object headers (`ETag`/`Last-Modified`) — `soko-server` requires ALL of: (1) normal authorization on `target_bucket`, (2) `src_bucket` currently exists AND `current_src_bucket_meta.bucket_id == src_bucket_id` with `src_bucket_id != [0u8; 16]` (binding strictly to the original source bucket instance so deleting and recreating a bucket with the same name never reauthorizes stale derivatives), AND (3) `authorize_server(src_public_read, sig_valid, key, src_bucket, S3Op::GetObject) == Allow` against that verified `src_bucket` instance. Any missing source bucket, mismatched/stale `bucket_id`, or unauthorized principal fails closed with `403 AccessDenied`. Likewise, for `ListObjectsV2` on `target_bucket`, after normal destination `LIST` authorization, every entry carrying trusted cross-bucket `ObjectMeta.derived_source` (`src_bucket != target_bucket`) is checked against the same live `src_bucket` instance (`bucket_id` match, non-zero) and caller source-bucket `READ` authorization (`S3Op::GetObject`); unauthorized or stale cross-bucket derivatives are omitted **before** delimiter grouping (`CommonPrefixes`), `max-keys` counting, and `NextContinuationToken` generation so their keys, metadata (`ETag`/`size`/`last_modified`), derivative-only prefixes, and continuation tokens are never disclosed (even when `--derivatives-enabled=false` or after source bucket delete/recreate/access changes). Ordinary objects (`derived_source = None`) and same-bucket derivatives (`src_bucket == target_bucket`) retain unchanged Phase 1 bucket authorization and listing semantics.
   - **Supported Phase 2 Artifacts**:
     - **Images** (JPEG/PNG/WebP): aspect-ratio-preserving WebP thumbnails (`thumb_<size>.webp`, default sizes `256, 512, 1024`, `Content-Type: image/webp`), subject to bounded source byte size and pixel dimension limits; fallback extension detection on `application/octet-stream` MUST require a literal `.` separator (`rsplit_once('.')`) so extensionless keys named `"png"`/`"pdf"` are not misclassified.
     - **PDFs**: optional linearized PDF (`linearized.pdf`, `Content-Type: application/pdf`) produced via an isolated `qpdf --linearize` subprocess (no shell interpolation, explicit timeout, private temp files, and bounded output file size check `<= 2 * max_source_bytes` before reading into RAM to prevent PDF-expansion OOM) with graceful fallback (log warning, leave original intact) when `qpdf` is absent or fails. PDF page-rasterization cover previews are out of scope for Phase 2.
   - **Bounded Non-Blocking Execution & End-to-End TOCTOU-Free Instance Binding**: Enqueued onto a bounded async channel after original commit (`try_send` drops with warning if saturated so `PUT` latency is never blocked). Workers MUST bind the source via `ensure_bucket_id(src_bucket)` + `get_pinned_with_bucket(src_bucket, src_key)` (requiring `BucketReadSnapshot::Present { bucket: src_bucket_meta, object: Some(pinned) }` with non-zero `src_bucket_id` and `pinned.meta.generation == job.generation`, skipping cleanly on `MissingBucket` or absent/stale object), capture the non-zero `expected_dst_bucket_id` (`src_bucket_meta.bucket_id` in same-bucket mode, or the live `dst_bucket_meta.bucket_id` inspected during the dedicated-bucket audience-containment check), and pass both `(derived_source, expected_dst_bucket_id)` to `put_packed` / `publish_blob_with_derived` so the serialized commit transaction re-verifies both live source and live destination `bucket_id`s (even on a vacant destination key) before publishing. Deleting and recreating either `src_bucket` or `dst_bucket` after worker pin or audience validation therefore fails closed on both packed and blob paths.
   - Already-compressed media (JPEG, PNG, WebP, PDF) is stored uncompressed at the storage layer to preserve direct byte-range addressing and avoid wasted CPU.

7. **GraphQL HTTP Endpoint (`POST /graphql`)**
   - Served on the primary S3 HTTP/HTTPS listener (`--listen`) for exact `POST /graphql` with no query string (bypassing `fast_read` cleanly into Hyper and maintaining zero collision with S3 routes, including a bucket named `graphql`).
   - Reuses the shared zero-dependency Sans I/O GraphQL lexer/parser from `soko-s3-core::graphql`, SigV4 authentication (`verify_and_lookup_key`, covering static keys and `soko-auth` SQLite dynamic keys, plus body digest verification), operation-level mutation gating, per-resolver `authorize_server` capability/bucket-scope checks, cross-bucket derivative provenance filtering, mounted adapter dispatch, and bounded inline object content (`--graphql-max-object-bytes`, default `4 MiB`, with UTF-8/base64 encoding and `offset`/`length` slicing).
   - Detailed design: see [design-graphql.md](./design-graphql.md).

---

## Client Architecture (`soko-client`, `soko`, `soko-reader`)

`soko-client` is designed as a standalone S3-compatible and GraphQL client stack useful against both `soko-server` and any S3-compatible endpoint (AWS S3, MinIO, R2, RustFS).

```text
┌──────────────────────────────────────────────────────────┐
│ Client CLIs (bin: soko [R/W], bin: soko-reader [RO])     │
│  - soko-reader: get/cat/head/ls/presign(GET|HEAD)/bench  │
│                 + gql read & read-only query             │
│  - soko: all soko-reader ops + put/rm/mb/rb/presign(RW)  │
│          + gql write & raw mutation                      │
└──────────────────────────┬───────────────────────────────┘
                           ▼
┌──────────────────────────────────────────────────────────┐
│ soko-client Async SDK (lib: soko_client)                 │
│  - Tokio + Hyper Transport (HTTP/1.1 & HTTP/2 pooling)   │
│  - Parallel Range Reader & Vectored File Writer (pwrite) │
│  - Streaming Reader & Prefetching (Parquet/PDF tails)    │
│  - Conditional ETag Cache (If-None-Match -> 304)         │
│  - Concurrent Multipart Uploader & Retry/Backoff         │
│  - Typed & Raw GraphQL Client + ReadOnlyClient Facade    │
└──────────────────────────┬───────────────────────────────┘
                           ▼
┌──────────────────────────────────────────────────────────┐
│ soko-s3-core (Sans I/O Protocol Core)                    │
│  - Zero async runtime dependency, minimal crates         │
│  - AWS SigV4 Signer & Presigned URL Builder              │
│  - S3 Request Builders & XML Response/Error Parsers      │
│  - Range Partitioner & Retry Classifier                  │
│  - GraphQL Lexer, AST Parser & Read-Only Validator       │
└──────────────────────────────────────────────────────────┘
```

Detailed design: see [design-soko-client.md](./design-soko-client.md) and [design-graphql.md](./design-graphql.md).

---

## Formal Verification Strategy (Lean 4)

Critical mathematical and state-transition invariants are specified and machine-checked in Lean 4 under `verification/*.lean` (every file verified via `mise exec -- lean -DwarningAsError=true -- <file>` with zero `sorry` and zero custom axioms; `verification/aeneas/` is an optional external starter proof outside `verification/*.lean`). Rust unit/property/integration tests enforce the parsing, checked integer conversion, crash-fault, and HTTP framing boundaries connecting Rust code to these models.

| Module | Invariants Proven |
|--------|-------------------|
| `verification/ByteRange.lean` | RFC 9110 single-range resolution (`bytes=start-end`, `bytes=start-`, `bytes=-suffix`) always produces `start <= end < size`, positive length `end - start + 1 <= size`, full-object identity for `bytes=0-`, clamps large `last`/`suffix` to EOF (`resolveRange_suffix_clamps`), and rejects empty objects / out-of-bounds / inverted / zero-suffix ranges (`416`) |
| `verification/StorageEngine.lean` | Packed append transition with 40-byte header footprint (`40 + length`, `liveBytes <= committedLen`) establishing segment bounds and pairwise disjointness; reader-pinned immutable overwrite transition preserving exact byte reads for active readers; unpinned reclamation preserving pinned locations; same-generation compaction read-equivalence and `liveBytes <= committedLen` preservation; full FD budget & `reserve` partitioning (`258 + fdCacheCap + maxConcurrentReads + fixedReserve + maxWriteMaintenanceFds + maxConnections <= rlimitNofile`, with `fixedReserve = 16` accounting for `1` active `io_uring` ring FD + `1` process-wide one-time retirement FD slot); single-block dispatch length bounds; Phase 3 L1 tail/footer cache immutable-key soundness (overwrites allocate a fresh physical `locId` so cached `(locId, offset, len)` never serves stale bytes), tail-eligibility bounds, and synchronous `accountedBytes <= tailCacheBytes` budget preservation; Phase 2 Darwin header-first `sendfile` framing state machine (`headerRemaining == 0` before `sendfile`, `requested > 0` / 0-byte bypass, exact `sent <= requested` consumption, keep-alive iff `headerRemaining == 0 && fileRemaining == 0`, premature-EOF fatal close) |
| `verification/Conditional.lean` | RFC 9110 conditional evaluation with strong `If-Match`, weak `If-None-Match`, ETag lists, `*` on existing and missing objects, date-header precedence, isolated `If-Match` soundness for version-pinned `GET`, and `If-Range` evaluation (`evalIfRange`: strong-ETag match -> `applyRange`, weak/mismatched ETag -> `fullObject200`, conservative HTTP-date fallback when `dateIsStrong = false`, exact strong-date match when `dateIsStrong = true`) |
| `verification/AuthCapability.lean` | Sans I/O coarse capability authorization aligned with `soko-s3-core` (`ListBuckets` requires `LIST` + result filtering by `BucketScope`, invalid signatures denied on non-public requests, `public_read` permits only `READ`, `CopyObject` dual-bucket checks, read-only keys cannot mutate/list/admin, SDK guardrail check); bucket-instance-bound read/copy authorization (`pinnedBucketId == authBucketId` and non-zero, rejecting stale `public_read` decisions after bucket replacement); Phase 2 derivative commit-time live-instance preconditions (`liveSrcBucketId == derived.srcBucketId && liveDstBucketId == expectedDstBucketId`, both non-zero, enforced unconditionally including vacant destination keys) and cross-bucket provenance authorization (`DerivedSource { srcBucket, srcBucketId }`, non-zero `bucketId` enforcement, stale/recreated bucket-instance rejection, `ListObjectsV2` pre-grouping filtering omitting unauthorized/stale cross-bucket entries, and dedicated-bucket audience containment `dstAudience ⊆ srcAudience`) |
| `verification/ClientRangePlan.lean` | `soko-client` parallel range tiling covers `[start, stop]` with non-empty, disjoint, contiguous chunks; given an endpoint honoring strong ETag immutability, validated `206` chunk assembly and coalesced range slicing (including contained/duplicate intervals) recover exact bytes of one pinned representation (staging-file atomicity is enforced in Rust) |

---

## Phased Delivery Roadmap

Following the benchmark-first priority order:

1. **Phase 1 (Core Read-Optimized MVP — Complete)**:
   - `soko-s3-core` (Sans I/O SigV4 signing & verification, presigned URLs, RFC 9110 Range, conditionals, XML codecs, coarse capability auth, client range planning/coalescing).
   - `soko-storage` (immutable blob files with 258 pinned DirFDs, `redb` + `DashMap` serialized publication, reader-pinned `LocationLease`, `FdPermit` admission control with `FdProvider` seam, `PlatformIo` portable `pread` + OS durability baseline; `packed_threshold_bytes = 0` with `ObjectLocation::Packed` seam preserved).
   - `soko-server` (Hyper/Tokio HTTP/1.1 Keep-Alive S3 server implementing all Phase 1 bucket/object/multipart/copy/batch-delete endpoints, SigV4 + presigned URLs, Range GET `206`/`416`, conditionals `304`/`412`, ETag, and `soko` CLI).
   - `soko-client` (async Tokio/Hyper SDK with pluggable `AsyncTransport`, capability guardrails + `ReadOnlyClient`, ETag-pinned parallel range downloader, `AsyncObjectReader`, opt-in `CachedClient`, multipart uploader, and `soko-client` CLI).
2. **Phase 2 (Read Acceleration — Complete)**:
   - `moka` immutable-keyed FD LRU cache inside `FdProvider` with strict `RLIMIT_NOFILE` budget, `FdPermit` admission control, and cache invalidation on unlink.
   - Packed Object Storage (`--packed-threshold`, default `1 MiB`, `0` disables) with CRC32C record headers, segment sync + `segments_dir_fd` sync, startup truncation/fail-fast verification, online & offline `soko compact` with `F_NOCACHE`/`DONTNEED` and reader-pinned lease draining, and `soko verify` packed segment validation.
   - OS `sendfile()` zero-copy fast path (`--zero-copy auto|off`) on eligible plaintext HTTP/1.1 connections (macOS explicit header write loop with `TCP_NOPUSH` + bounded BSD `sendfile(..., NULL, 0)` & 0-byte bypass, Linux `sendfile` + `TCP_CORK`, blocking I/O pool execution, exclusive connection framing with keep-alive reuse after exact completion and mid-body close-on-error).
   - Built-in `rustls` TLS (`--tls-cert`, `--tls-key`) + HTTP/2 (`h2` ALPN, `:authority` normalization, `is_tls = true`) on `soko-server`, and `rustls` HTTPS + HTTP/2 + custom `--ca-cert` support on `soko-client`.
   - `PlatformIo` fast whole-file same-FS `CopyObject` (`clonefile`/`clonefileat` on macOS, `FICLONE`/`copy_file_range` on Linux, streaming fallback) and best-effort preallocation (`F_PREALLOCATE` / `fallocate`).
   - Optional non-mutating derivative worker (dedicated derived bucket or reserved prefix, WebP thumbnails, optional `qpdf --linearize` hook with graceful fallback).
3. **Phase 3 (Extreme NVMe Scaling — Complete)**:
   - Opt-in byte-weighted L1 tail/footer slice cache in `soko-storage` (`moka`, disabled by default with `--tail-cache-bytes 0`, `--tail-cache-max-slice 262144`, keyed strictly by immutable `(FileKey, phys_offset, len)` with zero-syscall hits on both Hyper `pread` and plaintext `fast_read` paths while preserving auth, cross-bucket provenance, conditional, and ETag invariants).
   - Advisory OS read-ahead and cache-hint tuning in `PlatformIo` (`--read-hint auto|sequential|random|off`, default `auto`: Linux `posix_fadvise` `SEQUENTIAL`/`RANDOM`/`WILLNEED` + `O_NOATIME` with `EPERM` fallback; macOS `fcntl(F_RDAHEAD)` + `fcntl(F_RDADVISE)` bounded range prefetch; strictly advisory).
   - Feature- and runtime-gated Linux `io_uring` batched positioned-read backend behind a `ReadBackend` abstraction (`--io-engine auto|pread|io_uring`, default `auto`; Cargo feature `io-uring` gated on `target_os = "linux"`; clean exit code `2` when explicit `io_uring` is unsupported).
   - Enhanced `soko-client bench-read` workload profiles (`--profile sequential|range|tail`, `--tail-bytes <n>`) reporting throughput MB/s, ops/s, and p50/p95/p99 latency in text and `--json` formats.
4. **Full Audit Remediation, Security Hardening & Formal Verification Expansion (Current Target)**:
   - End-to-end remediation of all verified spec-to-implementation drifts, concurrency/cancellation/unsafe-code soundness bugs, dependency security advisories (`quick-xml >= 0.41`, replacing unmaintained `rustls-pemfile` with `rustls-pki-types`, updating yanked `pin-project-lite`), Lean 4 Phase 2/3 theorem expansion with Rust-to-Lean boundary regression tests, module splitting (`ops_object.rs` and test files kept strictly `< 1000` lines), and `README.md` update to reflect Phases 1-3 and verified behavior accurately.

---

## Related Documents

- [GraphQL API & CLI Split Design](./design-graphql.md)
- [Storage Engine Design](./design-storage-engine.md)
- [soko-client Design](./design-soko-client.md)
- [Web GUI, SQLite Auth & Storage Adapters Design](./design-gui-auth-adapters.md)
- [CLI Command Design](./command.md)
- [Design Notes & Research](./notes.md)
- [External References](../references/README.md)
- [Pending User Questions](../user-qa/README.md)
