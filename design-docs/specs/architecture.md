# Architecture Design

This document defines the system architecture for `soko`, a self-hosted, single-node, S3-compatible object/file storage server optimized for file reads, and `soko-client`, its companion Sans I/O + async S3 client SDK and CLI.

## Overview

`soko` exposes an S3-compatible HTTP API over a read-optimized local storage engine. Because S3 compatibility governs the external wire protocol rather than internal disk layout, `soko` trades away distributed storage complexity (consensus, replication, erasure coding) and search/query indexing in favor of minimal-overhead, high-throughput file reads for workloads such as images, PDFs, Parquet files, and static binary artifacts.

`soko-client` follows a layered architecture inspired by `shiguredo/s3-rs`: a minimal-dependency, runtime-agnostic Sans I/O protocol core (`soko-s3-core`) paired with a Tokio-based async SDK (`soko-client`) and CLI optimized for parallel ranged reads, streaming, and HTTP cache revalidation.

### Goals and Non-Goals

| Category | Scope |
|----------|-------|
| **Goals** | Self-hosted single-node S3-compatible server; fast `GET` / `HEAD` / `Range GET`; low-copy or zero-copy read paths; RAM-resident metadata index backed by `redb`; immutable object storage with optional packed storage for small objects; HTTP caching (`ETag`, `If-None-Match`, `If-Match`, `Keep-Alive`); optional non-mutating derivative generation (thumbnails, linearized PDFs); Sans I/O + async `soko-client` SDK and CLI |
| **Non-Goals** | Full-text, tag, or secondary-index search optimization; distributed replication, sharding, or Raft/Paxos consensus; erasure coding; IAM policy engine beyond static SigV4 access keys and bucket-level policies; transparent mutation of uploaded objects |

---

## Workspace Structure

The repository is structured as a **pure virtual Cargo workspace** (removing the placeholder root `src/lib.rs` and `src/main.rs`) with `resolver = "3"`, shared `[workspace.package]` metadata (Rust edition 2024), and shared `[workspace.dependencies]`:

```text
soko/
├── Cargo.toml                  # Virtual workspace root (members = ["crates/*"])
├── mise.toml                   # Workspace tasks (build/test/clippy/fmt/verify:lean)
├── crates/
│   ├── soko-s3-core/           # Sans I/O S3 protocol, SigV4, Range parser, XML codecs
│   ├── soko-storage/           # Metadata engine (redb + DashMap), immutable & packed storage, FD seam
│   ├── soko-server/            # Hyper/Tokio S3 HTTP server, soko binary (bin: soko)
│   └── soko-client/            # Async S3 SDK (lib: soko_client) + CLI binary (bin: soko-client)
├── design-docs/                # Architecture, CLI, notes, references, user-qa
├── impl-plans/                 # Implementation plans
└── verification/               # Lean 4 formal specifications and proofs
```

Using a virtual workspace avoids binary-name collisions on `soko`, ensures root Cargo commands (`cargo build`, `cargo nextest run`, `cargo clippy --all-targets`, `cargo fmt`) cover all four crates by default, and aligns `mise.toml` (`[tasks.run]` targets `cargo run --bin soko`). Sharing `soko-s3-core` guarantees identical SigV4 canonicalization, RFC 9110 `Range` semantics, ETag formatting, and bucket/key validation across both server and client.

---

## Server Architecture (`soko`)

### High-Level Request Flow

```text
Client (DuckDB / PDF.js / Browser / soko-client / AWS SDK)
   │  HTTP/1.1 Keep-Alive (or HTTP/2 via reverse proxy / TLS)
   ▼
┌─────────────────────────────────────────────────────────────┐
│ HTTP & S3 Protocol Layer (hyper + tokio)                    │
│  - SigV4 Auth & Presigned URL Verification                  │
│  - Path-style & Virtual-host-style Routing                  │
│  - Range Header & Conditional Request (ETag/IMS) Evaluation │
└──────────────────────────┬──────────────────────────────────┘
                           ▼
┌─────────────────────────────────────────────────────────────┐
│ In-Memory Metadata Index (DashMap / ArcSwap)                │
│  - Bucket/Key -> ObjectMeta (location, size, etag, mtime)   │
│  - Backed by redb (metadata.db) for crash-safe persistence  │
└──────────────────────────┬──────────────────────────────────┘
                           ▼
┌─────────────────────────────────────────────────────────────┐
│ Read Engine & Storage Backend                               │
│  - FD LRU Cache (moka)                                      │
│  - Fast Path: sendfile() (Linux plain HTTP / kTLS)          │
│  - Portable Path: pread() streaming chunks (macOS / TLS)    │
│  - Small Objects (< threshold): Packed Segment Files (P2)   │
│  - Large Objects (>= threshold): Immutable Blob Files       │
│  - Optional L1 Tail/Footer Cache (hot Parquet footers)      │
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

2. **HTTP, S3 API, and Coarse Capability Auth Layer (`soko-server` + `soko-s3-core`)**
   - Built on `hyper` + `tokio` with HTTP/1.1 Keep-Alive enabled by default and configurable connection/concurrency limits.
   - **Routing (`PathStyle` vs `VirtualHost`)**: Optional configured `virtual_host_domains` (`--domain <host>`, empty by default). When the request `Host` (stripping optional `:port`) matches `<bucket>.<domain>` for a valid bucket label, route as virtual-host style (`bucket`, percent-decoded key without leading `/`); otherwise route as path-style (`/` -> `ListBuckets`, `/<bucket>` -> bucket ops, `/<bucket>/<key>` -> object ops). SigV4 canonical URI verification binds to the exact raw request target path and resolved `(bucket, key)` without path-normalization drift.
   - **Phase 1 S3 HTTP Dispatch Matrix**:
     - Bucket: `GET /` (`ListBuckets`), `HEAD /<bucket>` (`HeadBucket`), `PUT /<bucket>` (`CreateBucket`), `DELETE /<bucket>` (`DeleteBucket`), `GET /<bucket>?list-type=2` (and `GET /<bucket>` without conflicting subresource -> `ListObjectsV2` with `prefix`, `delimiter`, `max-keys`, `continuation-token`, `start-after`).
     - Object Read: `GET /<bucket>/<key>` (`GetObject`, full and single-range `Range: bytes=...`), `HEAD /<bucket>/<key>` (`HeadObject`), conditional headers (`If-Match`, `If-None-Match`, `If-Modified-Since`, `If-Unmodified-Since`, `If-Range`).
     - Object Write: `PUT /<bucket>/<key>` (`PutObject`; or `CopyObject` when `x-amz-copy-source` is present), `DELETE /<bucket>/<key>` (`DeleteObject`), `POST /<bucket>?delete` (`DeleteObjects` batch XML delete, up to 1000 keys), Multipart Upload (`POST /<bucket>/<key>?uploads` `CreateMultipartUpload`, `PUT /<bucket>/<key>?partNumber=<n>&uploadId=<id>` `UploadPart`, `POST /<bucket>/<key>?uploadId=<id>` `CompleteMultipartUpload`, `DELETE /<bucket>/<key>?uploadId=<id>` `AbortMultipartUpload`).
   - **ETag & Error Wire Contract**:
     - Single-part `PutObject` ETag: quoted lowercase hex MD5 (`"<32-hex>"`). Multipart `CompleteMultipartUpload` ETag: `"<md5-of-raw-part-md5-bytes>-<part-count>"`. Both are treated as strong ETags.
     - For responses that permit a message body (non-`HEAD` requests), S3 errors return standard XML `<Error><Code>...</Code><Message>...</Message><Resource>...</Resource><RequestId>...</RequestId></Error>` with `x-amz-request-id`.
     - For all `HEAD` requests (`HeadObject`, `HeadBucket`), responses carry **zero wire body bytes** on both success and error outcomes (RFC 9110 §9.3.2), returning the appropriate HTTP status (`200`, `304`, `400`, `403`, `404`, `412`, `500`, etc.) and headers (`x-amz-request-id`, and `ETag`/`Last-Modified` on `200`/`304`) so HTTP/1.1 Keep-Alive framing is never corrupted.
   - **Authentication & Coarse Authorization (No AWS IAM, No Per-File Authz)**:
     - AWS Signature Version 4 (`Authorization` header and presigned query URLs) detects forged or tampered requests using constant-time HMAC verification, distinct header vs query time validation, and body digest/streaming verification:
       - **Header-auth time validation**: requires `|now - X-Amz-Date| <= 15 minutes` (`±900s` clock-skew tolerance); rejects outside that window with `403 RequestTimeTooSkewed`.
       - **Presigned query-auth lifetime validation**: validates signed `X-Amz-Date` (`t_signed`) and signed `X-Amz-Expires` (`expires` integer seconds) with `1 <= expires <= 604800` (7-day AWS SigV4 max; out-of-range or malformed values fail with `403 AuthorizationQueryParametersError`). Rejects future-dated URLs when `t_signed > now + 900s` (`403 RequestTimeTooSkewed`) and rejects expired URLs when `now > t_signed + expires` (`403 AccessDenied`, request expired). Valid presigned URLs remain accepted across `[t_signed - 900s, t_signed + expires]` (allowing 15 minutes of future clock skew and the full signed lifetime, not capped to 15 minutes).
     - Static access keys are loaded at startup into an in-memory `HashMap<AccessKeyId, KeyEntry>` containing `(secret_key, caps: Capabilities, buckets: BucketScope)`. Startup with zero keys fails closed (`403 AccessDenied` for all non-public ops).
     - Authorization is a single O(1) bitmask check in RAM (`READ | WRITE | DELETE | LIST | ADMIN`, plus optional coarse bucket allowlist). `DeleteObjects` maps to `DELETE` on the target bucket; `ListBuckets` requires `LIST` and filters returned buckets by `BucketScope::AllowList` when scoped. No AWS IAM policy engine, no ARN evaluation, and no per-file/per-object ACLs.
     - **`CopyObject` dual-bucket check**: independently requires source `READ` + source bucket scope (or `src_public_read`) AND authenticated destination `WRITE` + destination bucket scope.
     - Optional `--public-read` (or per-bucket `public_read`) allows unauthenticated `READ` (`GET`/`HEAD`/`HeadBucket`) for self-hosted static media.
   - Single-range `Range` requests return `206 Partial Content` with exact `Content-Range: bytes start-end/total`, `Content-Length`, `Accept-Ranges: bytes`, and `ETag`. Out-of-bounds or unsatisfiable ranges return `416 Range Not Satisfiable` with `Content-Range: bytes */total`. Malformed `Range` syntax, unsupported units, and multi-range requests are ignored in Phase 1 and return `200` full content.

3. **Metadata Engine (`soko-storage`)**
   - Persistent store: `redb` (`storage/metadata.db`) providing ACID transactions without external database daemons.
   - In-memory index: loaded at startup into a concurrent map (`DashMap<(Bucket, Key), Arc<ObjectMeta>>`), eliminating disk or DB queries on every `GET`/`HEAD`.
   - `ObjectMeta` contains: `location` (immutable blob ID or packed segment `(segment_id, offset, length)`), `size`, `etag`, `last_modified`, `content_type`, `generation` (monotonic version for safe concurrent reads during overwrite/GC), and optional user metadata headers.
   - Because `ListObjectsV2` is not read-hot-path critical, prefix listing can scan `redb`'s B-tree range directly rather than maintaining a secondary sorted in-memory index.

4. **Read Engine & Caching Hierarchy (`PlatformIo`)**
   - **First-Class Host Targets**: Both **macOS (Darwin/APFS)** and **Linux (ext4/XFS/btrfs/NVMe)** are first-class host platforms with OS-specific disk/I/O optimizations (`PlatformIo`).
   - **L1 (Application Memory)**: Metadata index (`ObjectMeta`), immutable-keyed FD LRU cache (`moka`, Phase 2 behind Phase 1 `FdProvider` seam), and an optional bounded tail-slice cache (disabled by default; opt-in for repeated Parquet footer reads).
   - **L2 (OS Page Cache / macOS Unified Buffer Cache)**: Primary cache for object bytes. `soko` avoids duplicating object payloads in a large custom user-space cache to prevent double-caching memory pressure.
   - **L3 (Local Filesystem / NVMe)**: Immutable object files and packed segment files.
   - **Transfer & Disk Optimization Path**:
     - Portable baseline (Phase 1): `pread`/`preadv` via `rustix` (positioned read without mutating file offset, safe for concurrent reads on a shared FD) into bounded pooled buffers streamed to Hyper, with single-block `Bytes` fast path (`<= inline_read_threshold`).
     - Zero-copy path (Phase 2, plain HTTP/1.1): Linux `sendfile()` (+ `TCP_CORK`/`MSG_MORE`, optional `kTLS`) and macOS BSD `sendfile()` with `sf_hdtr` (header + payload in one syscall). The raw `sendfile` path takes exclusive ownership of the HTTP/1.1 connection framing and closes on mid-body error; user-space TLS (`rustls`) and HTTP/2 always use Hyper-managed `pread` streaming.
     - OS-specific disk hints: Linux `posix_fadvise`, `O_NOATIME`, `fallocate`, `copy_file_range`/`FICLONE`, `fdatasync`; macOS `F_RDAHEAD`, `F_RDADVISE`, `F_NOCACHE` (compaction/GC), `F_PREALLOCATE`, APFS `clonefile(2)`, `F_FULLFSYNC`/`F_BARRIERFSYNC`.
     - `io_uring` (Phase 3, Linux): Deferred until NVMe benchmarks demonstrate `pread`/`sendfile` syscall saturation.

5. **Hybrid Storage Engine**
   - **Phase 1 (Baseline)**: Every object is an immutable file under `storage/objects/<h0>/<object-id>` (1-level 256-shard fanout `00..ff` with permanently pinned directory FDs for `*at` syscalls, 32-char lowercase hex safe on case-insensitive APFS), written to `storage/tmp/`, synced via `PlatformIo`, atomically renamed via `renameat`, and published under a serialized `redb` -> `DashMap` lock. Readers acquire a `LocationLease` pin at lookup time (before opening an FD); superseded blobs are unlinked only once unreferenced and all reader leases drop. `packed_threshold_bytes` is fixed at `0` in Phase 1 while preserving `ObjectLocation::Packed` as the Phase 2 seam.
   - **Phase 2 (Packed Object Storage)**: Small objects below `packed_threshold_bytes` (default `1 MiB`, benchmark-tunable) are appended and synced to segment files (`storage/segments/seg-000001.dat`) before metadata commit. Metadata stores `(segment_id, offset, length)`. Background compaction writes and syncs replacement segments, relocates unmodified `(generation, location)` entries in a single `redb` batch + `DashMap` update, and retires old segments only after reader leases drain.
   - Detailed design: see [design-storage-engine.md](./design-storage-engine.md).

6. **Derivative / Preview Pipeline (Optional, Non-Mutating, Phase 2)**
   - Uploaded originals are never modified in place (preserving strict S3 ETag and byte-for-byte compatibility).
   - Optional background worker or explicit hook can generate read-optimized derived objects stored under a configured derived prefix or bucket:
     - Images (JPEG/PNG/WebP): pre-generated WebP thumbnails (e.g., `256px`, `512px`, `1024px`).
     - PDFs: cover/page preview images and linearized PDF (`qpdf --linearize`) for fast first-page byte-range viewing in PDF.js.
   - Already-compressed media (JPEG, PNG, WebP, PDF) is stored uncompressed at the storage layer to preserve direct byte-range addressing and avoid wasted CPU.

---

## Client Architecture (`soko-client`)

`soko-client` is designed as a standalone S3-compatible client stack useful against both `soko` and any S3-compatible endpoint (AWS S3, MinIO, R2, RustFS).

```text
┌──────────────────────────────────────────────────────────┐
│ soko-client CLI (bin: soko-client)                       │
│  - get / cat / head / put / rm / ls / presign / bench    │
└──────────────────────────┬───────────────────────────────┘
                           ▼
┌──────────────────────────────────────────────────────────┐
│ soko-client Async SDK (lib: soko_client)                 │
│  - Tokio + Hyper Transport (HTTP/1.1 & HTTP/2 pooling)   │
│  - Parallel Range Reader & Vectored File Writer (pwrite) │
│  - Streaming Reader & Prefetching (Parquet/PDF tails)    │
│  - Conditional ETag Cache (If-None-Match -> 304)         │
│  - Concurrent Multipart Uploader & Retry/Backoff         │
└──────────────────────────┬───────────────────────────────┘
                           ▼
┌──────────────────────────────────────────────────────────┐
│ soko-s3-core (Sans I/O Protocol Core)                    │
│  - Zero async runtime dependency, minimal crates         │
│  - AWS SigV4 Signer & Presigned URL Builder              │
│  - S3 Request Builders & XML Response/Error Parsers      │
│  - Range Partitioner & Retry Classifier                  │
└──────────────────────────────────────────────────────────┘
```

Detailed design: see [design-soko-client.md](./design-soko-client.md).

---

## Formal Verification Strategy (Lean 4)

Critical mathematical and state-transition invariants are specified and machine-checked in Lean 4 under `verification/` (run via `mise run verify:lean`, `-DwarningAsError=true`). Rust unit/property/integration tests enforce the parsing, checked integer conversion, crash-fault, and HTTP framing boundaries connecting Rust code to these models.

| Module | Invariants Proven |
|--------|-------------------|
| `verification/ByteRange.lean` | RFC 9110 single-range resolution (`bytes=start-end`, `bytes=start-`, `bytes=-suffix`) always produces `start <= end < size`, positive length `end - start + 1 <= size`, full-object identity for `bytes=0-`, and rejects empty objects / out-of-bounds / inverted / zero-suffix ranges (`416`) |
| `verification/StorageEngine.lean` | Packed append transition establishes segment bounds and pairwise disjointness; reader-pinned immutable overwrite transition preserves exact byte reads for active readers; unpinned reclamation preserves pinned locations; compaction preserves read semantics; FD budget arithmetic (under runtime admission control) and single-block dispatch length bounds |
| `verification/Conditional.lean` | RFC 9110 conditional evaluation with strong `If-Match`, weak `If-None-Match`, ETag lists, `*` on existing and missing objects, date-header precedence, and isolated `If-Match` soundness for version-pinned `GET` |
| `verification/AuthCapability.lean` | Sans I/O coarse capability authorization: invalid signatures denied on non-public requests, `public_read` permits only `READ`, `CopyObject` dual-bucket (`src` READ + `dst` WRITE) checks, read-only keys cannot mutate/list/admin, and SDK boolean guardrail check |
| `verification/ClientRangePlan.lean` | `soko-client` parallel range tiling covers `[start, stop]` with non-empty, disjoint, contiguous chunks; given an endpoint honoring strong ETag immutability, validated `206` chunk assembly and coalesced range slicing recover exact bytes of one pinned representation (staging-file atomicity is enforced in Rust) |

---

## Phased Delivery Roadmap

Following the benchmark-first priority order:

1. **Phase 1 (Core Read-Optimized MVP)**:
   - `soko-s3-core` (Sans I/O SigV4 signing & verification, presigned URLs, RFC 9110 Range, conditionals, XML codecs, coarse capability auth, client range planning/coalescing).
   - `soko-storage` (immutable blob files with 258 pinned DirFDs, `redb` + `DashMap` serialized publication, reader-pinned `LocationLease`, `FdPermit` admission control with `FdProvider` seam, `PlatformIo` portable `pread` + OS durability baseline; `packed_threshold_bytes = 0` with `ObjectLocation::Packed` seam preserved).
   - `soko-server` (Hyper/Tokio HTTP/1.1 Keep-Alive S3 server implementing all Phase 1 bucket/object/multipart/copy/batch-delete endpoints, SigV4 + presigned URLs, Range GET `206`/`416`, conditionals `304`/`412`, ETag, and `soko` CLI; built-in `rustls` TLS and `sendfile` zero-copy are deferred to Phase 2).
   - `soko-client` (async Tokio/Hyper SDK with pluggable `AsyncTransport`, capability guardrails + `ReadOnlyClient`, ETag-pinned parallel range downloader, `AsyncObjectReader`, opt-in `CachedClient`, multipart uploader, and `soko-client` CLI).
2. **Phase 2 (Read Acceleration)**: FD LRU cache (`moka` behind `FdProvider`), Linux & macOS `sendfile` zero-copy path, optional built-in `rustls` TLS, optional `soko` derivative worker (WebP thumbnails / linearized PDFs), and Packed Object Storage (`packed_threshold_bytes > 0`) with background compaction.
3. **Phase 3 (Extreme NVMe Scaling, Benchmark-Gated)**: `io_uring` batched read path, `posix_fadvise` tuning, and opt-in L1 Parquet footer cache if profiling proves OS Page Cache + `pread`/`sendfile` is not already network-bound.

---

## Related Documents

- [Storage Engine Design](./design-storage-engine.md)
- [soko-client Design](./design-soko-client.md)
- [CLI Command Design](./command.md)
- [Design Notes & Research](./notes.md)
- [External References](../references/README.md)
- [Pending User Questions](../user-qa/README.md)
