# Design Notes

Research findings, OS-specific platform tradeoffs (macOS and Linux), and benchmark-gated optimization targets for `soko` and `soko-client`.

---

## Landscape Comparison (Rust S3-Compatible Servers)

| Project | Focus | Why `soko` Differs |
|---------|-------|--------------------|
| RustFS | Distributed MinIO replacement | Heavy distributed/erasure-coding/RDMA complexity not needed for single-node self-hosting; `soko` selectively adopts its single-node wins (pinned dir FDs via `*at` syscalls, bounded buffer pools + single-block `Bytes` fast path, worker/disk thread isolation, SIMD checksums, selective compaction/cold-write cache drop) |
| Garage | Lightweight geo-distributed storage | Focuses on multi-node replication/consistency rather than single-node read path |
| Shoebox | Exposes existing local dir + SQLite | Similar simplicity, but `soko` targets immutable/packed storage, RAM-resident metadata, and OS-specific zero-copy read tuning |
| S4 Core | Deduplicated distributed storage | Deduplication & distribution add read-path indirection |
| rust-s3-server | Home-server S3 | General-purpose; `soko` explicitly optimizes for Range GET, image/PDF/Parquet reads, and pairs with `soko-client` |

---

## Workload Read Patterns: Images/PDFs vs Parquet/DuckDB

`soko` serves two primary read-heavy workloads without requiring search-index optimization:

1. **Images & PDFs (Static Media / Viewer Workloads)**
   - **Images (JPEG, PNG, WebP)**: Already compressed; storage-layer compression adds CPU overhead and breaks direct byte offsets. High file counts benefit strongly from RAM metadata, FD caching, and (Phase 2) Packed Object Storage (Haystack-style segments) to minimize inode and `open()`/`stat()` overhead.
   - **PDFs**: Large PDFs (e.g., 100 MB, 500 pages) rely on HTTP `Range GET` (used by PDF.js). Pre-generating a linearized PDF (`qpdf --linearize`) and page/cover thumbnails as **separate derived objects** preserves strict S3 immutability of the original upload while cutting gallery transfer volume by >99% (e.g., 100 x 5 MB = 500 MB originals vs 100 x 20 KB = 2 MB WebP thumbnails).
2. **Parquet + Zstd + DuckDB (Analytical Read Workloads)**
   - DuckDB issues small tail `Range GET` requests for Parquet footers followed by parallel `Range GET` requests for selected Row Groups and columns.
   - Fast `Range GET`, Keep-Alive connection reuse, and `soko-client` session-pinned range coalescing/tail prefetching minimize round trips.
   - Writing-side Parquet tuning (date partitioning, sort order, 100k–1M row groups, Zstd level, Page Index) remains the caller's responsibility and yields larger reductions in transferred bytes than server-side tweaks alone.

---

## Cache Hierarchy & Avoiding Double Caching

| Tier | Component | Role |
|------|-----------|------|
| **L1** | Application RAM (`DashMap`, `moka` FD cache, optional small tail cache) | Zero-disk metadata lookup, zero-`open()` cached FDs, optional hot Parquet footer slices |
| **L2** | OS Page Cache (Linux) / Unified Buffer Cache (macOS) | Primary cache for object bytes; battle-tested eviction and readahead |
| **L3** | Local NVMe / SSD | Immutable object files and packed segments |

**Rule**: Do not implement a large custom user-space data cache by default. Duplicating OS cache pages wastes RAM and hurts hit rates. Only consider a bounded L1 tail cache if profiling shows repeated syscall overhead on tiny hot footers.

---

## Platform-Specific Optimization Targets (macOS vs Linux)

Both **macOS (Darwin/APFS)** and **Linux (ext4/XFS/btrfs/NVMe)** are first-class host targets. Rather than treating macOS as a fallback-only dev environment, `soko-storage` targets each OS's native storage and transfer primitives:

- **Durability**: On macOS, standard `fsync()` does not flush drive write caches; `strict` mode uses `fcntl(F_FULLFSYNC)` and `barrier` mode uses `fcntl(F_BARRIERFSYNC)`. On Linux, `fdatasync()`/`fsync()` + parent dir `fsync()` are used.
- **Zero-Copy Transfer**: Linux uses `sendfile()` (+ `TCP_CORK`/`MSG_MORE`; `kTLS` deferred beyond Phase 2); macOS uses an explicit HTTP/1.1 header write loop with `TCP_NOPUSH` coalescing followed by bounded BSD `sendfile(fd, s, offset, &len, NULL, 0)` with `hdtr = NULL` (and `0`-byte `GET` bypass) on plaintext HTTP/1.1 sockets, avoiding XNU's short-header `sf_hdtr` interleaving hazard (see [qa-storage-defaults.md](../user-qa/qa-storage-defaults.md)).
- **Read-Ahead & Cache Pollution Control**: Linux uses `posix_fadvise()` (`SEQUENTIAL`, `RANDOM`, `WILLNEED`, `DONTNEED`) and `O_NOATIME`; macOS uses `fcntl(F_RDAHEAD)` (disabled for random Parquet/PDF range FDs, enabled for sequential reads), `fcntl(F_RDADVISE)` for async range prefetch, and `fcntl(F_NOCACHE, 1)` during background compaction/GC so maintenance I/O does not evict hot UBC pages.
- **Preallocation & Cloning**: Linux uses `fallocate()` + `copy_file_range()` / `FICLONE`; macOS uses `fcntl(F_PREALLOCATE)` + APFS `clonefile(2)` for instant copy-on-write `CopyObject`.
- **Parallel Disk I/O**: Linux supports benchmark-gated `io_uring` in Phase 3; macOS relies on `pread`/`preadv` on a tuned blocking I/O pool paired with `F_RDADVISE` prefetching.

---

## Benchmark Targets & Optimization Priority

Theoretical single-link ceilings (excluding protocol overhead): `1 GbE` (~125 MB/s), `2.5 GbE` (~312.5 MB/s), `10 GbE` (~1,250 MB/s), `25 GbE` (~3,125 MB/s).

Rather than assuming throughput without measurement, each Phase 2/3 optimization is gated on reproducible `soko-client bench-read --profile sequential|range|tail` benchmarks measuring **throughput (MB/s), ops/s, CPU utilization, and p50/p95/p99 latency** (text and `--json`) across four profiles on both macOS and Linux so operators can compare `pread` vs `sendfile` vs L1 tail cache vs `io_uring`:
1. Warm OS cache — large sequential reads (64 MiB–1 GiB objects).
2. Cold OS cache — large sequential reads.
3. Warm OS cache — small concurrent Parquet/PDF-style `Range GET` (16 KiB–256 KiB slices).
4. Cold OS cache — high-concurrency small-image reads (10k+ objects < 256 KiB).

Priority order:
1. `Range GET` + streaming transfer (`pread`)
2. In-memory metadata index (`redb` + `DashMap`, serialized publication)
3. HTTP caching (`ETag`, `If-None-Match`, `If-Match`, `Keep-Alive`)
4. Pre-generated derivatives (thumbnails / linearized PDFs as separate objects)
5. FD LRU cache (`moka`) + OS read-ahead/cache hints (`PlatformIo`)
6. Zero-copy `sendfile()` (Linux + macOS `TCP_NOPUSH` header completion and bounded `sendfile(..., NULL, 0)`, gated on framing & keep-alive tests)
7. Packed Object Storage (small objects < threshold, Haystack-style)
8. `io_uring` (Linux NVMe, only if benchmarks show `pread`/`sendfile` syscall saturation)
