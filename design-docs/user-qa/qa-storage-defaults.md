# User Q&A: Storage & Client Defaults

Open design defaults adopted in the current specification that can be adjusted based on user preference before Phase 1/2 implementation begins.

## 1. Packed Object Storage Threshold (Phase 2)
- **Adopted Default**: `1 MiB` (`1_048_576` bytes), disabled (`0`) in Phase 1 until baseline benchmarks are established.
- **Options**:
  - `1 MiB` (Recommended for mixed image + PDF workloads)
  - `256 KiB` (Lower compaction write amplification if thumbnails dominate)
  - `4 MiB` (Pack medium-sized JPEG/PNG photos as well)

## 2. Derivative / Preview Object Storage Convention
- **Adopted Default**: Separate derived bucket or reserved prefix (e.g., `_soko_derived/<key>/thumb_512.webp`, `_soko_derived/<key>/linearized.pdf`) so uploaded originals remain strictly immutable and byte-identical.
- **Options**:
  - Dedicated derivative bucket (Recommended for clean bucket listings)
  - Reserved key prefix within the same bucket
  - External worker only (keep `soko` server strictly storage-only)

## 3. TLS Termination Model for Zero-Copy
- **Adopted Default**: Plain HTTP + `sendfile()` behind a local TLS reverse proxy (Caddy/Nginx), with optional built-in `rustls` falling back to `pread()` streaming.
- **Options**:
  - Reverse proxy for TLS + `sendfile()` (Recommended for simplicity and performance)
  - Native Linux `kTLS` support in Phase 2/3
