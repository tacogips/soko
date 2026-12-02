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

The repository is planned as a Cargo workspace separating protocol logic, server, and client cleanly:

```text
soko/
├── Cargo.toml                  # Workspace root
├── crates/
│   ├── soko-s3-core/           # Sans I/O S3 protocol, SigV4, Range parser, XML codecs
│   ├── soko-storage/           # Metadata engine (redb + DashMap), immutable & packed storage, FD cache
│   ├── soko-server/            # Hyper/Tokio S3 HTTP server, zero-copy read path, soko binary
│   └── soko-client/            # Async S3 SDK (library) + soko-client CLI binary
├── design-docs/                # Architecture, CLI, notes, references, user-qa
├── impl-plans/                 # Implementation plans
└── verification/               # Lean 4 formal specifications and proofs
```

Sharing `soko-s3-core` guarantees identical SigV4 canonicalization, RFC 9110 `Range` semantics, ETag formatting, and bucket/key validation across both server and client.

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
     - Write actions (`StreamPut { payload_verify: ExactSha256 | StreamingSigV4 | UnsignedPayload, ... }`) carry the required payload verification mode into the async shell. The shell **must** verify the declared SHA-256 digest or streaming SigV4 chunk signature chain before publishing an object or recording a multipart part (`UNSIGNED-PAYLOAD` is accepted only over TLS or when `--allow-unsigned-payload` is explicitly enabled). Conditional mutations (`PUT`/`DELETE` with `If-Match`/`If-None-Match`) recheck the current generation/precondition under the serialized publication lock.
     - Multi-GB payloads stream directly between socket and disk in the async I/O shell without entering `soko-s3-core`.
   - **Client async boundary**: `soko-client` exposes idiomatic `async fn` APIs (`get_range().await`, `download_file().await`, `upload_file().await`, `AsyncObjectReader`) on Tokio + Hyper via a pluggable `AsyncTransport` trait (users targeting alternative async runtimes can use `soko-s3-core` directly or supply transport/timer/spawner adapters).

2. **HTTP, S3 API, and Coarse Capability Auth Layer (`soko-server` + `soko-s3-core`)**
   - Built on `hyper` + `tokio` with HTTP/1.1 Keep-Alive enabled by default and configurable connection/concurrency limits.
   - Supported S3 operations:
     - Bucket: `HeadBucket`, `CreateBucket`, `DeleteBucket`, `ListBuckets`, `ListObjectsV2` (simple prefix/delimiter scan; search optimization is intentionally out of scope).
     - Object Read: `GetObject` (full and single-range `Range: bytes=...`), `HeadObject`, conditional headers (`If-Match`, `If-None-Match`, `If-Modified-Since`, `If-Unmodified-Since`, `If-Range`).
     - Object Write: `PutObject`, `DeleteObject`, `DeleteObjects`, `CopyObject`, Multipart Upload (`CreateMultipartUpload`, `UploadPart`, `CompleteMultipartUpload`, `AbortMultipartUpload`).
   - **Authentication & Coarse Authorization (No AWS IAM, No Per-File Authz)**:
     - AWS Signature Version 4 (Authorization header and presigned query URLs) detects forged or tampered requests using constant-time HMAC verification, clock-skew checks, and body digest/streaming verification.
     - Static access keys are loaded at startup into an in-memory `HashMap<AccessKeyId, KeyEntry>` containing `(secret_key, caps: Capabilities, buckets: BucketScope)`.
     - Authorization is a single O(1) bitmask check in RAM (`READ | WRITE | DELETE | LIST | ADMIN`, plus optional coarse bucket allowlist). No AWS IAM policy engine, no ARN evaluation, and no per-file/per-object ACLs.
     - **`CopyObject` dual-bucket check**: independently requires source `READ` + source bucket scope (or `src_public_read`) AND authenticated destination `WRITE` + destination bucket scope.
     - Optional `--public-read` (or per-bucket `public_read`) allows unauthenticated `READ` (`GET`/`HEAD`/`HeadBucket`) for self-hosted static media.
   - Single-range `Range` requests return `206 Partial Content` with exact `Content-Range: bytes start-end/total`, `Content-Length`, `Accept-Ranges: bytes`, and `ETag`. Out-of-bounds or invalid ranges return `416 Range Not Satisfiable` with `Content-Range: bytes */total`. Multi-range requests are ignored in Phase 1 and return `200` full content.

2. **Metadata Engine (`soko-storage`)**
   - Persistent store: `redb` (`storage/metadata.db`) providing ACID transactions without external database daemons.
   - In-memory index: loaded at startup into a concurrent map (`DashMap<(Bucket, Key), Arc<ObjectMeta>>`), eliminating disk or DB queries on every `GET`/`HEAD`.
   - `ObjectMeta` contains: `location` (immutable blob ID or packed segment `(segment_id, offset, length)`), `size`, `etag`, `last_modified`, `content_type`, `generation` (monotonic version for safe concurrent reads during overwrite/GC), and optional user metadata headers.
   - Because `ListObjectsV2` is not read-hot-path critical, prefix listing can scan `redb`'s B-tree range directly rather than maintaining a secondary sorted in-memory index.

3. **Read Engine & Caching Hierarchy (`PlatformIo`)**
   - **First-Class Host Targets**: Both **macOS (Darwin/APFS)** and **Linux (ext4/XFS/btrfs/NVMe)** are first-class host platforms with OS-specific disk/I/O optimizations (`PlatformIo`).
   - **L1 (Application Memory)**: Metadata index (`ObjectMeta`), immutable-keyed FD LRU cache (`moka`), and an optional bounded tail-slice cache (disabled by default; opt-in for repeated Parquet footer reads).
   - **L2 (OS Page Cache / macOS Unified Buffer Cache)**: Primary cache for object bytes. `soko` avoids duplicating object payloads in a large custom user-space cache to prevent double-caching memory pressure.
   - **L3 (Local Filesystem / NVMe)**: Immutable object files and packed segment files.
   - **Transfer & Disk Optimization Path**:
     - Portable baseline: `pread`/`preadv` via `rustix` (positioned read without mutating file offset, safe for concurrent reads on a shared cached FD) into pooled buffers streamed to Hyper.
     - Zero-copy path (Phase 2, plain HTTP/1.1): Linux `sendfile()` (+ `TCP_CORK`/`MSG_MORE`, optional `kTLS`) and macOS BSD `sendfile()` with `sf_hdtr` (header + payload in one syscall). The raw `sendfile` path takes exclusive ownership of the HTTP/1.1 connection framing and closes on mid-body error; user-space TLS (`rustls`) and HTTP/2 always use Hyper-managed `pread` streaming.
     - OS-specific disk hints: Linux `posix_fadvise`, `O_NOATIME`, `fallocate`, `copy_file_range`/`FICLONE`, `fdatasync`; macOS `F_RDAHEAD`, `F_RDADVISE`, `F_NOCACHE` (compaction/GC), `F_PREALLOCATE`, APFS `clonefile(2)`, `F_FULLFSYNC`/`F_BARRIERFSYNC`.
     - `io_uring` (Phase 3, Linux): Deferred until NVMe benchmarks demonstrate `pread`/`sendfile` syscall saturation.

4. **Hybrid Storage Engine**
   - **Phase 1 (Baseline)**: Every object is an immutable file under `storage/objects/<h0>/<object-id>` (1-level 256-shard fanout `00..ff` with permanently pinned directory FDs for `*at` syscalls, lowercase hex/ULID safe on case-insensitive APFS), written to `storage/tmp/`, synced via `PlatformIo`, atomically renamed via `renameat`, and published under a serialized `redb` -> `DashMap` lock. Readers acquire a `LocationLease` pin at lookup time (before opening an FD); superseded blobs are unlinked only once unreferenced and all reader leases drop.
   - **Phase 2 (Packed Object Storage)**: Small objects below `packed_threshold_bytes` (default `1 MiB`, benchmark-tunable) are appended and synced to segment files (`storage/segments/seg-000001.dat`) before metadata commit. Metadata stores `(segment_id, offset, length)`. Background compaction writes and syncs replacement segments, relocates unmodified `(generation, location)` entries in a single `redb` batch + `DashMap` update, and retires old segments only after reader leases drain.
   - Detailed design: see [design-storage-engine.md](./design-storage-engine.md).

5. **Derivative / Preview Pipeline (Optional, Non-Mutating)**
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

1. **Phase 1 (Core Read-Optimized MVP)**: `soko-s3-core` (Sans I/O), `soko-storage` (immutable files + `redb` + RAM index), `soko-server` (`GET`/`HEAD`/`Range GET`/`PUT`/`DELETE`/Multipart/SigV4/Keep-Alive/ETag), and `soko-client` (async SDK + parallel range reader + CLI).
2. **Phase 2 (Read Acceleration)**: FD LRU cache (`moka`), Linux `sendfile` zero-copy path, optional `soko` derivative worker (WebP thumbnails / linearized PDFs), and Packed Object Storage for small objects with background compaction.
3. **Phase 3 (Extreme NVMe Scaling, Benchmark-Gated)**: `io_uring` batched read path, `posix_fadvise` tuning, and opt-in L1 Parquet footer cache if profiling proves OS Page Cache + `pread`/`sendfile` is not already network-bound.

---

## Related Documents

- [Storage Engine Design](./design-storage-engine.md)
- [soko-client Design](./design-soko-client.md)
- [CLI Command Design](./command.md)
- [Design Notes & Research](./notes.md)
- [External References](../references/README.md)
- [Pending User Questions](../user-qa/README.md)
