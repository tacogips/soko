# soko

`soko` is a self-hosted, single-node, S3-compatible object storage server and companion client stack written in Rust, optimized for high-throughput, low-latency file reads (images, PDFs, Parquet files, and static binary assets).

## Workspace Structure

```
.
├── Cargo.toml                  # Virtual Rust workspace (edition 2024, resolver 3)
├── mise.toml                   # Tool versions and build/test/verification tasks
├── crates/
│   ├── soko-s3-core/           # Sans I/O S3 protocol core (#![forbid(unsafe_code)], async-free)
│   ├── soko-storage/           # Single-node immutable blob + redb/DashMap storage engine
│   ├── soko-server/            # HTTP/1.1 Keep-Alive S3 server library and `soko` CLI binary
│   └── soko-client/            # Async S3 SDK and `soko-client` CLI binary
├── verification/               # Lean 4 formal specifications and proofs
├── design-docs/specs/          # Architecture, storage, client, and CLI specifications
└── impl-plans/                 # Implementation plans and progress tracking
```

## Phase 1 Capabilities (Core Read-Optimized MVP)

### `soko-s3-core` (Sans I/O Protocol Core)
- AWS Signature V4 header signing/verification (`+/-900s` clock skew), streaming SigV4 chunk verification, and presigned URL generation/verification (`X-Amz-Expires` in `1..=604800s`).
- RFC 9110 single-range `Range` parsing and resolution (`206 Partial Content`, `416 Range Not Satisfiable`, `200 OK` fallback for malformed/non-bytes/multi-range).
- RFC 9110 strong/weak ETag and date conditional evaluation (`If-Match`, `If-None-Match`, `If-Modified-Since`, `If-Unmodified-Since`, and `If-Range` with strong-ETag matching and conservative HTTP-date fallback).
- Path-style and virtual-host routing, coarse capability and bucket-scope authorization, strict XML 1.0 S3 codecs, bodyless `HEAD` error classification, and client range tiling/coalescing/chunk validation.

### `soko-storage` (Storage Engine)
- Immutable blob storage under `<data-dir>/objects/<h0>/<32-hex>` using permanently pinned directory FDs (`256` shard directories + `tmp/` + `segments/`).
- `redb` ACID metadata store paired with an in-memory `DashMap` index, serialized publication, and reader-pinned location leases preventing GC unlinks during active reads.
- Cross-platform `PlatformIo` durability layer for macOS (`F_FULLFSYNC` / `F_BARRIERFSYNC` / `F_NOCACHE`) and Linux (`fdatasync` / `fsync` / `DONTNEED`).
- Crash-safe durable multipart upload state machine with startup recovery, live pre-commit rollback, and uncertain-commit reconciliation, plus `gc` and `verify`.

### `soko-server` (`soko` binary)
- Tokio + Hyper HTTP/1.1 Keep-Alive S3 server implementing `ListBuckets`, `HeadBucket`, `CreateBucket`, `DeleteBucket`, `ListObjectsV2`, `DeleteObjects`, `GetObject`, `HeadObject`, `PutObject`, `DeleteObject`, `CopyObject` (dual-bucket auth), `CreateMultipartUpload`, `UploadPart`, `CompleteMultipartUpload`, and `AbortMultipartUpload`.
- Single-block fast path for small reads (`--inline-read-threshold`) and bounded streaming `pread` reads for large objects, with fail-closed zero-key startup unless keys are configured or `--public-read` is enabled.
- Server CLI subcommands: `serve`, `bucket create|list|delete`, `key generate`, `gc`, `verify`, and `compact`.

### `soko-client` (Async SDK & `soko-client` binary)
- Tokio + Hyper pooled HTTP/1.1 Keep-Alive transport behind a pluggable `AsyncTransport` trait, with `SokoClientBuilder::read_only()` and compile-time `ReadOnlyClient` guardrails.
- Version-safe parallel ranged `download_file` with strict `206` + `Content-Range` + `ETag` validation, atomic staging rename, and `412` overwrite retry.
- Session-pinned `AsyncObjectReader` (`read_range`, `read_ranges_batch` with bounded coalescing, `prefetch_tail`), concurrent multipart `upload_file`, and opt-in on-disk ETag `CachedClient` (`If-None-Match` -> `304`).
- Client CLI subcommands: `get`, `cat`, `head`, `put`, `rm`, `ls`, `mb`, `rb`, `presign`, and `bench-read`.

### Phase 1 Intentional Limits
- Packed Object Storage is disabled in Phase 1 (`--packed-threshold > 0` and `soko compact` exit with code `2`).
- Built-in TLS termination is deferred to a later phase (`--tls-cert` / `--tls-key` exit with code `2`; terminate TLS at a reverse proxy).
- Multi-range `multipart/byteranges` requests fall back to `200 OK` full-object responses in Phase 1.
- `--zero-copy auto` selects portable `pread` streaming in Phase 1 (`sendfile` and `io_uring` are deferred to Phases 2-3).

## Development Setup & Verification

Tooling (Rust, `cargo-nextest`, `sccache`, Lean 4) is managed via [mise](https://mise.jdx.dev/):

```bash
mise install
mise run build          # Builds workspace crates and `soko` / `soko-client` binaries
mise run test           # Runs all workspace unit, property, fault-injection, and E2E tests via nextest
mise run lint           # Runs `cargo fmt --all -- --check` and `cargo clippy --workspace --all-targets -- -D warnings`
```

Verify all Lean 4 formal specifications:

```bash
for f in verification/Smoke.lean \
         verification/ByteRange.lean \
         verification/StorageEngine.lean \
         verification/Conditional.lean \
         verification/ClientRangePlan.lean \
         verification/AuthCapability.lean; do
  mise run verify:lean "$f"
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
mise exec -- cargo run --bin soko-client -- head --json s3://photos/example.bin
mise exec -- cargo run --bin soko-client -- ls --json s3://photos/
mise exec -- cargo run --bin soko-client -- cat --range bytes=0-63 s3://photos/example.bin
mise exec -- cargo run --bin soko-client -- get --cache-dir ./cache s3://photos/example.bin ./downloaded.bin
mise exec -- cargo run --bin soko-client -- presign --method GET --expires 3600 s3://photos/example.bin
mise exec -- cargo run --bin soko-client -- bench-read --iterations 5 --json s3://photos/example.bin
```

`soko-client` exit codes:
- `0`: Success (or `304 Not Modified` unless `--fail-on-304` is set)
- `1`: General I/O or network error
- `2`: Invalid CLI arguments or configuration
- `3`: Authentication or authorization error (`403`)
- `4`: Bucket or object not found (`404`)
- `5`: Precondition or range failure (`412`, `416`)
- `6`: `304 Not Modified` with `--fail-on-304`

### 3. Offline Maintenance

When `soko serve` is stopped, run storage verification or garbage collection against `--data-dir`:

```bash
mise exec -- cargo run --bin soko -- verify --data-dir ./soko-data
mise exec -- cargo run --bin soko -- gc --data-dir ./soko-data
```

## Documentation

- [Architecture Specification](design-docs/specs/architecture.md)
- [Storage Engine Specification](design-docs/specs/design-storage-engine.md)
- [Client & Sans I/O Specification](design-docs/specs/design-soko-client.md)
- [CLI & Configuration Specification](design-docs/specs/command.md)
- [Implementation Plans](impl-plans/README.md)
