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
| `buckets` | `bucket_name: &str` | `BucketMeta` (created_at, public_read) | Bucket registry |
| `objects` | `(bucket: &str, key: &str)` | `ObjectMeta` (CBOR/bincode) | Authoritative object metadata |
| `segments` | `segment_id: u32` | `SegmentMeta` (state, committed_len, live_bytes) | Packed segment accounting |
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
}

pub enum ObjectLocation {
    Blob { blob_id: [u8; 16] },
    Packed { segment_id: u32, offset: u64, length: u64 },
}
```

- **Single Publication Order (PUT / DELETE / CompleteMultipart / Compaction)**:
  1. Write and durably sync payload to its immutable location.
  2. Acquire the single metadata commit/publication mutex (or per-key publication lock paired with `redb`'s single-writer transaction lock).
  3. Commit the `redb` write transaction with a newly allocated monotonic `generation`.
  4. Immediately update `DashMap` while still holding the publication lock (rejecting any stale `generation <= existing.generation` defensively).
  5. Release the lock and **only then** acknowledge HTTP success to the client.
  - Because `redb` commit and `DashMap` publication occur under the same serialized writer lock, two concurrent writers to the same key can never publish out of order, and `LIST` (which scans `redb`) will not observe an acknowledged write that `GET`/`HEAD` misses.
- **Bucket, Object, and Listing Semantics**:
  - `create_bucket`: inserts into `buckets`; fails with `BucketAlreadyOwnedByYou` (`409`) if the bucket already exists.
  - `delete_bucket`: fails with `NoSuchBucket` (`404`) if absent or `BucketNotEmpty` (`409`) if any object or active multipart upload exists in the bucket.
  - `put_object` / `get_pinned` / `delete_object`: fails with `NoSuchBucket` (`404`) if the bucket does not exist. `delete_object` on a missing key in an existing bucket succeeds idempotently (`204`) unless a conditional precondition (such as `If-Match`) fails (`412`).
  - `list_objects_v2`: scans `redb`'s `objects` B-tree range for the target bucket, supporting `prefix`, `delimiter` (emitting deduplicated `CommonPrefixes`), `start_after`, `continuation_token` (opaque last-returned key/prefix), and `max_keys` (default `1000`, capped at `1000`).
  - `redb` opens `metadata.db` with an exclusive database lock; offline CLI maintenance commands (`soko bucket`, `soko gc`, `soko verify`) report a clear lock error if `soko serve` is running against the same `--data-dir`.

---

## Reader Pinning & Reclamation Safety

To prevent a GC/compaction race between `DashMap` lookup and file `open()` (where a reader holds `Arc<ObjectMeta>` before an FD is opened):

- **Pin-at-Lookup (`PinnedObject`)**:
  - `storage.get_pinned(bucket, key)` atomically looks up `Arc<ObjectMeta>` and increments an atomic reader lease counter (`LocationLease`) for its immutable `FileKey` (`Blob(blob_id)` or `Segment(segment_id)`) **before** releasing the lookup guard.
  - All response headers (`Content-Length`, `ETag`, `Last-Modified`) and payload bytes are derived from the same `PinnedObject` snapshot.
  - The `LocationLease` stays alive until the full HTTP response transfer finishes (or is dropped on cancellation).
- **Safe Reclamation**:
  - A superseded blob or compacted segment is eligible for `unlink()` only when: (a) no committed `redb` or `DashMap` entry references it, AND (b) its active `LocationLease` count is `0`.
- **FD Admission Control & Phase 2 FD LRU Cache Seam (`FdProvider`)**:
  - Descriptors are addressed strictly by immutable `FileKey` (`Blob(blob_id)` or `Segment(segment_id)`), never by mutable `(bucket, key)`.
  - Total FD budget is enforced against the effective soft `RLIMIT_NOFILE`: `pinned_dir_fds (258) + fd_cache_size + max_concurrent_reads + reserve <= RLIMIT_NOFILE`, where `reserve` covers listening/client sockets, `redb` handles, in-flight staging/multipart/compaction FDs, and transient cache-miss opens.
  - Runtime admission control acquires an `FdPermit` semaphore before opening uncached/evicted descriptors and holds the permit until actual `close()`. In Phase 1, `FdProvider` opens immutable blobs on demand via `openat(shard_dir_fd, name)` under `FdPermit` admission control (with `fd_cache_size` clamped to `0` or budgeted as a clean seam for Phase 2's `moka` FD LRU cache). At startup, if the requested `--fd-cache-size` exceeds `RLIMIT_NOFILE - (258 + max_concurrent_reads + reserve)`, `soko` clamps `fd_cache_size` with a warning (or fails fast if `RLIMIT_NOFILE` is below the minimum viable floor).
  - All reads use positioned `pread` / `sendfile` with explicit offsets, never mutating kernel file offsets.
- **Bounded Buffer Pool & Single-Block `Bytes` Fast Path**:
  - On `pread` / TLS paths, `soko-storage` maintains a bounded pool of reusable `BytesMut` buffers (default `64 KiB`–`256 KiB`). Outstanding buffer permits are held until Hyper drops the transmitted `Bytes` frame, bounding RAM even under slow clients or request cancellation.
  - When a resolved read slice satisfies `0 < slice_len <= inline_read_threshold` (default `256 KiB`), the read engine fills a **single `Bytes` frame** via a `pread_exact` loop (handling short reads and failing on premature EOF) and hands it directly to Hyper with zero intermediate channel hops. Larger slices stream in bounded chunks.
- **Thread Pool Isolation & Hardware Checksums**:
  - Async HTTP/network worker threads (`--worker-threads`) are isolated from blocking disk I/O threads (`--disk-io-threads`) so `pread`, `sendfile` disk faults, `fsync`/`F_FULLFSYNC`, and compaction never stall HTTP keep-alive event loops.
  - Packed segment records use CRC32C and SigV4 uses SHA-256 with runtime CPU feature detection (SSE4.2/SHA-NI on x86_64, ARMv8 CRC32/Crypto on Apple Silicon) and pure-Rust software fallbacks.

---

## Durable Write, Crash Recovery, and Sync Modes

### Individual Object Write (Phase 1 & Large Objects)

1. Open `tmp/<ulid>.part` via `openat(tmp_dir_fd, ...)`. If `--cold-write-threshold > 0` and the declared `Content-Length >= cold_write_threshold`, set `F_NOCACHE` **before** writing on macOS (so writes bypass UBC) and issue advisory `POSIX_FADV_DONTNEED` **after** `fdatasync` on Linux (so clean pages can be reclaimed). Normal writes remain warm in OS cache for read-after-write.
2. Stream bytes while computing `ETag`, byte length, and verifying the required SigV4 payload digest/chunk signature chain (`ExactSha256` or `StreamingSigV4`); abort and unlink staging file on mismatch.
3. Sync the staging file (`F_FULLFSYNC` in `strict` / `F_BARRIERFSYNC` in `barrier` on macOS; `fdatasync` on Linux).
4. Atomically `renameat(tmp_dir_fd, tmp_name, shard_dir_fd, blob_id)` into the pre-created pinned shard directory `objects/<h0>/`.
5. Sync `shard_dir_fd` **before** metadata publication (`F_FULLFSYNC` in `strict` and `F_BARRIERFSYNC` in `barrier` on macOS; `fsync` on Linux) so the namespace entry is durably ordered ahead of the `redb` commit. Newly created packed segments sync `segments_dir_fd` identically before their first metadata commit.
6. Under the serialized publication lock: recheck any conditional write precondition (`If-Match`/`If-None-Match`), commit `redb` (`objects` + superseded location in `gc_queue`) -> update `DashMap` -> release lock -> acknowledge write.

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
6. **Packed Segment Verification**:
   - If `actual_file_len > SegmentMeta.committed_len`: truncate trailing uncommitted bytes back to `committed_len`.
   - If `actual_file_len < SegmentMeta.committed_len`: **fail fast** on startup with an explicit integrity error requiring operator inspection (`soko verify`), never silently serving out-of-bounds offsets.

---

## Hybrid Storage & Packed Object Storage (Phase 2)

- **Threshold Routing**: `size < packed_threshold_bytes` (default `1 MiB`, `0` in Phase 1) -> `Packed`; otherwise -> `Blob`.
- **Append & Sync Sequence**:
  1. Write self-describing record header (`magic`, `generation`, `key_hash`, `length`, `crc32c`) + raw payload at current `segment.append_offset` (`entry.offset` points directly to raw payload start).
  2. Call `PlatformIo::sync_file(seg_fd, sync_mode)` **before** metadata commit.
  3. Under the serialized publication lock: commit `redb` updating `ObjectMeta` and `SegmentMeta.committed_len` -> publish to `DashMap`.
  - Checked arithmetic (`u64::checked_add`) validates `offset + length <= committed_len` on both write and read.
- **Compaction**:
  1. Read live entries from a sealed segment (using `F_NOCACHE` on macOS / `POSIX_FADV_DONTNEED` on Linux so compaction sweeps do not evict the hot read working set).
  2. Write and durably sync the replacement segment completely before any metadata change.
  3. Under the serialized publication lock: in a single `redb` batch transaction, relocate each entry **only if** its current `(generation, location)` still matches the scanned source (skipping entries overwritten concurrently), update `DashMap`, and mark the old segment retired.
  4. Unlink the old segment only after its `LocationLease` reader count reaches `0`.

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
  - Transitions state to `Completing`, assembles the final immutable blob in `tmp/` (streaming concatenation in Phase 1, with `PlatformIo::copy_file` seam for `copy_file_range` / `clonefile` in Phase 2), syncs the assembled file, renames via `renameat` + `shard_dir_fd` sync, and atomically commits final `ObjectMeta` (with multipart ETag `"<md5-of-raw-part-md5s>-<part-count>"`) + `Completed` state in a single `redb` transaction followed by `DashMap` publication under the serialized publication lock.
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
| **Zero-copy transfer** | `sendfile(out_fd, in_fd, &off, len)` + `TCP_CORK`/`MSG_MORE`; optional `kTLS` | BSD `sendfile(fd, s, off, &len, &hdtr, 0)` with `sf_hdtr` (headers + body; bypass for 0-byte body) |
| **Read-ahead / cache hints** | `posix_fadvise` (`SEQUENTIAL`, `RANDOM`, `WILLNEED`, `DONTNEED` after `fdatasync`) + `O_NOATIME`; separate maintenance opens | `fcntl(F_RDAHEAD, 0/1)`, `fcntl(F_RDADVISE)` for range prefetch, `fcntl(F_NOCACHE, 1)` set **before** I/O on dedicated compaction/cold-write opens |
| **Durability sync** | `fdatasync` file + `fsync(dir_fd)` | `fcntl(F_FULLFSYNC)` (`strict`) / `fcntl(F_BARRIERFSYNC)` (`barrier`) on file and `dir_fd` |
| **Preallocation** | `fallocate(FALLOC_FL_KEEP_SIZE)` with graceful fallback if unsupported/partial | `fcntl(F_PREALLOCATE, &fstore_t)` with graceful fallback if unsupported/partial |
| **Fast object copy** | `copy_file_range()` / `FICLONE` (whole-file same-FS `CopyObject`; streaming copy for packed slices & multipart) | APFS `clonefile(2)` (whole-file same-FS `CopyObject`; streaming copy for packed slices & multipart) |
| **Parallel disk reads** | `pread`/`preadv` baseline; benchmark-gated `io_uring` (Phase 3) | `pread`/`preadv` on tuned blocking I/O pool + `F_RDADVISE` |

### `sendfile` & HTTP/1.1 Framing Contract (Phase 2)

To avoid corrupting HTTP/1.1 keep-alive streams (RFC 9112 §6.3) or stalling Tokio network workers:
- A raw `sendfile` response has **exclusive ownership** of an eligible plaintext HTTP/1.1 connection; it never shares socket writes with Hyper's buffered body writer.
- **0-byte bodies**: bypass `sendfile` completely and write headers only (Darwin `sendfile` interprets `len == 0` as "send through EOF").
- **Darwin `sf_hdtr` accounting**: macOS `sendfile` includes header bytes in the returned `len` and may report partial progress alongside `EAGAIN`. Track `header_bytes_remaining` separately from `file_offset` / `file_bytes_remaining`, advancing `file_offset` **only** by body bytes transmitted past `header_bytes_remaining`.
- **Blocking disk fault isolation**: because `sendfile` can block on cold-cache disk page faults even when the socket is writable, execute `sendfile` transfer loops on the dedicated blocking I/O pool (not directly on Tokio network worker threads).
- Pipelined buffered request bytes are either preserved cleanly across the socket handoff or pipelining is rejected/closed on the fast path.
- Any mid-body I/O error or unexpected EOF closes the TCP connection immediately so no subsequent response can be written on a desynchronized stream.
- TLS (`rustls`) and HTTP/2 connections always use Hyper-managed `pread` streaming unless a dedicated kTLS integration preserves framing and flow control.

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
