# Phase 2: Packed Object Storage Codec, Record Framing, and Compaction Helpers

**Plan ID**: `phase2-storage-packed-core`
**Status**: Ready
**Design Reference**: `design-docs/specs/design-storage-engine.md#hybrid-storage--packed-object-storage-phase-2`
**Created**: 2026-12-03
**Last Updated**: 2026-12-03
**Depends On**: `phase2-foundation`

---

## Intent and Repository Context

Implement the self-contained Packed Object Storage binary record format (`SKP1` 40-byte little-endian CRC32C header), record verification, segment naming/bounds helpers, active-segment append/fencing state machine, and compaction selection/streaming helpers in `crates/soko-storage/src/packed.rs` and `crates/soko-storage/src/compaction.rs`. Keeping these modules cleanly separated keeps `engine.rs` and `maintenance.rs` compact (< 1000 lines) and lets unit verification run in parallel in Wave 2.

### Non-Goals
- Do not modify `engine.rs`, `operations.rs`, `multipart.rs`, `maintenance.rs`, or `fd.rs` here (wired in Wave 3 `phase2-storage-engine-integration`).
- Do not change `verification/StorageEngine.lean`; preserve exact alignment with `usePackedStorage`, `translatePackedRange`, `packed_range_bounds`, `packed_no_cross_object_leak`, and `compaction_preserves_reads`.

---

## Target Files and Exact Contracts

### 1. `crates/soko-storage/src/packed.rs`
- Constants & naming:
  - `pub const PACKED_MAGIC: [u8; 4] = *b"SKP1";`
  - `pub const PACKED_HEADER_LEN: u64 = 40;`
  - `pub fn segment_file_name(segment_id: u32) -> String` (`format!("seg-{segment_id:08}.dat")`)
  - `pub fn parse_segment_file_name(name: &str) -> Option<u32>` (strictly accepts `seg-<8 ascii digits>.dat` and rejects everything else)
  - `pub fn use_packed_storage(threshold: u64, object_size: u64) -> bool` (`threshold > 0 && object_size < threshold`, matching `StorageEngine.lean::usePackedStorage`)
  - `pub fn record_footprint(payload_len: u64) -> Result<u64, StorageError>` (`PACKED_HEADER_LEN.checked_add(payload_len)` -> `CorruptedObject` on overflow)
  - `pub fn compute_key_hash(bucket: &str, key: &str) -> u64`: first 8 little-endian bytes of `SHA-256(bucket.as_bytes() || [0u8] || key.as_bytes())`.
- 40-byte little-endian header codec:
  ```rust
  #[derive(Debug, Clone, Copy, PartialEq, Eq)]
  pub struct PackedRecordHeader {
      pub flags: u32,
      pub generation: u64,
      pub key_hash: u64,
      pub length: u64,
      pub payload_crc32c: u32,
      pub header_crc32c: u32,
  }
  ```
  - Wire layout: `[0..4]` `magic` (`SKP1`), `[4..8]` `flags` (0), `[8..16]` `generation`, `[16..24]` `key_hash`, `[24..32]` `length`, `[32..36]` `payload_crc32c`, `[36..40]` `header_crc32c` (`crc32c::crc32c(&buf[0..36])`).
  - `pub fn encode_record_header(generation: u64, bucket: &str, key: &str, payload: &[u8]) -> ([u8; 40], PackedRecordHeader)`
  - `pub fn encode_record_header_with_crc(generation: u64, key_hash: u64, length: u64, payload_crc32c: u32) -> [u8; 40]`
  - `pub fn decode_record_header(bytes: &[u8; 40]) -> Result<PackedRecordHeader, StorageError>`: checks `magic == PACKED_MAGIC`, `flags == 0`, and `header_crc32c == crc32c(&bytes[0..36])` -> `CorruptedObject` on mismatch.
  - `pub fn verify_packed_record(io: &dyn PlatformIo, seg_fd: BorrowedFd<'_>, committed_len: u64, bucket: &str, key: &str, meta: &ObjectMeta) -> Result<(), StorageError>`:
    - Extracts `ObjectLocation::Packed { segment_id: _, offset, length }`.
    - Validates `offset >= PACKED_HEADER_LEN`, `length == meta.size`, `offset.checked_add(length) <= Some(committed_len)`.
    - Reads 40-byte header at `offset - 40` via `pread_exact` loop, decodes & verifies `header.generation == meta.generation`, `header.key_hash == compute_key_hash(bucket, key)`, `header.length == length`.
    - Streams payload `[offset, offset + length)` in bounded 64 KiB chunks computing incremental `crc32c::crc32c_append` and verifies equality with `header.payload_crc32c`.
- Active segment writer & fencing state:
  - `pub struct ActiveSegmentState { pub active_segment_id: Option<u32>, pub fenced_segments: HashSet<u32>, pub in_flight_compaction_segments: HashSet<u32> }`
  - Helper `pub fn should_rotate_segment(committed_len: u64, record_bytes: u64, segment_max_bytes: u64) -> bool`: returns `committed_len > 0 && committed_len.saturating_add(record_bytes) > segment_max_bytes` (so a single record larger than a small `segment_max_bytes` still fits in an empty fresh segment without infinite rotation).
  - Helper `pub fn write_and_sync_packed_record(io: &dyn PlatformIo, seg_fd: BorrowedFd<'_>, record_start: u64, header: &[u8; 40], payload: &[u8], sync_mode: SyncMode) -> Result<(), StorageError>` using `pwrite_all` + `sync_file`.
  - Helper `pub fn rollback_uncommitted_tail(io: &dyn PlatformIo, seg_fd: BorrowedFd<'_>, prev_committed_len: u64, sync_mode: SyncMode) -> Result<(), StorageError>` calling `ftruncate_file` + `sync_file`.

### 2. `crates/soko-storage/src/compaction.rs`
- Pure selection & accounting helpers (invoked by `maintenance.rs` in Wave 3):
  - `pub struct CandidateEntry { pub bucket: String, pub key: String, pub meta: ObjectMeta }`
  - `pub struct CopiedEntry { pub bucket: String, pub key: String, pub old_meta: ObjectMeta, pub new_offset: u64 }`
  - `pub fn dead_bytes(seg: &SegmentMeta) -> u64` (`seg.committed_len.saturating_sub(seg.live_bytes)`)
  - `pub fn is_segment_eligible(seg: &SegmentMeta, opts: &CompactOptions) -> Result<bool, StorageError>`:
    - Rejects non-finite or out-of-range `min_dead_ratio` (`!(opts.min_dead_ratio > 0.0 && opts.min_dead_ratio <= 1.0)`) with `StorageError::InvalidArgument`.
    - Ignores `SegmentState::Retired` and `committed_len == 0` or `dead == 0`.
    - For `Active` segments, eligible only if `opts.seal_active || opts.force`.
    - If `opts.force`: eligible whenever `dead > 0`.
    - Otherwise: eligible iff `(dead as f64) / (seg.committed_len as f64) >= opts.min_dead_ratio`.
  - `pub fn stream_copy_packed_record(io: &dyn PlatformIo, src_fd: BorrowedFd<'_>, src_committed_len: u64, dst_fd: BorrowedFd<'_>, dst_cursor: u64, bucket: &str, key: &str, meta: &ObjectMeta) -> Result<u64, StorageError>`:
    - Reads & verifies source 40-byte header + streams payload verifying `payload_crc32c` (in 64 KiB chunks, no full-segment RAM buffering).
    - Writes a fresh 40-byte header preserving exact original `meta.generation`, `key_hash`, `length`, `payload_crc32c` followed by raw payload at `dst_cursor`, returning `new_payload_offset = dst_cursor + 40`.

---

## Key Pitfalls and What NOT to Do
- **Zero-byte packed objects (`length == 0`)**: `use_packed_storage(1024, 0) == true`, `record_footprint(0) == 40`, `offset = record_start + 40`, `payload_crc32c = crc32c(&[]) = 0`. Deleting a 0-byte packed object frees `40` dead bytes! Never skip `length == 0` in header/CRC/accounting logic.
- **Checked arithmetic**: Every `offset + length`, `record_start + 40`, and `committed_len + footprint` MUST use checked `u64` arithmetic; never wrap on overflow.
- **Compaction preserves `generation`**: `stream_copy_packed_record` MUST write `meta.generation` unchanged (same-generation physical relocation, never a new generation).
- **Do not cache maintenance reads**: `compaction.rs` streams from FDs opened with `openat_read_nocache` (caller opens with `openat_read_nocache` and `openat_segment_rw(..., cold_write = true)`).

---

## Tests and Verification
- Add `crates/soko-storage/tests/packed_codec_unit.rs`:
  - Header encode/decode round-trip (non-empty and 0-byte payloads); verify exact 40-byte size and little-endian field offsets.
  - Corruption detection: bad magic, non-zero flags, 1-bit header flip (`header_crc32c`), 1-bit payload flip (`payload_crc32c`), wrong `generation`, wrong `key_hash`, `offset < 40`, `offset + length > committed_len`, `length != meta.size` -> all return `StorageError::CorruptedObject`.
  - `parse_segment_file_name`: accepts `seg-00000001.dat`, rejects `seg-1.dat`, `seg-00000001.tmp`, `other.dat`.
  - `should_rotate_segment`: empty segment (`committed_len == 0`) never rotates even if `record_bytes > segment_max_bytes`; non-empty segment rotates when exceeding `segment_max_bytes`.
  - `is_segment_eligible`: validates `min_dead_ratio` bounds (`0.0`, `-0.1`, `1.1`, `NaN` -> `InvalidArgument`), `Retired` excluded, `--force` selects any `dead > 0`, `Active` requires `seal_active || force`.
  - `stream_copy_packed_record`: copies valid packed record (including 0-byte) to a new segment preserving original `generation` and passing `verify_packed_record`; rejects corrupted source record.
- Verification commands (using authorized external build/cache locations outside the repo):
  - `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p2-storage-packed-core CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-storage-packed-core RUSTC_WRAPPER= cargo nextest run -p soko-storage --test packed_codec_unit` -> all pass.
  - `CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p2-storage-packed-core CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-storage-packed-core RUSTC_WRAPPER= cargo clippy -p soko-storage --test packed_codec_unit --lib -- -D warnings` -> exit 0.

---

## Amendment 2026-12-03 (blocked-wave-scope-or-contract, round 1)
- **Decision (External build/cache contract)**: Run every Cargo command with `CARGO_TARGET_DIR=/tmp/soko-p2-storage-packed-core CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-storage-packed-core RUSTC_WRAPPER=` after `mise exec -- env` (keeping `CARGO_HOME` at `~/.cargo`, `CARGO_TERM_QUIET=true`, and `artifactRoots: []`) so zero build/cache artifacts are written to `target/` or `.mise/cache/sccache/` and parallel Wave 2 workers never contend on build locks.

---

## Completion Criteria
- [x] `packed.rs` implements 40-byte `SKP1` codec, `verify_packed_record`, rotation, and write/rollback helpers.
- [x] `compaction.rs` implements eligibility checks and streaming CRC-verified record relocation preserving `generation`.
- [x] All `packed_codec_unit` tests and clippy pass cleanly.

## Progress Log
### Session: 2026-12-03
- **Status**: Planned (Ready for Wave 2 execution).

### Session: 2026-12-03 — implementation
- Implemented the packed record codec, verification, rotation, append/rollback helpers, and streaming compaction helpers.
- Scoped packed codec tests passed: 4/4 (see plan-local `nextest.log`).
- Scoped Clippy exited 101 on sibling-owned `crates/soko-storage/src/io_ops.rs:125` (`clippy::too_many_arguments`); rerun after the owning plan resolves it.
- Formal review and integration remain downstream.

### Session: 2026-12-03 — verification rerun
- Scoped packed codec tests passed 4/4 (`nextest-redispatch.log`).
- Scoped Clippy passed (`clippy-redispatch.log`); the earlier sibling-owned diagnostic no longer blocks the gate.
