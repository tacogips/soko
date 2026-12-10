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

Rather than assuming throughput without measurement, each Phase 2/3 optimization is gated on reproducible `soko-reader bench-read --profile sequential|range|tail` (or `soko bench-read --profile sequential|range|tail`) benchmarks measuring **throughput (MB/s), ops/s, CPU utilization, and p50/p95/p99 latency** (text and `--json`) across four profiles on both macOS and Linux so operators can compare `pread` vs `sendfile` vs L1 tail cache vs `io_uring`:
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

---

## Security Audit, Dependency Hygiene, and Rollout Constraints

### Dependency Security (`cargo audit --no-fetch`)

Audit remediation resolves all known RustSec advisories and unmaintained/yanked crates detected in `Cargo.lock`:
- **Upgrade `quick-xml` (`0.38.4` -> `>= 0.41`, locally cached `0.41.0`/`0.42.0`)**: Eliminates `RUSTSEC-2026-0195` (unbounded namespace-declaration allocation DoS, CVSS 7.5) and `RUSTSEC-2026-0194` (quadratic duplicate-attribute check, CVSS 7.5).
- **Remove unmaintained `rustls-pemfile` (`RUSTSEC-2025-0134`)**: Replace PEM cert/key parsing in `soko-server/src/tls.rs` and `soko-client/src/transport.rs` with `rustls-pki-types` (`PemObject`), already a transitive dependency of `rustls 0.23`.
- **Replace yanked `pin-project-lite 0.2.18`**: Update `Cargo.lock` to a non-yanked version (e.g., cached `0.2.17` or newer non-yanked release if available) so `cargo audit --no-fetch` reports zero vulnerabilities and zero warnings.
- **Remove unused crate dependencies**: Drop unused `bytes`/`base64` from `crates/soko-s3-core/Cargo.toml`, unused `thiserror` from `crates/soko-server/Cargo.toml`, and unused `anyhow` from `crates/soko-client/Cargo.toml` (while wiring `tracing-subscriber` in both `soko-server` and `soko-client`).

### Module Size, Merge Partitioning, and Verification Constraints

- **1000-Line Source Limit**: Every Rust source file under `crates/` (both `src/` and `tests/`) MUST remain strictly under `1000` lines. Before adding fixes to `crates/soko-server/src/ops_object.rs` (currently `929` lines), split it cleanly into cohesive read/write submodules (preserving its public module facade). Add new regression tests in dedicated test files rather than extending files already near the limit (`crates/soko-storage/tests/packed_and_compaction.rs` at `987`, `crates/soko-storage/tests/read_backend.rs` at `980`, `crates/soko-server/tests/e2e_phase2_sendfile_packed.rs` at `920`).
- **Disjoint Ownership, Exclusive Shared Manifest Owner, and Sequencing for Implementation Plans**: Partition audit remediation work cleanly by ownership boundary to eliminate cross-plan merge conflicts and lockfile drift:
  0. **Plan 0 (Prerequisite Foundation — Exclusive Shared Manifest & Dependency Audit Owner)**: Exclusively owns root `Cargo.toml`, `Cargo.lock`, coordinated dependency edits across `crates/*/Cargo.toml`, and only the minimal compile-clean adapter adjustments needed so `cargo check --workspace --locked` and `cargo audit --no-fetch` pass immediately (`quick-xml >= 0.41`, removing `rustls-pemfile` and migrating PEM parsing in `soko-server/src/tls.rs` and `soko-client/src/transport.rs` to `rustls-pki-types`, updating yanked `pin-project-lite` in `Cargo.lock`, dropping unused crate deps). **No other plan may modify root `Cargo.toml`, `Cargo.lock`, or crate `Cargo.toml` dependency declarations.**
  1. **Plan 1 (Lean 4 Formal Verification — Independent / Parallelizable with Plan 0)**: Exclusively owns `verification/*.lean` (Lean 4 formal theorem extensions & alignments verified via `mise exec -- lean -DwarningAsError=true -- <file>`).
  2. **Plan 2 (`crates/soko-s3-core/` — Depends on Plan 0)**: Protocol, SigV4, routing, Range, conditional parsers, XML codecs against Plan 0's already-resolved `quick-xml >= 0.41` lockfile (manifests read-only).
  3. **Plan 3 (`crates/soko-storage/` — Depends on Plan 0)**: Lock-free `get_pinned` / `get_pinned_with_bucket` + bucket cache + commit-time derivative instance validation, `PlatformIo` `EINTR`/advisory hints/`copy_file_seam`, compaction Linux `DONTNEED`, multipart `upload_locks`, `read_backend.rs` whole-batch unwind/per-ring cap/stray-CQE/process-wide retirement soundness (manifests read-only).
  4. **Plan 4 (`crates/soko-server/` — Depends on Plans 0, 2, 3)**: Split `ops_object.rs`, Soko-owned `HTTP/1.1` `Host` validation + `fast_read` handoff parity, consistent `(BucketMeta, Option<PinnedObject>)` read/copy auth, derivatives TOCTOU & commit-time instance checks & `qpdf` cap, `verified_xml` upfront cap, `sendfile`/accept/TLS timeout & `ConnectionPermit` lifetime, `--log-level` / `RUST_LOG`, CLI validation, `<RequestId>` & `BucketAlreadyOwnedByYou` (manifests read-only).
  5. **Plan 5 (`crates/soko-client/` — Depends on Plans 0, 2)**: Timeouts, `ListObjectsV2` pagination, `get_object_stream_with_options`, bounded unknown-length stdin multipart `upload_reader` / `put -`, `cat --range` validation & stderr reporting, `CachedClient` strict `200`/atomic cleanup/auth_scope, `download`/`reader`/`upload`/`bench` fixes, exit-code `1` vs `2`, `RUST_LOG` (manifests read-only).
  6. **Plan 6 (Documentation & Final E2E Verification — Depends on Plans 0–5)**: `README.md` updated to Phases 1–3 + audit state, full workspace `--locked` tests/fmt/clippy/release/`cargo audit --no-fetch`/Lean verification.
- **Locked Resolution & Sandboxed Fanout Rule (`artifactRoots: []`)**:
  - Every Terra fanout plan/manifest MUST explicitly set **`artifactRoots: []` (empty)** and MUST invoke all Cargo commands through the exact external build/cache directory prefix: `CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-audit-<plan-id> CARGO_BUILD_BUILD_DIR=/tmp/soko-audit-<plan-id> RUSTC_WRAPPER= cargo ...` (keeping `CARGO_HOME` at `~/.cargo`) so zero build or cache artifacts are written to `target/` or `.mise/cache/sccache/`.
  - Plan 0 verifies `cargo check --workspace --locked` and `cargo audit --no-fetch` (zero vulnerabilities, zero unmaintained/yanked warnings) using that external prefix; all dependent fanout plans (Plans 2–6) run Cargo checks/tests with `--locked` against Plan 0's resolved lockfile so no fanout worker rewrites `Cargo.lock`.
  - Keep all commits local (`gitPush: false`), omit any AI tool attribution or `Co-Authored-By` trailers, and obey the Git Email Privacy Gate in `AGENTS.md`.
- **Platform Compatibility**: Preserve first-class macOS (Darwin/APFS) and Linux compatibility with zero Linux-only crate dependencies enabled on macOS.
