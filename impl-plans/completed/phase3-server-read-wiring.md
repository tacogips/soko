# Phase 3: Server Read-Path Wiring (`ops_object.rs` & `fast_read.rs`)

**Plan ID**: `phase3-server-read-wiring`
**Status**: Completed
**Design Reference**: `design-docs/specs/design-storage-engine.md#phase-3-extreme-nvme-read-scaling`, `design-docs/specs/architecture.md#layer-breakdown`
**Created**: 2026-12-03
**Last Updated**: 2026-12-03
**Depends On**: `phase3-storage-engine-wiring`, `phase3-server-config`

---

## Intent and Repository Context

Wire the opt-in L1 tail/footer slice cache, advisory OS read hints, and `ReadBackend` (single-block owned reads + deadlock-free batched streaming) into both server read paths — Hyper (`crates/soko-server/src/ops_object.rs`) and plaintext HTTP/1.1 zero-copy (`crates/soko-server/src/fast_read.rs`) — strictly AFTER authentication, `get_pinned`, cross-bucket derivative provenance checks, and RFC 9110 conditional/range evaluation, while preserving Phase 2 `sendfile()` and bounded streaming on cache bypass and keeping `ops_object.rs` strictly under 1000 lines.

### Non-Goals
- Do not modify `crates/soko-storage/`, `crates/soko-s3-core/`, `crates/soko-client/`, `server.rs`, `config.rs`, or `cli.rs`.
- Do not add inline tests inside `crates/soko-server/src/ops_object.rs` (currently 898 lines; put all new tests in `crates/soko-server/tests/phase3_read_paths.rs` so `ops_object.rs` stays well under 1000 lines).
- Do not change `HEAD`, `304`, `412`, `416`, or `0`-byte response wire framing.

---

## Target Files and Exact Contracts

### 1. `crates/soko-server/src/ops_object.rs` (keep strictly `< 1000` lines)
- Imitate existing `ops_object::get` flow in `crates/soko-server/src/ops_object.rs:286-411`.
- Wrap `pinned` in `Arc::new(pinned)` after `get_pinned` + `check_provenance` + `evaluate_get_head`.
- Compute `let is_partial_range = status == StatusCode::PARTIAL_CONTENT;` and `let is_packed = matches!(pinned.meta.location, soko_storage::ObjectLocation::Packed { .. });`.
- Inside the `(status == OK || status == PARTIAL_CONTENT) && method != HEAD && length > 0` branch:
  1. **L1 Tail Cache Hit (Zero Disk Syscalls)**: call `engine.try_get_tail_cached(&pinned, offset, length)` -> on `Some(data)`, set `*response.body_mut() = Full::new(data)...` and return `Ok(response)` immediately without calling `open_reader_async`!
  2. **Admitted L1 Tail Cache Miss Fill**: if `engine.is_tail_cache_eligible(&pinned, offset, length)`: call `engine.try_read_and_cache_tail_async(&pinned, offset, length, is_partial_range).await.map_err(storage_error)?`:
     - `Some(data)` -> set `*response.body_mut() = Full::new(data)...` and return `Ok(response)`.
     - `None` (byte budget declined / bypass) -> fall through seamlessly to step 3!
  3. **Ordinary `ReadBackend` Path (Inline Single-Block or Deadlock-Free Batched Streaming)**:
     - Acquire reader via off-pool `engine.open_reader_async(&pinned).await.map_err(storage_error)?`.
     - If `length <= inline_threshold`: run `engine.read_slice_owned_with_reader(&pinned, &reader, offset, length, is_partial_range)` on `spawn_blocking` -> `Full::new(data)`.
     - Else (streaming `length > inline_threshold`): apply `engine.advise_read(&reader, is_packed, is_partial_range, physical_start, length)` once on `spawn_blocking`, then loop `engine.read_streaming_batch(&pinned, &reader, position, physical_end)` sending each `Bytes` frame over `mpsc::channel(4)` (advancing `position += chunk.len() as u64` and stopping immediately if receiver drops or error occurs).

### 2. `crates/soko-server/src/fast_read.rs`
- Imitate existing `handle_fast_object_read` flow in `crates/soko-server/src/fast_read.rs:137-271`.
- Wrap `pinned` in `Arc::new(pinned)` strictly AFTER `authorize_read_request`, `get_pinned`, `check_provenance`, and `evaluate_get_head` (and after `412`/`416`/`HEAD`/`304`/`0`-byte handling).
- Compute `let is_partial_range = plan.status == StatusCode::PARTIAL_CONTENT;` and `let is_packed = matches!(pinned.meta.location, soko_storage::ObjectLocation::Packed { .. });`.
- Before calling `open_reader_async` / `sendfile`:
  1. **L1 Tail Cache Hit (Zero Disk Syscalls)**: if `let Some(cached) = engine.try_get_tail_cached(&pinned, plan.offset, plan.length)`:
     - Write `header_bytes` + `cached` via `write_raw_blocking_bytes(stream, header_bytes, cached)` (avoiding copying `Bytes` to `Vec<u8>`!) and return keep-alive stream on `SendOutcome::Complete`!
  2. **Admitted L1 Tail Cache Miss Fill (Before Writing Headers!)**: if `engine.is_tail_cache_eligible(&pinned, plan.offset, plan.length)`:
     - Call `engine.try_read_and_cache_tail_async(&pinned, plan.offset, plan.length, is_partial_range).await`:
       - `Ok(Some(bytes))` -> write `header_bytes` + `bytes` via `write_raw_blocking_bytes`!
       - `Ok(None)` (unadmitted bypass) -> fall through to step 3 (`sendfile`)!
       - `Err(err)` (storage error BEFORE any raw response bytes were emitted!) -> return `send_raw_error(stream, &head.method, &storage_error(err), &[], request_id, keep_alive).await`!
  3. **Ordinary Phase 2 `sendfile()` Path (Disabled Tail Cache, Ineligible/Oversized Slice, or Unadmitted Bypass)**:
     - Acquire reader via off-pool `engine.open_reader_async(&pinned).await`.
     - Inside `spawn_blocking`, apply `engine.advise_read(&reader, is_packed, is_partial_range, physical_offset, length)` before `sendfile_response_blocking(...)`!

---

## Key Pitfalls and What NOT to Do
- **NEVER consult `try_get_tail_cached` before `check_provenance` and `evaluate_get_head`**: An unauthorized caller or a conditional `If-None-Match` (`304`) / `If-Match` (`412`) / `416` request MUST NEVER receive cached bytes!
- **NEVER emit HTTP headers before `try_read_and_cache_tail_async` finishes on `fast_read.rs`**: Otherwise a `SlowDown` or `CorruptedObject` error during miss fill would corrupt keep-alive framing instead of sending an S3 XML error.
- **Preserve `write_raw_blocking` keep-alive framing**: Passing `Bytes` directly to `write_all_raw_response(stream.as_fd(), &header_bytes, &body_bytes)` works identically because `Bytes: AsRef<[u8]>`, avoiding unnecessary copies on warm hits.
- **Check `wc -l crates/soko-server/src/ops_object.rs`**: MUST stay strictly `< 1000` lines!

---

## Tests and Verification
- Add `crates/soko-server/tests/phase3_read_paths.rs`:
  - **Both read paths (`--zero-copy off` Hyper path AND `--zero-copy auto` plaintext `fast_read` path)** with `--tail-cache-bytes 65536`:
    - Repeated tail `Range: bytes=-4096` GETs: first request misses (`misses >= 1`), second request hits (`hits >= 1`) with identical `206`, `Content-Range`, `ETag`, and payload bytes, and zero additional disk `pread`/`openat` syscalls (verified via `StorageEngine::tail_cache_stats()` and/or counting `PlatformIo`).
    - Cross-bucket derivative provenance enforcement BEFORE L1 tail cache hit: warm the tail cache of a cross-bucket derivative with an authorized key (verifying `hits` increments on repeat authorized read), then send an unauthorized key or recreate the source bucket (changing `bucket_id`) and request the exact same tail range -> MUST return `403 AccessDenied` with zero body leak and MUST NOT increment `tail_cache_stats().hits` on both Hyper and `fast_read` paths!
    - Conditional requests (`If-None-Match` -> `304`, `If-Match` mismatch -> `412`) and `HEAD` against a warmed tail-cached object return `304`/`412`/`200` with zero wire body bytes and do not serve cached body.
    - Overwrite immutability: warm tail cache on v1, overwrite object with v2 -> next tail read returns v2 bytes + v2 `ETag` (never stale v1 bytes).
    - Oversized/unadmitted bypass: with `tail_cache_bytes = 65_536` and `inline_read_threshold = 65_536`, request a `256 KiB` tail -> bypasses cache and delivers exact 256 KiB via streaming (`--zero-copy off`) or `sendfile` (`--zero-copy auto`) with keep-alive intact on subsequent requests!
    - Read-hint policies (`auto`, `sequential`, `random`, `off`): server serves full and ranged reads cleanly under all four policies on both Hyper and `fast_read` paths.
- Verification commands:
  - `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p3-server-read CARGO_BUILD_BUILD_DIR=/tmp/soko-p3-server-read RUSTC_WRAPPER= cargo nextest run -p soko-server --test phase3_read_paths --test sendfile_framing --test e2e_phase2_sendfile_packed --test e2e_phase2_derivatives` -> all pass.
  - `CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p3-server-read CARGO_BUILD_BUILD_DIR=/tmp/soko-p3-server-read RUSTC_WRAPPER= cargo clippy -p soko-server --all-targets -- -D warnings` -> exit 0.
  - `wc -l crates/soko-server/src/*.rs` -> every file `< 1000` lines.

---

## Completion Criteria
- [x] `ops_object.rs` (< 1000 lines) and `fast_read.rs` wire L1 tail cache (hit/admitted miss/bypass), `advise_read`, and batched `ReadBackend` streaming while preserving all auth, provenance, conditional, and framing invariants.
- [x] All tests in `phase3_read_paths`, `sendfile_framing`, `e2e_phase2_sendfile_packed`, `e2e_phase2_derivatives`, and clippy `-D warnings` pass cleanly.
- [x] Progress log updated.

## Progress Log
### Session: 2026-12-03
- **Status**: Planned (Ready for Wave 4 execution after `phase3-storage-engine-wiring` and `phase3-server-config`).
- **Status (Completed)**: Wired L1 tail cache fast path (hit, admitted miss fill, and unadmitted/oversized bypass), `ReadHintPolicy` advisory calls (`advise_read`), `read_slice_owned_with_reader`, and batched `read_streaming_batch` into `crates/soko-server/src/ops_object.rs` (929 lines) and `crates/soko-server/src/fast_read.rs` (383 lines), strictly after auth, `get_pinned`, cross-bucket derivative provenance checks, and RFC 9110 conditional/range evaluation. Added comprehensive integration tests in `crates/soko-server/tests/phase3_read_paths.rs` covering both Hyper (`--zero-copy off`) and plaintext `fast_read` (`--zero-copy auto`) paths. Verified with `cargo fmt --all`, `cargo clippy -p soko-server --all-targets -- -D warnings`, and `cargo nextest run -p soko-server`.
