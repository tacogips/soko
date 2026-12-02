# User Q&A: Storage & Client Defaults

Open design defaults adopted in the current specification (Phase 2 active) that remain tunable via CLI flags and TOML configuration.

## 1. Packed Object Storage Threshold (Phase 2)
- **Adopted Default**: `1 MiB` (`1_048_576` bytes) in `soko serve` (`--packed-threshold 0` disables packing for new writes while keeping existing packed objects readable).
- **Options**:
  - `1 MiB` (Recommended for mixed image + PDF workloads)
  - `256 KiB` (Lower compaction write amplification if thumbnails dominate)
  - `4 MiB` (Pack medium-sized JPEG/PNG photos as well)

## 2. Derivative / Preview Object Storage Convention
- **Adopted Default**: Opt-in (`--derivatives-enabled`, disabled by default). Writes WebP thumbnails (`thumb_<size>.webp`) and optional `qpdf --linearize` PDFs (`linearized.pdf`) into either a configured dedicated derivative bucket (`--derivatives-bucket`, key `<src_bucket>/<src_key>/<artifact>`) or a reserved prefix in the source bucket (`--derivatives-prefix`, default `_soko_derived/`, key `_soko_derived/<src_key>/<artifact>`). Publication uses an internal storage-trusted worker-ownership marker (`ObjectMeta.derived_source` bound to the source bucket's unique instance `bucket_id`) and atomic collision guard so existing ordinary objects (and their ETags) are never overwritten. Dedicated-bucket publication fails closed (skips with warning) whenever the derived bucket's effective read audience (`public_read` or per-key `BucketScope`) would be broader than the source bucket's, AND persisted cross-bucket derivatives unconditionally require both exact source-bucket-instance (`bucket_id`) match and source-bucket read authorization on `GET`/`HEAD`/`CopyObject` across bucket deletion/recreation, restarts, and credential changes even when `--derivatives-enabled=false`.
- **Options**:
  - Reserved key prefix within the same bucket (automatically inherits exact source bucket read permissions; preserves any pre-existing ordinary objects at colliding keys)
  - Dedicated derivative bucket (clean bucket listings; enforces bucket audience containment at publication plus unconditional source-bucket-instance read authorization on persisted cross-bucket derivatives)
  - Disabled / external worker only (default when `--derivatives-enabled` is false; existing persisted cross-bucket derivatives remain protected by source-bucket-instance read checks)

## 3. TLS Termination Model for Zero-Copy
- **Adopted Default**: Plain HTTP/1.1 + `sendfile()` (`--zero-copy auto`) behind a local TLS reverse proxy (Caddy/Nginx), paired with optional built-in `rustls` TLS (`--tls-cert` + `--tls-key`) + HTTP/2 (`h2` ALPN) falling back to Hyper-managed `pread()` streaming.
- **Options**:
  - Reverse proxy for TLS + `sendfile()` (Recommended for maximum single-node zero-copy throughput)
  - Built-in `rustls` TLS + HTTP/2 (Supported in Phase 2 via `--tls-cert`/`--tls-key` and `soko-client --ca-cert`)
  - Native Linux `kTLS` support (Deferred beyond Phase 2)

## 4. Approved Scope Amendment: macOS (Darwin) `sendfile` Framing (`hdtr = NULL`)
- **Status**: Approved by workflow owner (aligns `workflowInput.targetScope` item 3 with the safe Darwin design in `design-docs/specs/design-storage-engine.md` and `design-docs/specs/architecture.md`).
- **Context**: Source-level inspection of Apple XNU (`bsd/kern/uipc_syscalls.c:3635-3648` and `bsd/kern/sys_generic.c:548-583`) shows that `sendfile` with a non-null `sf_hdtr` can enter the file-sending loop after a short header `writev_nocancel` under socket backpressure or signal interruption without verifying that all header bytes completed, which can interleave file bytes before HTTP response headers finish and makes the single combined output `*len` ambiguous.
- **Approved Contract**:
  - Phase 2 item 3 uses **explicit HTTP/1.1 header completion** via a write loop (bracketed with `TCP_NOPUSH` coalescing) followed by **bounded native Darwin `sendfile(fd, s, offset, &len, NULL, 0)` with `hdtr = NULL`** (preserving native zero-copy payload transfer, exact byte-range bounds, `0`-byte `GET` bypass, `HEAD`/`304` zero-body framing, `EINTR`/`EAGAIN` progress, premature-EOF closure, and keep-alive reuse after exact completion).
