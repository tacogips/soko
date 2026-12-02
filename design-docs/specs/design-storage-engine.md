# Storage Engine Design

Detailed design of `soko-storage`: metadata persistence, generation-ordered RAM publication, reader-pinned immutable blob and Packed Object Storage, OS-specific disk/I/O optimization (`PlatformIo` for macOS and Linux), FD caching, multipart state machine, and zero-copy read paths.

## Overview

`soko-storage` is a single-node storage engine optimized for concurrent read throughput (`GET`, `HEAD`, `Range GET`) on both **macOS (Darwin/APFS)** and **Linux (ext4/XFS/btrfs/NVMe)**. All object payloads are immutable once committed; updates allocate a new storage location and publish a strictly higher generation, eliminating reader-writer locks on payload files.

---

## On-Disk Layout

```text
<data-dir>/
├── metadata.db               # redb ACID metadata store (recovery authority)
├── tmp/                      # In-flight PUT and multipart staging files (pinned DirFD)
├── objects/                  # Large/individual immutable objects (256 fixed 1-level shard dirs)
│   ├── 00/                   # Pinned DirFD (00..ff = 256 dirs total; lowercase hex/ULID filenames)
│   ├── a1/
│   │   └── a1b2c3...         # Safe on case-insensitive APFS; opened via openat(shard_fd, name)
│   └── ff/
└── segments/                 # Phase 2: Packed Object Storage for small objects (pinned DirFD)
    ├── seg-00000001.dat      # Append-only segment data file
    └── seg-00000002.dat
```

Using a fixed 1-level 256-shard directory fanout (`00`..`ff`) rather than 2-level (`65,536` dirs) allows `soko-storage` to pre-create and **permanently pin all 258 directory FDs** (`256` shard dirs + `tmp/` + `segments/`) at startup without threatening `RLIMIT_NOFILE`. Whenever startup creates any directory in this hierarchy (`<data-dir>/`, `tmp/`, `objects/`, `objects/00..ff/`, `segments/`), it durably syncs the newly created directory entries and their parent directories (`fsync` on Linux; `F_FULLFSYNC` in `strict` / `F_BARRIERFSYNC` in `barrier` on macOS; skipped in `relaxed`) before acknowledging any write that depends on those paths. Each immutable `ObjectLocation::Blob { blob_id: [u8; 16] }` is encoded as 32 lowercase hex characters (`<h0><rest>`), stored at `objects/<h0>/<32-hex>` where `<h0>` is `blob_id[0]` in 2-char lowercase hex (bijective and safe on case-insensitive APFS). All file opens, atomic renames, and unlinks use POSIX `*at` syscalls (`openat`, `renameat`, `unlinkat` via `rustix`) on both Linux and macOS, eliminating repeated kernel path-traversal overhead.

---

## Metadata Engine (`redb` + In-Memory Index)

### Persistent Tables (`redb`)

| Table | Key | Value | Purpose |
|-------|-----|-------|---------|
| `buckets` | `bucket_name: &str` | `BucketMeta` (`bucket_id: [u8; 16]`, `created_at`, `public_read`) | Bucket registry (immutable per-instance `bucket_id`) |
| `objects` | `(bucket: &str, key: &str)` | `ObjectMeta` (CBOR/bincode) | Authoritative object metadata |
| `segments` | `segment_id: u32` | `SegmentMeta` (`state: Active\|Sealed\|Retired`, `committed_len`, `live_bytes`) | Packed segment accounting |
| `multipart` | `upload_id: &str` | `MultipartMeta` (bucket, key, state, parts) | Durable multipart state machine |
| `gc_queue` | `generation: u64` | `GarbageEntry` (location_id) | Deferred deletion after crash recovery |

### In-Memory Read Index & Serialized Publication Order

At startup, `soko-storage` loads `objects` from `redb` into a concurrent map (`DashMap<(Bucket, Key), Arc<ObjectMeta>>`):

```rust
pub struct ObjectMeta {
    pub generation: u64,        // Strictly monotonic per-server commit sequence
    pub location: ObjectLocation,
    pub size: u64,
    pub etag: String,           // Quoted opaque strong ETag (MD5 or multipart ETag)
    pub last_modified: i64,     // Unix timestamp (seconds)
    pub content_type: String,
    pub user_meta: BTreeMap<String, String>,
    pub derived_source: Option<DerivedSource>, // Internal worker ownership; always None for client writes
}

pub enum ObjectLocation {
    Blob { blob_id: [u8; 16] },
    Packed { segment_id: u32, offset: u64, length: u64 },
}
```

- **Single Publication Order (Logical Mutations vs Physical Relocation)**:
  - **Logical Object Mutations (`PUT`, `CopyObject`, `CompleteMultipartUpload`, `DELETE`)**:
    1. Write and durably sync payload to its immutable location (for writes).
    2. Acquire the single metadata commit/publication mutex (paired with `redb`'s single-writer transaction lock).
    3. Commit the `redb` write transaction with a newly allocated strictly higher monotonic `generation` (and atomically dereference any superseded/deleted `ObjectLocation`: decrementing `SegmentMeta.live_bytes` by `40 + length` for `Packed`, or queueing `Blob` to `gc_queue`).
    4. Immediately update `DashMap` while still holding the publication lock (rejecting any stale `generation <= existing.generation` defensively for logical mutations).
    5. Release the lock and **only then** acknowledge HTTP success to the client.
  - **Physical Relocation (Compaction)**:
    - Compaction relocates an unmodified object from a source packed segment to a durably synced replacement segment **without** allocating a new generation and **without** changing `etag`, `last_modified`, `size`, `content_type`, or `user_meta`. Both the copied packed record header and the updated `ObjectMeta` retain the exact original `generation`.
    - Under the serialized publication lock, same-generation location publication into `redb` and `DashMap` is permitted **only** after verifying an exact `(generation, location)` match against the live committed `redb` entry (skipping any entry overwritten or deleted concurrently).
  - **Index Reconciliation (`ensure_index_consistent`)**:
    - On uncertain `redb` commit outcomes, rebuilding `DashMap` from authoritative `redb` compares **`(generation, location)`** (not `generation` alone) so a same-generation physical relocation marks the retired `FileKey` pending in `LeaseTable` and updates `DashMap` to the authoritative replacement location, while keeping the retired segment readable for active `LocationLease` holders until all leases drain.
  - Because `redb` commit and `DashMap` publication occur under the same serialized writer lock, two concurrent writers to the same key can never publish out of order, and `LIST` (which scans `redb`) will not observe an acknowledged write that `GET`/`HEAD` misses.
- **Bucket, Object, and Listing Semantics**:
  - `create_bucket`: allocates a fresh non-zero random 128-bit `BucketMeta.bucket_id` and inserts into `buckets`; fails with `BucketAlreadyOwnedByYou` (`409`) if the bucket already exists. Legacy Phase 1 `BucketMeta` rows decoding with `bucket_id == [0u8; 16]` receive a one-time durable non-zero random `bucket_id` in a serialized `redb` write transaction during writable startup (`StorageEngine::open`) and defensively via `ensure_bucket_id(bucket)` before binding any cross-bucket derivative provenance — preserving `created_at`, `public_read`, and all existing bucket objects untouched, never reassigning established non-zero IDs, failing closed if assignment fails, and never mutating `BUCKETS` during read-only `soko verify`.
  - `delete_bucket`: fails with `NoSuchBucket` (`404`) if absent or `BucketNotEmpty` (`409`) if any object or active multipart upload exists in the bucket.
  - `put_object` / `get_pinned` / `delete_object`: fails with `NoSuchBucket` (`404`) if the bucket does not exist. `delete_object` on a missing key in an existing bucket succeeds idempotently (`204`) unless a conditional precondition (such as `If-Match`) fails (`412`).
  - `list_objects_v2`: scans `redb`'s `objects` B-tree range for the target bucket, supporting `prefix`, `delimiter` (emitting deduplicated `CommonPrefixes`), `start_after`, `continuation_token` (opaque last-returned key/prefix), and `max_keys` (default `1000`, capped at `1000`). For server-facing listings, any entry carrying trusted internal `ObjectMeta.derived_source = Some(DerivedSource { src_bucket, src_bucket_id, .. })` with `src_bucket != target_bucket` is checked against the same `redb` read snapshot's `BUCKETS` table and caller source-bucket `READ` authorization (requiring an existing `src_bucket` with matching non-zero `bucket_id` and `S3Op::GetObject` permission, even when `--derivatives-enabled=false`); unauthorized or stale cross-bucket derivatives are omitted **before** delimiter grouping (`CommonPrefixes`), `max_keys` counting, and `continuation_token` generation so hidden keys, metadata, derivative-only prefixes, and continuation tokens are never disclosed. Ordinary objects (`derived_source = None`) and same-bucket derivatives (`src_bucket == target_bucket`) retain unchanged Phase 1 listing semantics.
  - `redb` opens `metadata.db` with an exclusive database lock for writers (`soko serve`, `soko bucket`, `soko compact`, `soko gc`) and a writer-excluding shared lock (`redb::ReadOnlyDatabase`) for `soko verify`; all offline CLI commands report a clear lock error if `soko serve` is running against the same `--data-dir`.

---

## Reader Pinning & Reclamation Safety

To prevent a GC/compaction race between `DashMap` lookup and file `open()` (where a reader holds `Arc<ObjectMeta>` before an FD is opened):

- **Pin-at-Lookup (`PinnedObject`)**:
  - `storage.get_pinned(bucket, key)` atomically looks up `Arc<ObjectMeta>` and increments an atomic reader lease counter (`LocationLease`) for its immutable `FileKey` (`Blob(blob_id)` or `Segment(segment_id)`) **before** releasing the lookup guard.
  - All response headers (`Content-Length`, `ETag`, `Last-Modified`) and payload bytes are derived from the same `PinnedObject` snapshot.
  - The `LocationLease` stays alive until the full HTTP response transfer finishes (or is dropped on cancellation).
- **Safe Reclamation**:
  - A superseded blob or compacted segment is eligible for `unlink()` only when: (a) no committed `redb` or `DashMap` entry references it, AND (b) its active `LocationLease` count is `0`.
- **FD Admission Control & `moka` FD LRU Cache (`FdProvider`)**:
  - Descriptors are addressed strictly by immutable `FileKey` (`Blob(blob_id)` or `Segment(segment_id)`), never by mutable `(bucket, key)`.
  - **Strict `RLIMIT_NOFILE` Partitioning**: Total FD budget is enforced against the effective soft `RLIMIT_NOFILE` without double-counting any descriptor: `pinned_dir_fds (258) + fd_cache_size + max_concurrent_reads + reserve <= RLIMIT_NOFILE`. At startup, if the requested `--fd-cache-size` exceeds `RLIMIT_NOFILE - (258 + max_concurrent_reads + reserve)`, `soko` clamps `fd_cache_size` with a warning (or fails fast with `InsufficientFdLimit` if `RLIMIT_NOFILE` is below `258 + max_concurrent_reads + reserve`).
  - **Bounded `reserve` Admission**: Rather than leaving `reserve` unbounded at runtime, `reserve` (default `128`) is explicitly partitioned into non-overlapping fixed overhead and permit-guarded runtime classes whose sum is `<= reserve`:
    - `fixed_reserve` (`16` FDs): listener socket, `redb` database file handle, stdio, and Tokio reactor/signal handles.
    - `max_write_maintenance_fds` (`32` FDs, or proportional within smaller custom reserves; startup enforces `max_write_maintenance_fds >= 4` when derivatives are enabled and `>= 2` otherwise so every supported multi-open operation fits): bounded FIFO semaphore governing concurrent staging `PUT`/multipart temp files, `CopyObject` clone/staging opens, compaction source/replacement segment opens, and derivative worker temp/subprocess descriptors.
      - **Deadlock-Free All-or-Nothing Batch Acquisition**: Every multi-descriptor operation MUST acquire its **entire simultaneous FD footprint** atomically in a single batch (`acquire_many(n)`) **before** opening its first FD, and MUST never hold a partial permit claim while waiting for additional permits from this pool. Staged blob, multipart, and compaction writers MUST reference the startup-pinned `PinnedDirs` handles (`Arc<PinnedDirs>`) rather than duplicating directory FDs per writer, keeping actual open FDs equal to their permit footprints: single `PutObject`/`UploadPart` staging = `1`; `CompleteMultipartUpload` assembly (1 output writer FD + 1 sequentially opened part reader FD, closing each part before opening the next) = `2`; `CopyObject` = `2` (or `1` when reading via `FdProvider`); compaction (1 replacement segment writer FD + 1 sequentially opened source maintenance FD) = `2`; derivative worker = `1` for in-memory image thumbnail staging or up to `4` for an isolated `qpdf` subprocess (temp input, temp output, pipes). Every FD is closed before its batch permits are released.
      - **Lock Ordering & Overload Behavior**: Batch permits are acquired **outside** the `publication` lock and **before** occupying a blocking disk I/O thread (via async timed batch wait) so waiting never stalls commits or starves the blocking pool. If a bounded acquisition timeout expires under saturation, the operation fails fast with a retryable `503 SlowDown` error **without** transitioning multipart uploads out of `Active` or losing recorded parts (preserving Phase 1 multipart retries).
    - `max_connections` (`reserve - fixed_reserve - max_write_maintenance_fds`, e.g., `80` when `reserve = 128`, or scaled within `RLIMIT_NOFILE` if configured): bounded `ConnectionPermit` semaphore enforced in `soko-server`'s accept loop. The server acquires a `ConnectionPermit` **before** calling `listener.accept()`, holds it for the full connection lifetime (TLS handshake, HTTP/1.1 keep-alive / `sendfile` / HTTP/2 multiplexing, and shutdown), and drops the `TcpStream` **before** releasing the permit. When all `max_connections` permits are held, the server pauses `accept()` (letting the kernel listen backlog queue excess connections without consuming process FDs), while preserving `fd_cache_size` clamping and `fd_cache_size == 0` direct-open behavior.
  - **Cache & Permit Lifecycle**:
    - `FdProvider` holds a runtime `FdPermit` semaphore with total capacity `effective_fd_cache_size + max_concurrent_reads` (matching `verification/StorageEngine.lean::fdBudget_within_rlimit`) and, when `effective_fd_cache_size > 0`, a `moka::sync::Cache<FileKey, Arc<CachedFd>>` bounded by `effective_fd_cache_size`. When `effective_fd_cache_size == 0`, `moka` is bypassed and descriptors open directly under `max_concurrent_reads` permits.
    - Each `CachedFd` stores `fd: OwnedFd` declared **before** `_permit: FdPermit` so kernel `close(fd)` always completes before the permit is returned.
    - On cache hit, `FdProvider` clones `Arc<CachedFd>` with zero syscall and zero additional permit.
    - **Off-Disk-Pool Read Admission (Deadlock-Free Progress)**: Read `FdPermit` admission MUST NEVER block on a bounded disk I/O worker thread (`--disk-io-threads`) and MUST NEVER wait while holding the `publication` lock, because an already-admitted streaming read holding an `FdPermit` may require a disk worker to complete and release its descriptor. On a cache miss or direct-open (`effective_fd_cache_size == 0`), the caller either waits asynchronously for an `FdPermit` **outside** the blocking disk pool before disk-pool submission (running `cache.run_pending_tasks()` when permits are temporarily exhausted by deferred `moka` eviction so idle evicted FDs close promptly, with a bounded async timeout failing fast with retryable `503 SlowDown` under sustained saturation) OR uses non-blocking `try_acquire` inside the disk worker and exits the worker immediately so the async caller waits/retries outside the pool under bounded admission. Once an `FdPermit` is held, the disk worker opens the file via `openat` (`shards[blob_id[0]]` for `Blob`, `segments` dir for `Segment`), wraps it in `Arc<CachedFd>`, and inserts it into `moka` (when `effective_fd_cache_size > 0`). This off-pool admission rule applies uniformly to inline single-block reads, streaming `pread` opens, `sendfile` setup, `CopyObject` reads, and derivative worker reads that use `FdProvider`.
    - **Invalidation on Reclamation**: Whenever GC or compaction unlinks a blob or retired segment, it MUST call `fd_provider.invalidate(&file_key)` and flush pending eviction so unlinked inodes are not held open in the cache.
  - All reads use positioned `pread` / `sendfile` with explicit offsets, never mutating kernel file offsets. Unified reader open (`open_reader(&PinnedObject)`) serves both `ObjectLocation::Blob` (base offset `0`) and `ObjectLocation::Packed` (base offset `entry.offset`, bounded by `entry.length`).
- **Bounded Buffer Pool & Single-Block `Bytes` Fast Path**:
  - On `pread` / TLS paths, `soko-storage` maintains a bounded pool of reusable `BytesMut` buffers (default `64 KiB`–`256 KiB`). Outstanding buffer permits are held until Hyper drops the transmitted `Bytes` frame, bounding RAM even under slow clients or request cancellation.
  - When a resolved read slice satisfies `0 < slice_len <= inline_read_threshold` (default `256 KiB`), the read engine fills a **single `Bytes` frame** via a `pread_exact` loop (handling short reads and failing on premature EOF) and hands it directly to Hyper with zero intermediate channel hops. Larger slices stream in bounded chunks.
- **Thread Pool Isolation & Hardware Checksums**:
  - Async HTTP/network worker threads (`--worker-threads`) are isolated from blocking disk I/O threads (`--disk-io-threads`) so `pread`, `sendfile` disk faults, `fsync`/`F_FULLFSYNC`, and compaction never stall HTTP keep-alive event loops.
  - Packed segment records use CRC32C and SigV4 uses SHA-256 with runtime CPU feature detection (SSE4.2/SHA-NI on x86_64, ARMv8 CRC32/Crypto on Apple Silicon) and pure-Rust software fallbacks.

---

## Durable Write, Crash Recovery, and Sync Modes

### Individual Object Write (Phase 1 & Large Objects)

1. Open `tmp/<ulid>.part` via `openat(tmp_dir_fd, ...)`. When the declared `Content-Length > 0`, issue best-effort `PlatformIo::preallocate(fd, expected_len)` (`fallocate(FALLOC_FL_KEEP_SIZE)` on Linux; `fcntl(F_PREALLOCATE)` on macOS) ignoring unsupported/partial errors without altering logical EOF. If `--cold-write-threshold > 0` and the declared `Content-Length >= cold_write_threshold`, set `F_NOCACHE` **before** writing on macOS (so writes bypass UBC) and issue advisory `POSIX_FADV_DONTNEED` **after** `fdatasync` on Linux (so clean pages can be reclaimed). Normal writes remain warm in OS cache for read-after-write.
2. Stream bytes while computing `ETag`, byte length, and verifying the required SigV4 payload digest/chunk signature chain (`ExactSha256` or `StreamingSigV4`); abort and unlink staging file on mismatch.
3. Sync the staging file (`F_FULLFSYNC` in `strict` / `F_BARRIERFSYNC` in `barrier` on macOS; `fdatasync` on Linux).
4. Atomically `renameat(tmp_dir_fd, tmp_name, shard_dir_fd, blob_id)` into the pre-created pinned shard directory `objects/<h0>/`.
5. Sync `shard_dir_fd` **before** metadata publication (`F_FULLFSYNC` in `strict` and `F_BARRIERFSYNC` in `barrier` on macOS; `fsync` on Linux) so the namespace entry is durably ordered ahead of the `redb` commit. Newly created packed segments sync `segments_dir_fd` identically before their first metadata commit.
6. Under the serialized publication lock: recheck any conditional write precondition (`If-Match`/`If-None-Match`), commit `redb` (`objects` + dereference any superseded location: queueing a superseded `Blob` to `gc_queue` or decrementing a superseded `Packed` segment's `live_bytes` by `40 + old.length`) -> update `DashMap` -> release lock -> acknowledge write.

### Sync Modes (`--sync-mode`)

| Mode | Linux Behavior | macOS (Darwin/APFS) Behavior | Crash Durability |
|------|----------------|------------------------------|------------------|
| `strict` (default) | `fdatasync` file -> `renameat` (if applicable) -> `fsync(parent_dir_fd)` (`shard_dir_fd` / `tmp_dir_fd` / `segments_dir_fd`) -> `redb` commit | `F_FULLFSYNC` file -> `renameat` (if applicable) -> `F_FULLFSYNC(parent_dir_fd)` -> `redb` commit | Durable across power loss; zero acknowledged-write loss |
| `barrier` | `fdatasync` file -> `renameat` (if applicable) -> `fsync(parent_dir_fd)` -> `redb` commit | `F_BARRIERFSYNC` file -> `renameat` (if applicable) -> `F_BARRIERFSYNC(parent_dir_fd)` -> `redb` commit | Ordered crash consistency on APFS (pathname entry ordered before `redb` commit); small volatile cache window on sudden power cut |
| `relaxed` | Page cache write; relies on `redb` commit sync only | Page cache write; relies on `redb` commit sync only | Explicit acknowledged-write loss window on sudden power loss; suitable for non-critical caches |

### Crash Recovery at Startup

Executed strictly before accepting requests or running cleanup sweeps:

1. **Resolve Interrupted `Completing` Multipart Uploads**: Scan `redb`'s `multipart` table and transition any persisted `Completing` record back to `Active` in a `redb` transaction with all of its recorded parts intact (a crash after persisting `Completing` and before the atomic `ObjectMeta` + `Completed` commit means the final object was never committed; returning to `Active` allows clients to retry `CompleteMultipartUpload` or call `AbortMultipartUpload`). Committed `Completed` records remain authoritative and continue to return their committed `ETag` idempotently.
2. **Sweep Unreferenced `tmp/` Files**: Remove files in `tmp/` not referenced by an `Active` multipart upload in `redb` (this reclaims any uncommitted staging file or abandoned assembled multipart output left in `tmp/`).
3. Drain `gc_queue` for locations unreferenced by any live `objects` entry.
4. **Orphan Blob Sweep**: `soko gc` (and optional startup scan) compares `objects/` against live `redb` `objects` entries and removes blobs left behind by a crash between `renameat` and the final `redb` commit (including any unreferenced assembled multipart blob).
5. **Missing Committed Blob Detection**: If a committed `redb` `ObjectMeta` references a blob missing on disk, `soko verify` reports corruption and live `GET` returns `500 InternalError` with a corruption alert (never silently returning `404 NoSuchKey`).
6. **Packed Segment Recovery**:
   - **Committed-Reference Preflight (Non-Destructive, Strictly First)**: Before truncating or unlinking any file in `segments/`, scan all committed `OBJECTS` entries and `SEGMENTS` rows in a read-only pass:
     - For every committed `ObjectLocation::Packed { segment_id, offset, length }`: verify `segment_id` exists in `SEGMENTS` and is **not** `Retired`, `offset >= 40`, `length == meta.size`, and checked `offset.checked_add(length) <= segment.committed_len` (covering zero-length packed objects via the 40-byte header at `[offset - 40, offset)`).
     - For every non-retired segment in `SEGMENTS` (`Active` or `Sealed`): verify `seg-<id:08>.dat` exists on disk and `actual_file_len >= SegmentMeta.committed_len`.
     - If ANY preflight check fails (dangling reference to a missing or `Retired` `SEGMENTS` row, out-of-bounds record extent, missing segment file, or `actual_file_len < committed_len`): **fail fast** immediately with `StorageError::CorruptedObject` requiring operator inspection (`soko verify`), leaving **all** on-disk segment files and `SEGMENTS` rows completely untouched (preserving forensic evidence and never deleting a referenced payload file).
   - **Safe Post-Preflight Tail Truncation & Unreferenced Reclamation**: Only after the committed-reference preflight passes cleanly:
     - For every non-retired segment in `SEGMENTS` (`Active` or `Sealed`) with `actual_file_len > SegmentMeta.committed_len`: truncate trailing uncommitted bytes back to `committed_len` and durably sync the segment file.
     - For any `Retired` segment still recorded in `SEGMENTS` (e.g., crash after compaction commit and before unlink) or orphan `seg-*.dat` file in `segments/` not referenced by any committed `OBJECTS` entry or non-retired `SEGMENTS` row: unlink via `unlinkat(segments_dir_fd, ...)` and remove the retired `SEGMENTS` row.
7. **One-Time Legacy Bucket Instance ID Backfill (Writable Open Only)**: Scan `BUCKETS` in a single serialized `redb` write transaction and assign a fresh non-zero random 128-bit `BucketMeta.bucket_id` to any legacy Phase 1 row decoding with `[0u8; 16]`, preserving `created_at`, `public_read`, and all objects untouched and never modifying already-assigned non-zero IDs (skipped entirely by non-mutating `soko verify`).

---

## Hybrid Storage & Packed Object Storage (Phase 2)

- **Threshold Routing & Cross-Restart Compatibility**:
  - Newly written `PutObject` payloads with `size < packed_threshold_bytes` (when `packed_threshold_bytes > 0`; default `1 MiB` in `soko serve`, `0` disables packing) route to `ObjectLocation::Packed` (including `0`-byte objects, matching `verification/StorageEngine.lean::usePackedStorage`). Objects with `size >= packed_threshold_bytes` and `CompleteMultipartUpload` assemblies route to `ObjectLocation::Blob`.
  - For streaming `PUT` requests without a known `Content-Length` (including `StreamingSigV4`), buffer incoming bytes up to `packed_threshold_bytes`; commit via packed append if total size remains `< packed_threshold_bytes`, or spill buffered bytes into `StagedBlobWriter` as soon as length reaches `packed_threshold_bytes`.
  - `packed_threshold_bytes` governs **only** new writes: reads, deletes, `soko gc`, `soko compact`, and `soko verify` always handle both `Blob` and `Packed` objects regardless of the current threshold (including after restarting with `--packed-threshold 0`).
- **Fixed 40-Byte Record Header (Little-Endian)**:
  - Every packed record consists of a 40-byte header followed immediately by `length` raw payload bytes:
    - `magic: [u8; 4]` = `b"SKP1"`
    - `flags: u32` = `0` (reserved)
    - `generation: u64` (matches committed `ObjectMeta.generation`)
    - `key_hash: u64` (first 8 LE bytes of `SHA-256(bucket_bytes || 0x00 || key_bytes)`)
    - `length: u64` (raw payload byte count)
    - `payload_crc32c: u32` (CRC32C over the raw payload bytes)
    - `header_crc32c: u32` (CRC32C over header bytes `[0..36]`)
  - `ObjectLocation::Packed.offset` equals `record_start + 40`, pointing directly to the raw payload start so `translatePackedRange` and `sendfile` address payload slices directly.
- **Segment Rotation, Append, Live-Byte Accounting, and Sync Sequence**:
  - `SegmentMeta` stores `{ state: SegmentState (Active | Sealed | Retired), committed_len: u64, live_bytes: u64 }` (defaulting `state` to `Active` when decoding legacy records).
  - **Complete Record Footprint Accounting (`live_bytes`)**: Every committed packed record occupies `record_footprint(length) = 40 + length` bytes (fixed 40-byte header + raw payload length). `SegmentMeta.live_bytes` tracks the exact sum of `40 + length` across all committed, currently referenced `ObjectLocation::Packed` entries in that segment (`0 <= live_bytes <= committed_len`). Thus a `0`-byte packed object adds `40` bytes to both `committed_len` and `live_bytes`, and deleting or replacing it frees `40` reclaimable dead bytes.
  - **Unified Transactional Dereference Rule**: Every successful metadata transaction that deletes or replaces an existing object — including `put_packed`, `publish_blob` (large `PUT` or `CopyObject`), `complete_multipart_upload`, `delete_object`, and `DeleteObjects` (batch delete) — MUST handle the superseded/deleted location in the **same `redb` write transaction**:
    - If `ObjectLocation::Packed { segment_id, length, .. }`: atomically decrement `SEGMENTS[segment_id].live_bytes` by `40 + length` (checked against underflow) without enqueueing a file-unlink entry in `gc_queue` (packed space is reclaimed exclusively by compaction).
    - If `ObjectLocation::Blob { blob_id }`: enqueue to `gc_queue` for reader-pinned blob GC as before.
    - Failed preconditions or aborted `redb` transactions roll back automatically, leaving `live_bytes` and `committed_len` unchanged.
  - Target maximum segment size is `segment_max_bytes` (default `256 MiB`, configurable). If appending `40 + payload_len` to the active segment would exceed `segment_max_bytes` and `committed_len > 0`, mark the current active segment `Sealed` and allocate a fresh `Active` segment `seg-<id:08>.dat` via `openat(segments_dir_fd, ...)`.
  - Whenever a new segment file is created, durably sync `segments_dir_fd` (`PlatformIo::sync_dir`) **before** committing any metadata referencing that segment.
  - Append sequence (under serialized write/publication ordering, while steady-state `get_pinned` reads stay non-blocking via `DashMap` + `LocationLease` pinning):
    1. Recheck bucket existence and conditional write preconditions (`If-Match` / `If-None-Match`) before appending.
    2. Write the 40-byte header + raw payload at `segment.committed_len` and call `PlatformIo::sync_file(seg_fd, sync_mode)` **before** metadata commit.
    3. Commit `redb` updating `objects`, advancing `SegmentMeta.committed_len` and `SegmentMeta.live_bytes` by `40 + payload_len`, and applying the unified transactional dereference rule to any superseded location -> publish to `DashMap`.
  - **Live Append Failure & Uncertain-Commit Physical Boundary Reconciliation**:
    - **Known Pre-Commit Failure** (error during record write, `sync_file`, or `redb` setup before `txn.commit()` is invoked): because `committed_len` is known with certainty to remain `prev_committed_len`, immediately restore the physical segment boundary via `ftruncate(seg_fd, prev_committed_len)` + `PlatformIo::sync_file(seg_fd, sync_mode)` before releasing the write lock so no subsequent smaller append can leave a stale physical tail. If live truncation or sync fails, **fence** the segment in memory (forbidding any further appends to it; the next write seals/rolls to a fresh segment, leaving startup recovery to truncate the fenced segment's uncommitted tail safely).
    - **Uncertain `redb` Commit Outcome** (error returned by `txn.commit()`): **never** truncate or reuse `prev_committed_len` speculatively. Mark `index_dirty = true`, fence the active segment, and query authoritative `redb` (`SEGMENTS` and `OBJECTS`) under the serialized publication lock before any reuse:
      - If `redb` is readable and `SEGMENTS[seg_id].committed_len == new_committed_len`: the commit succeeded — preserve all bytes untouched, reconcile `DashMap` via `ensure_index_consistent()`, advance the active append cursor to `new_committed_len`, and un-fence.
      - If `redb` is readable and `SEGMENTS[seg_id].committed_len == prev_committed_len`: the commit rolled back — reconcile `DashMap`, then `ftruncate(seg_fd, prev_committed_len)` + `sync_file`; un-fence only if truncate/sync succeeds (otherwise keep fenced and roll to a new segment on the next write).
      - If `redb` cannot be read: **fail closed** — leave the physical file untouched (never truncating possibly-committed bytes), keep the segment fenced against any offset reuse, and return an error until `redb` recovers for reconciliation or startup recovery runs.
  - Checked arithmetic (`u64::checked_add`) validates `offset + length <= committed_len` on both write and read.
- **Online & Offline Compaction**:
  - **Eligibility**: Compaction selects `Sealed` segments where `committed_len > live_bytes` and dead ratio `(committed_len - live_bytes) / committed_len >= compact_min_dead_ratio` (default `0.5`). Offline `soko compact` (and `--force` / online threshold check when `seal_active` applies) may also seal an `Active` segment with reclaimable dead bytes so single-segment workloads can compact cleanly.
  - **Execution**:
    1. Open source segment(s) with dedicated cache-bypassing maintenance FDs (`F_NOCACHE` set before read on macOS; `POSIX_FADV_DONTNEED` on Linux) acquired under the `max_write_maintenance_fds` reserve semaphore so compaction sweeps never evict the hot read working set or exceed `RLIMIT_NOFILE`.
    2. Stream live candidate entries (verifying header/payload CRC32C and preserving each entry's original `generation` in the replacement header) into a newly created replacement segment opened with `cold_write = true`, syncing both the replacement segment file and `segments_dir_fd` completely before any metadata mutation.
    3. Under the serialized publication lock: in a single `redb` batch transaction, perform same-generation physical relocation for each copied candidate **only if** its live `redb` entry still matches the exact scanned `(generation, location)` (preserving `generation`, `etag`, `last_modified`, `size`, `content_type`, and `user_meta`, and skipping entries concurrently overwritten or deleted). Set the replacement segment's `committed_len` to the total bytes written and synced (`sum(40 + length)` over all copied candidates) and set its `live_bytes` strictly to `sum(40 + length)` over the entries that **actually relocated** (any skipped candidate is accurately accounted as dead bytes in the replacement segment). Update `DashMap` for relocated entries (allowing same-generation location update only from this exact compare-and-relocate path), mark old segment(s) `Retired`, and register `FileKey::Segment(old_id)` pending reclamation in `LeaseTable`.
    4. Unlink each `Retired` segment, invalidate `FileKey::Segment(old_id)` from the `moka` FD cache, and remove its `SEGMENTS` row **only after** its `LocationLease` active reader count reaches `0` (immediately when `0`, or on subsequent GC/compaction/lease-drain sweeps once active readers finish).
  - Online background compaction in `soko serve` runs on a configurable timer (`--compact-interval-secs`, default `60`, `0` disables) on the blocking I/O pool without blocking HTTP workers. Offline `soko compact` acquires the exclusive `redb` lock and runs synchronously.
- **Offline `soko verify` vs Startup Recovery Separation**:
  - **Non-Mutating Writer-Excluding Offline Verification (`soko verify`)**: `soko verify` opens `metadata.db` via a dedicated non-mutating offline verification path (`StorageEngine::verify_offline` using `redb::ReadOnlyDatabase`) **without** taking a separate preceding exclusive lock and **without** running startup recovery, GC sweeps, in-place database repair, or segment tail truncation, preserving all on-disk files untouched. `redb::ReadOnlyDatabase` acquires and holds a shared lock (`LOCK_SH`) on `metadata.db` for the entire lifetime of verification, which excludes concurrent writers (`soko serve`, `soko compact`, `soko gc`, `soko bucket` all take `LOCK_EX` and conflict cleanly) with zero self-conflict on an idle store:
    - **Active Writer Conflict (`DatabaseAlreadyOpen` -> `StorageError::DatabaseLocked`)**: exits `1` with a clear lock error when a writer holds `metadata.db`.
    - **Unclean / Repair-Required Metadata (`redb::DatabaseError::RepairAborted`)**: If `metadata.db` has unclean allocator state requiring crash repair (for example after an abrupt crash mid-transaction), `ReadOnlyDatabase` cannot inspect tables without mutating the database. `soko verify` MUST **not** repair `metadata.db` in place and MUST **not** report success; it exits non-zero (`1`) with a distinct, explicit diagnostic stating that `metadata.db` requires crash repair and that all original metadata and segment files were left untouched (instructing the operator to recover via `soko serve` or inspect a copy).
    - **Readable Metadata**: Inspects authoritative `OBJECTS` and `SEGMENTS` tables against `objects/` and `segments/` with the following explicit outcomes:
      - For every non-retired `SegmentMeta` in `SEGMENTS`:
        - Missing `seg-<id:08>.dat`: **fail** (corruption: missing segment file).
        - `actual_len < committed_len`: **fail** (corruption: truncated segment).
        - `actual_len > committed_len`: **fail** with an explicit diagnostic reporting `actual_len` vs `committed_len` while **preserving the on-disk file untouched** (a subsequent `soko serve` startup recovery will truncate the uncommitted tail back to `committed_len`).
        - `actual_len == committed_len`: **pass** segment length check.
      - For every `ObjectLocation::Blob`: verify file exists and `actual_len == meta.size`.
      - For every `ObjectLocation::Packed`: verify `segment_id` exists in `SEGMENTS` and is not `Retired`, `offset >= 40`, `offset.checked_add(length) <= segment.committed_len`, `length == meta.size`, and that the on-disk 40-byte header + payload pass `magic`, `header_crc32c`, `generation == meta.generation`, `key_hash`, `length`, and `payload_crc32c` validation.
  - **Server Startup Recovery (`soko serve` / `StorageEngine::open`)**: retains `redb` exclusive open/repair, automatic truncation of trailing uncommitted bytes (`actual_len > committed_len` -> truncate to `committed_len` + sync), and fail-fast abort on missing or short segments (`actual_len < committed_len`).

---

## Multipart Upload Durable State Machine

Tracked in `redb`'s `multipart` table with explicit state transitions: `Active -> Completing -> Completed | Active | Aborted` (where `Completing -> Active` occurs on live pre-commit failure or startup crash recovery, and `Completing -> Aborted` occurs when `AbortMultipartUpload` reconciles a stranded `Completing` record after a failed rollback write).

- **Ownership**: Each `upload_id` is permanently bound to `(bucket, key)`.
- **UploadPart**:
  - Writes part payload to `tmp/mp-<upload_id>-<part_num>-<ulid>.part` via `openat(tmp_dir_fd, ...)`.
  - Executes the mode-appropriate durability barriers **before** metadata publication: file sync (`fdatasync` on Linux; `F_FULLFSYNC` in `strict` / `F_BARRIERFSYNC` in `barrier` on macOS) followed by `tmp_dir_fd` sync (`fsync` on Linux; `F_FULLFSYNC`/`F_BARRIERFSYNC` on macOS; skipped in `relaxed`).
  - If either file sync or `tmp_dir_fd` sync fails, aborts without updating `redb`, removes the failed temporary file (best effort), and preserves any previously committed part for that `part_number` untouched and unqueued for GC.
  - Only after both durability barriers succeed, commits `(part_number, etag, size, path)` in `redb` (replacing any prior upload of the same `part_number` and queueing the superseded part file for GC) and then acknowledges `UploadPart`. Rejected if upload state is not `Active`.
- **CompleteMultipartUpload**:
  - Serialized against `AbortMultipartUpload` and concurrent `UploadPart` via per-upload lock.
  - Validates strictly ascending part numbers (`1..=10000`), matching client-supplied ETags, and S3 minimum part size rules (all parts except last >= 5 MiB).
  - Transitions state to `Completing`, assembles the final immutable blob in `tmp/` (streaming concatenation via `PlatformIo::copy_file_seam` — `copy_file_range` on Linux or streaming copy on macOS; `clonefile` is used only for whole-file `CopyObject`), syncs the assembled file, renames via `renameat` + `shard_dir_fd` sync, and atomically commits final `ObjectMeta` (with multipart ETag `"<md5-of-raw-part-md5s>-<part-count>"`), `Completed` state, and the unified transactional dereference rule for any superseded `Blob` or `Packed` location in a single `redb` transaction followed by `DashMap` publication under the serialized publication lock.
  - **Live Pre-Commit Failure & Uncertain Commit Recovery**:
    - On a known pre-commit failure (during assembly, file sync, `renameat`, or `shard_dir_fd` sync), while still holding the per-upload lock, reclaim only the unreferenced assembled output created by this attempt (the staging file in `tmp/` or the unreferenced renamed blob in `objects/`), preserve any existing object at `(bucket, key)` and all recorded part files intact, transition `Completing -> Active` in `redb`, and return an error so the client may retry `CompleteMultipartUpload` or call `AbortMultipartUpload` without restarting the server.
    - If the final `redb` commit outcome is uncertain, query `redb` under the per-upload lock before performing any rollback or cleanup: if `redb` records `Completed`, preserve the committed blob and `Completed` record (never unlinking the committed blob) and publish `ObjectMeta` to `DashMap` under the serialized publication lock; if `redb` still records `Completing`, proceed with rollback to `Active` and reclamation of the unreferenced assembled output; if `redb` cannot be read, skip rollback and blob cleanup and return an error so a later retry, abort, or startup recovery resolves the authoritative `redb` state once storage recovers.
    - If the live `Completing -> Active` rollback write itself fails (for example, under transient `ENOSPC`), release the per-upload lock and return an error while leaving all recorded parts intact. Once storage recovers, because the per-upload lock guarantees no prior completion is still in flight, a subsequent `CompleteMultipartUpload` that observes `Completing` in `redb` under the per-upload lock reconciles `Completing -> Active` and retries completion on the recorded parts.
  - **Crash / Restart Recovery**:
    - If the server crashes after persisting `Completing` and before the final atomic `redb` commit (including after `renameat`), startup recovery reverts the record to `Active` with its recorded parts intact so the client can retry `CompleteMultipartUpload` or call `AbortMultipartUpload`; any unreferenced assembled output in `tmp/` or `objects/` is reclaimed by the recovery sweeps.
    - If the server crashes after the final atomic `redb` commit before acknowledging the client, `Completed` and `ObjectMeta` are already authoritative; retrying `CompleteMultipartUpload` returns the committed `ETag` idempotently (or `NoSuchUpload` after GC expiry).
- **AbortMultipartUpload**: Serialized via the per-upload lock. Transitions `Active -> Aborted` — and also reconciles an unheld stranded `Completing -> Aborted` record left by a failed live rollback write once storage recovers (after checking `redb` to confirm the upload is not `Completed`) — prevents subsequent `UploadPart`/`Complete`, and queues all recorded part files for GC.

---

## OS-Specific Disk & I/O Optimizations (`PlatformIo`)

Both **macOS** and **Linux** are first-class host platforms. `soko-storage` isolates OS-specific syscalls behind a `PlatformIo` abstraction:

| Capability | Linux (`ext4`/`XFS`/`btrfs`/`NVMe`) | macOS (`Darwin`/`APFS`) |
|------------|-------------------------------------|-------------------------|
| **Zero-copy transfer** | `sendfile(out_fd, in_fd, &off, len)` + `TCP_CORK`/`MSG_MORE`; optional `kTLS` | Explicit header write loop (`TCP_NOPUSH`) + BSD `sendfile(fd, s, off, &len, NULL, 0)` (bypass for 0-byte body) |
| **Read-ahead / cache hints** | `posix_fadvise` (`SEQUENTIAL`, `RANDOM`, `WILLNEED`, `DONTNEED` after `fdatasync`) + `O_NOATIME`; separate maintenance opens | `fcntl(F_RDAHEAD, 0/1)`, `fcntl(F_RDADVISE)` for range prefetch, `fcntl(F_NOCACHE, 1)` set **before** I/O on dedicated compaction/cold-write opens |
| **Durability sync** | `fdatasync` file + `fsync(dir_fd)` | `fcntl(F_FULLFSYNC)` (`strict`) / `fcntl(F_BARRIERFSYNC)` (`barrier`) on file and `dir_fd` |
| **Preallocation** | `fallocate(FALLOC_FL_KEEP_SIZE)` with graceful fallback if unsupported/partial | `fcntl(F_PREALLOCATE, &fstore_t)` (`F_ALLOCATECONTIG \| F_ALLOCATEALL` -> `F_ALLOCATEALL`) with graceful fallback if unsupported/partial |
| **Fast object copy** | `ioctl(FICLONE)` -> `copy_file_range()` -> streaming fallback (whole-file same-FS single-part `Blob` `CopyObject`) | APFS `clonefileat`/`clonefile(2)` -> streaming fallback (whole-file same-FS single-part `Blob` `CopyObject`) |
| **Parallel disk reads** | `pread`/`preadv` baseline; benchmark-gated `io_uring` (Phase 3) | `pread`/`preadv` on tuned blocking I/O pool (Phase 3 `F_RDADVISE` tuning) |

### Fast Same-FS `CopyObject` & Preallocation Rules (Phase 2)

- **Whole-File Clone Eligibility**: `copy_object` uses the zero-read CoW/in-kernel fast path (`clonefileat`/`clonefile` on macOS; `FICLONE` then `copy_file_range` on Linux) when: (1) source is `ObjectLocation::Blob`, (2) destination will be stored as `Blob` (`size >= packed_threshold_bytes`), and (3) source `ETag` is already a single-part 32-hex MD5 ETag (no `'-'`). The clone targets a new staging file in `tmp/`, syncs per `SyncMode`, atomically `renameat`s into `objects/<h0>/<new_blob_id>`, syncs `shard_dir_fd`, and publishes with the preserved single-part MD5 ETag. On `ENOTSUP`/`EXDEV`/`EINVAL`/`ENOSYS` (or if source is a multipart-ETag blob needing fresh single-part MD5 calculation, or a packed slice), it transparently falls back to streaming copy (routing to packed storage when `size < packed_threshold_bytes`).
- **Preallocation**: `begin_blob_write(Some(len))` invokes best-effort `PlatformIo::preallocate(fd, len)` when `len > 0`. Failure or partial allocation never fails the write and never changes logical file length.

### `sendfile` & HTTP/1.1 Framing Contract (Phase 2)

To avoid corrupting HTTP/1.1 keep-alive streams (RFC 9112 §6.3) or stalling Tokio network workers:
- **Eligibility & Dispatch (`--zero-copy auto|off`)**:
  - Plaintext HTTP/1.1 connections with `--zero-copy auto` run a lightweight connection driver that maintains a `read_buf` and exclusive socket ownership.
  - **Unified Body-Free Request-Framing Gate (All Direct Responses)**: Before writing **any** raw response bytes — across `GET` (`200`, `206`, `304`, and all errors such as `400`/`403`/`404`/`412`/`416`/`500`) and `HEAD` (all statuses) — the raw driver MUST verify that the parsed request is an object `GET` or `HEAD` route AND is provably body-free: **no** `Transfer-Encoding` header, **no** `Expect`/`Upgrade` framing transition, and either no `Content-Length` header or a single unambiguous validated `Content-Length: 0` (multiple/conflicting/malformed `Content-Length` headers or any positive `Content-Length > 0` are treated as ineligible). Only requests passing this single unified gate are framed directly without sharing socket writes with Hyper's buffered body writer.
  - **Pre-Write Handoff for Ineligible Requests**: Any non-eligible plaintext request — including body-bearing or chunked `GET`/`HEAD` requests, ambiguous or malformed request framing, `PUT`, `POST`, `DELETE`, `CopyObject`, `ListBuckets`, `ListObjectsV2`, or `--zero-copy off` — MUST hand off `PrefixedIo { prefix: read_buf, stream }` containing the complete original unread buffered bytes in exact wire order to `hyper::server::conn::http1` (keep-alive enabled) **before** writing any raw response bytes.
  - TLS (`rustls`) and HTTP/2 connections always use Hyper-managed `pread` streaming.
- **0-Byte `GET` vs `HEAD` vs `304` Framing**:
  - **0-Byte `GET` (`200 OK`, `meta.size == 0`)**: bypasses `sendfile` completely (Darwin `sendfile` interprets input `*len == 0` as "send through EOF") and writes serialized HTTP/1.1 response headers with `Content-Length: 0` (plus `ETag`, `Last-Modified`, `Accept-Ranges: bytes`, `Content-Type`, and user metadata) and zero body bytes.
  - **`HEAD` (`200`, `304`, `404`, `412`, etc.)**: bypasses `sendfile` and writes **zero wire body bytes** on every status (RFC 9110 §9.3.2), preserving status-specific headers — including `Content-Length: <meta.size>` (NOT `0`) on `200 OK` and `ETag`/`Last-Modified`/`x-amz-request-id` on `304`/errors.
  - **`304 Not Modified` (`GET` or `HEAD`)**: bypasses `sendfile` and writes **zero wire body bytes** (RFC 9110 §15.4.5) with `ETag`, `Last-Modified`, and `x-amz-request-id` headers.
- **Darwin `sendfile` Framing & Short-Header Hazard Mitigation (`sendfile(fd, s, offset, &len, NULL, 0)`)**:
  - **Why Non-Null `sf_hdtr` Is Not Used Under Backpressure/Interruption (Explicit Scope Decision)**: In Apple XNU (`bsd/kern/uipc_syscalls.c` and `sys_generic.c`), `sendfile` with a non-null `sf_hdtr` writes header iovecs via `writev_nocancel` and then enters the file-sending loop **without verifying that all header bytes completed** (short header writes under socket backpressure or signal interruption are converted to short successes). This can interleave file bytes onto the wire before the HTTP response header finishes, and the single combined output `*len` cannot disambiguate partial-header plus body progress. Because userspace cannot guarantee atomic kernel header completion inside `sf_hdtr` across arbitrary backpressure and signal delivery, Darwin zero-copy adopts the safe two-step framing below while retaining native BSD `sendfile(2)` zero-copy payload transfer.
  - **Header Completion + `TCP_NOPUSH` Coalescing**: Set `TCP_NOPUSH = 1` (best-effort packet coalescing, always cleared to `0` after transfer), then complete the entire serialized HTTP/1.1 response header via an explicit `write` loop (handling partial writes, `EINTR`, and `EAGAIN`) **before** invoking Darwin `sendfile`. If the header write fails mid-header, close/drop the TCP connection immediately without calling `sendfile`.
  - **Bounded `sendfile` with `hdtr = NULL`**: Once `header_bytes_remaining == 0`, loop `sendfile(fd, s, file_offset, &len, NULL, 0)` while `file_bytes_remaining > 0`:
    - Set input `*len` to `requested = file_bytes_remaining.min(MAX_SENDFILE_CHUNK)` (checked `<= off_t::MAX`, strictly `> 0`, **never** `0`).
    - Inspect return `status` and output `sent = output_len as u64` separately (`sent <= requested`; because `hdtr = NULL`, `sent` counts **exclusively** file payload bytes with zero header/body ambiguity).
    - On `status == 0`, OR on `status == -1` with recoverable `EINTR` or `EAGAIN`, consume `sent` **exactly once**: advance `file_offset = file_offset.checked_add(sent)` and decrement `file_bytes_remaining -= sent`.
    - If `file_bytes_remaining == 0`: clear `TCP_NOPUSH = 0`; exact response transfer is **complete** (socket is eligible for keep-alive reuse if negotiated).
    - If `status == -1 && (errno == EINTR || errno == EAGAIN)`: recoverable partial/zero progress; resume the loop from the updated `(file_offset, file_bytes_remaining)` (retrying on `EINTR` or waiting for socket writability on `EAGAIN`).
    - If `status == 0` while `file_bytes_remaining > 0`:
      - If `sent == requested` (a clamped chunk finished cleanly): continue the loop from the updated positions.
      - If `sent < requested`: the kernel reached **premature file EOF** before delivering the advertised response bytes (no `EINTR`/`EAGAIN` occurred); abort immediately and close the TCP connection.
    - On any other `status == -1` error: abort immediately and close the TCP connection.
- **Linux `sendfile` + `TCP_CORK`**: set `TCP_CORK = 1` before writing headers and looping `sendfile(out_fd, in_fd, &mut off, count)` until `file_bytes_remaining == 0` (aborting on `n == 0` premature EOF), and always clear `TCP_CORK = 0` afterward.
- **Blocking Disk Fault Isolation & Keep-Alive Reuse**: execute `sendfile` transfer loops on the dedicated blocking I/O pool (`spawn_blocking`) holding the `PinnedObject` lease (works identically for both `Blob` and `Packed` physical offsets within `[entry.offset, entry.offset + entry.length)`) and exclusive ownership of the socket (acquiring any `FdPermit` off the blocking pool per the `FdProvider` rule above). Return the socket to the async connection loop for HTTP/1.1 keep-alive reuse **only** when BOTH (1) the request passed the unified body-free request-framing gate (so the exact next-request boundary in `read_buf` is known with zero unconsumed request body bytes) AND (2) exact response framing completed (`header_bytes_remaining == 0 && file_bytes_remaining == 0` for `200`/`206` `GET`, exact header-only completion for `HEAD`/`304`/`0`-byte `GET`, or exact header + complete S3 XML error body write for any direct non-`HEAD` error response), honoring `Connection: close` and HTTP/1.0 semantics and preserving any buffered pipelined next-request bytes in `read_buf` (or closing cleanly with `Connection: close`).
- **Mid-Body Error Close**: any mid-body I/O error or premature file EOF closes/drops the TCP connection immediately so no subsequent response can ever be written on a desynchronized stream.

---

## HTTP Boundary: Range & Conditional Evaluation

Evaluated against a single `PinnedObject` snapshot:

1. **Conditionals (RFC 9110 §13)**:
   - `If-Match`: strong comparison against tag list or `*`. Fails with `412 Precondition Failed` on mismatch or missing object.
   - `If-Unmodified-Since`: evaluated only when `If-Match` is absent (`412`).
   - `If-None-Match`: **weak comparison** against tag list or `*`. On match: `304 Not Modified` for `GET`/`HEAD`, `412` for `PUT`/`DELETE`.
   - `If-Modified-Since`: evaluated only on `GET`/`HEAD` when `If-None-Match` is absent (`304`).
   - `If-Range` (when present with `Range`, RFC 9110 §13.1.5):
     - **Entity-tag value**: evaluated with RFC 9110 strong comparison (`ETag` must be a strong validator matching the pinned object's strong `ETag`); on match, evaluate `Range` and serve `206` (or `416` if unsatisfiable); otherwise ignore `Range` and return `200` full object.
     - **HTTP-date value**: per RFC 9110 §13.1.5 and §8.8.2.2, an HTTP-date matches only if the validator is **both** provably strong (no two distinct representations can share that second-resolution timestamp) **and** exactly equal to `Last-Modified`. Because `ObjectMeta.last_modified` has 1-second resolution and `soko` allows same-second overwrites without a separate strong-date proof, Phase 1 cannot establish HTTP-date strength: date-based `If-Range` never authorizes `206` on timestamp equality alone and falls back to ignoring `Range` and returning `200` with the full current object.
2. **Range Resolution (RFC 9110 §14)**:
   - Supported on `GET` (and `HEAD` returns `Accept-Ranges: bytes` + `Content-Length` without slicing body).
   - Malformed `Range` syntax or unsupported range unit (anything other than `bytes`): ignored -> return `200` full object.
   - Multi-range requests (`bytes=0-10, 20-30`): fixed Phase 1 policy is to ignore multi-range and return `200` full object (consistent with S3 single-range semantics; `multipart/byteranges` is not required for S3 compatibility).
   - Unsatisfiable single range (empty object, `start >= size`, `start > end`, `suffix = 0`, overflowing integer): return `416 Range Not Satisfiable` with `Content-Range: bytes */<size>`.
   - Satisfiable single range: compute `phys_offset = entry.offset.checked_add(r_start)` and return `206 Partial Content`.

---

## Formal Verification & Boundary Obligations

Lean 4 proofs in `verification/` verify the mathematical core:
- [ByteRange.lean](../../verification/ByteRange.lean): Resolved range bounds, positive length, clamping, and `416` rejection.
- [StorageEngine.lean](../../verification/StorageEngine.lean): Packed append/disjointness/bounds transitions, reader-pinned immutable overwrite isolation, safe unpinned retirement, and compaction read-equivalence.
- [Conditional.lean](../../verification/Conditional.lean): RFC 9110 strong `If-Match`, weak `If-None-Match`, tag lists, `*` on missing objects, and date-header precedence.

**Rust-to-Lean Boundary Obligations** (enforced via unit/property/integration tests in Rust):
- ASCII `Range` header parsing and `u64` / `off_t` checked arithmetic conversion.
- Real filesystem crash-consistency fault tests across `rename`, `redb` commit, and compaction boundaries.
- HTTP/1.1 framing and keep-alive compliance tests for `sendfile` and `pread` paths.

## References

See [design-docs/references/README.md](../references/README.md).
