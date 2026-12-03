# soko

`soko` is a self-hosted, single-node, S3-compatible object storage server and companion client stack written in Rust, optimized for high-throughput, low-latency file reads (images, PDFs, Parquet files, and static binary assets).

## Workspace Structure

```
.
├── Cargo.toml                  # Virtual Rust workspace (edition 2024, resolver 3)
├── mise.toml                   # Tool versions and build/test/verification tasks
├── crates/
│   ├── soko-s3-core/           # Sans I/O S3 protocol core (#![forbid(unsafe_code)], async-free)
│   ├── soko-storage/           # Single-node immutable blob + packed segment + redb/DashMap engine
│   ├── soko-server/            # HTTP/1.1 & HTTP/2 S3 server library and `soko` CLI binary
│   └── soko-client/            # Async S3 SDK and `soko-client` CLI binary
├── verification/               # Lean 4 formal specifications and proofs
├── design-docs/specs/          # Architecture, storage, client, and CLI specifications
└── impl-plans/                 # Implementation plans and progress tracking
```

## Implemented Capabilities (Phases 1–3 & Audit Hardening)

### Phase 1: Core Read-Optimized S3 Stack
- **`soko-s3-core` (Sans I/O Protocol Core)**: AWS Signature V4 header signing/verification (`+/-900s` clock skew), streaming SigV4 chunk verification, presigned URL generation/verification (`X-Amz-Expires` in `1..=604800s`), RFC 9110 single-range `Range` resolution (`206`, `416`, `200` fallback for multi-range/malformed headers), RFC 9110 strong/weak ETag and date conditionals (`If-Match`, `If-None-Match`, `If-Modified-Since`, `If-Unmodified-Since`, `If-Range`), path-style and virtual-host routing, coarse capability and bucket-scope authorization, strict XML 1.0 S3 codecs, bodyless `HEAD` error classification, and client range tiling/coalescing/chunk validation.
- **`soko-storage` (Storage Engine)**: Immutable blob storage under `<data-dir>/objects/<h0>/<32-hex>` with permanently pinned directory FDs, `redb` ACID metadata paired with an in-memory `DashMap` index, serialized generation-ordered publication, reader-pinned location leases preventing GC unlinks during active reads, cross-platform `PlatformIo` durability (macOS `F_FULLFSYNC` / `F_BARRIERFSYNC` / `F_NOCACHE`; Linux `fdatasync` / `fsync` / `DONTNEED`), crash-safe durable multipart uploads, and `gc` / `verify`.
- **`soko-server` (`soko` binary)**: Tokio + Hyper S3 server implementing `ListBuckets`, `HeadBucket`, `CreateBucket`, `DeleteBucket`, `ListObjectsV2`, `DeleteObjects`, `GetObject`, `HeadObject`, `PutObject`, `DeleteObject`, `CopyObject` (dual-bucket auth), `CreateMultipartUpload`, `UploadPart`, `CompleteMultipartUpload`, and `AbortMultipartUpload`. Fail-closed zero-key startup unless keys are configured or `--public-read` is enabled. CLI subcommands: `serve`, `bucket create|list|delete`, `key generate`, `gc`, `verify`, and `compact`.
- **`soko-client` (Async SDK & `soko-client` binary)**: Tokio + Hyper pooled HTTP/1.1 & HTTP/2 transport behind a pluggable `AsyncTransport` trait, `SokoClientBuilder::read_only()` / compile-time `ReadOnlyClient`, version-safe parallel ranged `download_file` (`206` + `Content-Range` + `ETag` validation, atomic staging rename, `412` overwrite retry), session-pinned `AsyncObjectReader` (`read_range`, `read_ranges_batch` with bounded coalescing, `prefetch_tail`), concurrent multipart `upload_file` and bounded streaming `upload_reader`, opt-in on-disk ETag `CachedClient`, and CLI subcommands (`get`, `cat`, `head`, `put`, `rm`, `ls`, `mb`, `rb`, `presign`, `bench-read`).

### Phase 2: Read Acceleration, Packed Storage, TLS/H2 & Derivatives
- **FD LRU Cache & Packed Object Storage**: Immutable-keyed `moka` FD LRU cache (`--fd-cache-size`), append-only Packed Object Storage for small objects (`--packed-threshold`), online/offline segment compaction (`soko compact`), and strictly non-mutating `soko verify`.
- **Zero-Copy `sendfile` (`--zero-copy auto|off`)**: Linux `sendfile` and macOS `sendfile` (`sf_hdtr`) fast path for eligible plaintext HTTP/1.1 reads with seamless pre-byte Hyper handoff, bounded write-stall timeout, shutdown cancellation, and strict `ConnectionPermit` lifetime ordering.
- **Built-In `rustls` TLS + HTTP/2**: Native TLS termination (`--tls-cert`, `--tls-key`) with ALPN HTTP/2 + HTTP/1.1 support, stalled TLS handshake timeouts, and custom CA verification (`--ca-cert` / `SOKO_CA_CERT`) distinguishing non-retryable TLS validation failures from transient transport errors.
- **Fast Copy & Optional Derivative Pipeline**: Filesystem CoW fast `CopyObject` via macOS `clonefile` and Linux `FICLONE` with portable fallback, plus an optional non-mutating background derivative pipeline generating WebP thumbnails and optional `qpdf --linearize` PDFs with bucket-instance provenance isolation.

### Phase 3: NVMe Scaling & Read Benchmarking
- **Opt-In L1 Tail/Footer Slice Cache (`--tail-cache-bytes`)**: Byte-bounded in-memory cache for hot tail/footer slices (e.g., Parquet footers and PDF xref tables) keyed by immutable `(FileKey, physical_offset, len)`.
- **Advisory OS Read Hints (`--read-hint`)**: Sequential/random OS read-ahead hints (`posix_fadvise` / `F_RDAHEAD`) deduplicated per cached FD.
- **Linux `io_uring` Read Backend (`--io-engine`)**: Feature- and runtime-gated Linux `io_uring` backend (compile with `--features io-uring` on Linux; `--io-engine auto` falls back cleanly to `pread`, while explicit `--io-engine io-uring` on unsupported builds/hosts exits with code `2`).
- **Read Benchmarking**: `soko-client bench-read --profile sequential|range|tail` for repeatable read-path latency and throughput measurement.

### Security & Protocol Hardening
- **HTTP-Version-Aware `Host` Validation**: Enforces strict RFC 9110 `Host` validation across Hyper and `fast_read` (`--zero-copy auto` and `--zero-copy off` parity), rejecting missing, duplicate, or malformed HTTP/1.1 `Host` headers and conflicting HTTP/2 `host` vs `:authority` with `400 InvalidRequest`.
- **Authorize-Before-Absence & Bucket-Instance Consistency**: Read and `CopyObject` paths resolve bucket metadata and pinned objects under a single `BucketReadSnapshot`, authorize before revealing missing buckets/objects, and enforce commit-time bucket-instance checks for packed and blob derivative publication.
- **Bounded Streaming `put -`**: `soko-client put - s3://<bucket>/<key>` streams stdin directly with bounded memory (`<= 8 MiB` single PUT, `> 8 MiB` multipart up to the default `78.125 GiB` / `83,886,080,000` bytes ceiling at `8 MiB` x `10,000` parts).
- **Intentional Scope Limits**: Multi-range `multipart/byteranges` requests fall back to `200 OK` full-object responses; distributed consensus/replication, erasure coding, and full-text/metadata search indexing remain explicit non-goals.

## Development Setup & Verification

Tooling (Rust, `cargo-nextest`, `sccache`, Lean 4) is managed via [mise](https://mise.jdx.dev/):

```bash
mise install
mise run build          # Builds workspace crates and `soko` / `soko-client` binaries
mise run test           # Runs all workspace unit, property, fault-injection, and E2E tests via nextest
mise run lint           # Runs `cargo fmt --all -- --check` and `cargo clippy --workspace --all-targets -- -D warnings`
mise exec -- cargo audit --no-fetch
```

Verify all 6 Lean 4 formal specifications with warnings treated as errors:

```bash
for proof in verification/*.lean; do
  mise exec -- lean -DwarningAsError=true -- "$proof" || exit $?
done
```

## Quick Start

### 1. Start `soko` server

```bash
export SOKO_ACCESS_KEY_ID="dev-access-key"
export SOKO_SECRET_ACCESS_KEY="dev-secret-key"

mise exec -- cargo run --bin soko -- serve \
  --listen 127.0.0.1:9000 \
  --data-dir ./soko-data
```

You can also generate scoped key entries for a TOML config file (`--config`):

```bash
mise exec -- cargo run --bin soko -- key generate --caps read,list --buckets photos
```

### 2. Use `soko-client`

```bash
export SOKO_ENDPOINT="http://127.0.0.1:9000"
export AWS_ACCESS_KEY_ID="dev-access-key"
export AWS_SECRET_ACCESS_KEY="dev-secret-key"
export AWS_REGION="us-east-1"

mise exec -- cargo run --bin soko-client -- mb photos
mise exec -- cargo run --bin soko-client -- put ./example.bin s3://photos/example.bin
printf 'hello' | mise exec -- cargo run --bin soko-client -- put - s3://photos/stdin.txt
mise exec -- cargo run --bin soko-client -- head --json s3://photos/example.bin
mise exec -- cargo run --bin soko-client -- ls --json s3://photos/
mise exec -- cargo run --bin soko-client -- cat --range bytes=0-63 s3://photos/example.bin
mise exec -- cargo run --bin soko-client -- get --cache-dir ./cache s3://photos/example.bin ./downloaded.bin
mise exec -- cargo run --bin soko-client -- presign --method GET --expires 3600 s3://photos/example.bin
mise exec -- cargo run --bin soko-client -- bench-read --profile tail --iterations 5 --json s3://photos/example.bin
```

`soko-client` exit codes:
- `0`: Success (or `304 Not Modified` unless `--fail-on-304` is set)
- `1`: General I/O, network, TLS validation, or malformed server response error
- `2`: Invalid CLI arguments, configuration, URI, byte range, or unsupported explicit `--io-engine io-uring` (on `soko`)
- `3`: Authentication or authorization error (`403`)
- `4`: Bucket or object not found (`404`)
- `5`: Precondition or range failure (`412`, `416`)
- `6`: `304 Not Modified` with `--fail-on-304`

### 3. Maintenance Commands

When `soko serve` is stopped, run storage verification, compaction, or garbage collection against `--data-dir`:

```bash
mise exec -- cargo run --bin soko -- verify --data-dir ./soko-data
mise exec -- cargo run --bin soko -- compact --data-dir ./soko-data
mise exec -- cargo run --bin soko -- gc --data-dir ./soko-data
```

## Documentation

- [Architecture Specification](design-docs/specs/architecture.md)
- [Storage Engine Specification](design-docs/specs/design-storage-engine.md)
- [Client & Sans I/O Specification](design-docs/specs/design-soko-client.md)
- [CLI & Configuration Specification](design-docs/specs/command.md)
- [Implementation Plans](impl-plans/README.md)
