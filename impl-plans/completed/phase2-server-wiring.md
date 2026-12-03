# Phase 2: soko-server Full Wiring (Sendfile Fast Path, TLS/H2, Derivatives Worker, Compaction Timer, CLI)

**Plan ID**: `phase2-server-wiring`
**Status**: Completed
**Design Reference**: `design-docs/specs/architecture.md`, `design-docs/specs/design-storage-engine.md`, `design-docs/specs/command.md` (includes all 4 Step 3 findings: `P2-HTTP-FRAMING`, `P2-FD-POOL-PROGRESS`, `P2-PACKED-RECOVERY-REFERENCES`, `P2-DERIVATIVE-LIST-VISIBILITY`)
**Created**: 2026-12-03
**Last Updated**: 2026-12-03
**Depends On**: `phase2-storage-engine-integration`, `phase2-server-tls-config`, `phase2-server-sendfile`, `phase2-server-derivatives-codec`

---

## Intent and Repository Context

Wire all Phase 2 server capabilities into `soko-server` and the `soko` CLI binary while keeping every Rust source file cleanly under 1000 lines by placing the background derivative worker in `crates/soko-server/src/derivatives.rs` and the plaintext zero-copy connection driver in `crates/soko-server/src/fast_read.rs`.

### Non-Goals
- Do not modify `crates/soko-s3-core/`, `crates/soko-storage/`, or `crates/soko-client/`.
- Do not add Phase 3 features (`io_uring`, L1 Parquet footer cache, `kTLS`, PDF rasterization).
- Do not break any Phase 1 CLI flags or S3 wire semantics.

---

## Target Files and Exact Contracts

### 1. `crates/soko-server/src/lib.rs`
- Add `pub mod derivatives; mod fast_read;`.

### 2. `crates/soko-server/src/derivatives.rs` (NEW)
- `DerivativeJob { pub bucket: String, pub key: String, pub generation: u64, pub content_type: String }`
- `DerivativeHandle`: bounded `tokio::sync::mpsc::Sender<DerivativeJob>` (capacity `config.derivatives.queue_capacity`); `pub fn try_enqueue(&self, job: DerivativeJob)` uses `try_send` and logs `tracing::warn!` on full queue (never blocks `PUT`/`CopyObject`/`CompleteMultipartUpload`).
- `spawn_derivative_worker(config: Arc<ServerConfig>, engine: Arc<StorageEngine>, shutdown: oneshot::Receiver<()>) -> (DerivativeHandle, JoinHandle<()>)`:
  - Bounds concurrent jobs via `Arc<tokio::sync::Semaphore>` (`config.derivatives.max_concurrency`).
  - For each job:
    1. Re-pin `(job.bucket, job.key)` via `engine.get_pinned`; skip if absent or `pinned.meta.generation != job.generation` or `pinned.meta.size > max_source_bytes` or `is_recursive_source(...)` is true.
    2. Detect media kind (`detect_media_kind`); skip unsupported types.
    3. Resolve source bucket via `engine.ensure_bucket_id(&job.bucket)` (failing closed and skipping if missing or zero `bucket_id`).
    4. If dedicated bucket mode (`target_bucket = Some(dst)`): fetch `dst_meta = engine.head_bucket(dst)` (skip if missing) and check `check_dedicated_bucket_audience_containment(...)` — fail closed (log warning, skip) if audience would widen!
    5. Read source bytes via off-pool `engine.open_reader_async(&pinned).await` (`self: &Arc<StorageEngine>`, off-pool `FdPermit` + `spawn_blocking` `openat`) + `spawn_blocking` `read_slice_single_block_with_reader` / `read_slice_chunk` (`P2-FD-POOL-PROGRESS`).
    6. Acquire `WriteMaintenancePool` batch permits **off the blocking pool** BEFORE running generation (`1` permit for image thumbnail staging; `4` permits for `qpdf` subprocess).
    7. Run `generate_webp_thumbnails` or `linearize_pdf` on blocking pool (gracefully log warning on `Unavailable`/`Failed`, leaving original untouched).
    8. Publish each artifact to `derivative_target(...)` (skipping if key > 1024 bytes) using `engine.put_packed` (if `< packed_threshold`) or `engine.begin_blob_write_with_permit(Some(len), Some(permit))` + `engine.publish_blob_with_derived` with `derived_source = Some(DerivedSource { src_bucket, src_bucket_id: src_meta.bucket_id, src_key, src_generation: job.generation })` and atomic destination precondition (never overwrite `derived_source == None` ordinary objects!).

### 3. `crates/soko-server/src/fast_read.rs` (NEW — plaintext HTTP/1.1 zero-copy connection driver)
- Imitate `server.rs` auth/dispatch flow, sharing a single authorization + cross-bucket provenance helper with `server.rs`/`ops_object.rs`.
- `pub(crate) async fn serve_plaintext_connection(stream: TcpStream, config: Arc<ServerConfig>, engine: Arc<StorageEngine>, clock: Clock, derivatives: Option<DerivativeHandle>)`:
  - Maintains `read_buf: BytesMut`.
  - Loop:
    1. If `read_buf` is empty, read from `stream` (exit on EOF).
    2. Call `sendfile::try_parse_eligible_request(&read_buf, 65_536)` (`P2-HTTP-FRAMING`):
       - `NeedMoreBytes`: read more into `read_buf` (or hand off to Hyper if buffer full).
       - `HandoffToHyper`: immediately hand off `PrefixedIo { prefix: read_buf, inner: stream }` to `hyper::server::conn::http1::Builder::new().keep_alive(true).serve_connection(...)` BEFORE writing ANY raw response bytes!
       - `Eligible { head, keep_alive, consumed }`: inspect `resolve_route(&head, &config.virtual_host_domains)`: if route is NOT `GetObject` or `HeadObject` (e.g., `ListBuckets`, `ListObjectsV2`, `HeadBucket`), immediately hand off untouched `PrefixedIo { prefix: read_buf, inner: stream }` to Hyper BEFORE writing any raw bytes!
    3. Only for eligible body-free `GetObject`/`HeadObject` routes: advance `read_buf` by `consumed` (preserving any pipelined next-request bytes!), run SigV4 + target bucket auth, `get_pinned`, **unconditional cross-bucket `derived_source` provenance check BEFORE conditionals/headers** (even when `derivatives.enabled == false`), evaluate RFC 9110 conditionals & `Range`:
       - On error (`403`/`404`/`412`/`416`/`500`): format headers + S3 XML body (empty body for `HEAD`!), write via `write_all_raw_response` on blocking pool; close immediately on `FatalClose`.
       - On `HEAD`, `304`, or `0`-byte `GET`: write headers only via `write_all_raw_response` (zero wire body bytes, bypassing `sendfile`).
       - On `200`/`206` non-empty `GET`: acquire `OpenedReader` via off-pool `engine.open_reader_async(&pinned).await` (`P2-FD-POOL-PROGRESS`, mapping `SlowDown` -> `503 SlowDown`), then run `sendfile::sendfile_response_blocking` on `spawn_blocking` holding `pinned` + `opened_reader` + exclusive `TcpStream` (translated physical offset `opened_reader.base_offset + range_offset`, exact `length`).
    4. Reuse connection for next iteration ONLY when `SendOutcome::Complete` AND `keep_alive == true`; otherwise close cleanly (and on `SendOutcome::FatalClose`, drop `TcpStream` immediately).

### 4. `crates/soko-server/src/server.rs`
- Connection admission (`ConnectionPermit`): create `Arc<tokio::sync::Semaphore>::new(engine.max_connections())`; acquire `permit = conn_sem.clone().acquire_owned().await` **BEFORE** calling `listener.accept()`, move `permit` into the spawned connection task declared so `TcpStream` drops **BEFORE** `permit`!
- TLS + HTTP/2 vs Plaintext dispatch:
  - When `config.tls_cert` & `config.tls_key` are set: build `TlsAcceptor` via `tls::build_tls_acceptor`; for each accepted socket perform `acceptor.accept(stream).await` and serve via `hyper_util::server::conn::auto::Builder::new(TokioExecutor::new())` (HTTP/2 + HTTP/1.1, `is_tls = true`, always Hyper-managed `pread`).
  - When plaintext: if `config.zero_copy == ZeroCopyMode::Auto`, dispatch to `fast_read::serve_plaintext_connection`; if `ZeroCopyMode::Off`, serve via `http1::Builder::new().keep_alive(true)` (`is_tls = false`).
- Unified request processing (`process_request(..., is_tls: bool, derivatives: Option<DerivativeHandle>)`):
  - Call `tls::normalize_request_host(request.uri(), &mut head.headers)?` before `resolve_route` and `verify_request`.
  - Compute `let effective_allow_unsigned = is_tls || config.allow_unsigned_payload;` and pass `is_tls` to `verify_request` AND `effective_allow_unsigned` to ALL 4 body-carrying ops (`ops_object::put`, `ops_multipart::upload`, `ops_multipart::complete`, `ops_bucket::delete_objects`)!
  - Map `StorageError::SlowDown` -> `503 SlowDown` in `storage_error()`.
- Background tasks on `start_server_with_clock`:
  - Spawn background online compaction timer when `config.compact_interval_secs > 0` (acquires 2 `WriteMaintenancePool` permits off blocking pool before running `engine.run_compaction(&CompactOptions { min_dead_ratio: config.compact_dead_ratio, force: false, seal_active: false }, Some(permit))` on `spawn_blocking`, shutting down cleanly on `RunningServer::shutdown()`).
  - Spawn `DerivativeWorker` when `config.derivatives.enabled` is true (clean shutdown on `RunningServer::shutdown()`).

### 5. `crates/soko-server/src/ops_object.rs`, `ops_bucket.rs`, `ops_multipart.rs`
- `ops_object.rs`:
  - In `get`: after `get_pinned`, unconditionally run `authorize_cross_bucket_provenance` (even when `derivatives.enabled == false`) **BEFORE** evaluating conditionals or emitting headers (`403 AccessDenied` on fail). Use off-pool `engine.open_reader_async(&pinned).await` (`self: &Arc<StorageEngine>`, `P2-FD-POOL-PROGRESS`) before `spawn_blocking`, calling `engine.read_slice_single_block_with_reader(&reader, offset, length)` for inline reads and `engine.read_slice_chunk` with `reader.base_offset + position` for chunked streaming reads.
  - In `copy`: after pinning source, unconditionally run `authorize_cross_bucket_provenance` (`403 AccessDenied` on fail); acquire `WriteMaintenancePool` batch permit (`2`) off-pool before `spawn_blocking` (covered for both clone and single-open streaming fallback); enqueue derivative job on success (if not recursive).
  - In `put`: check `packed_threshold_bytes = engine.packed_threshold_bytes()`:
    - If `packed_threshold_bytes > 0` and (known `Content-Length < packed_threshold_bytes` or unknown length streaming buffer stays `< packed_threshold_bytes`): buffer verified decoded bytes up to `packed_threshold_bytes`, and commit via `engine.put_packed(..., None, precondition)` if final length `< packed_threshold_bytes`; spill immediately into `engine.begin_blob_write_with_permit(expected_len, Some(permit))` (acquiring 1 `WriteMaintenancePool` permit off-pool!) as soon as decoded bytes reach `packed_threshold_bytes`.
    - Enqueue derivative job after successful commit (if `derivatives` enabled and not recursive).
- `ops_bucket.rs`:
  - In `list`: pass caller auth context (`config.public_read`, `sig_valid`, `key`) into `engine.list_objects_v2_filtered` so every target-bucket object is checked via `authorize_cross_bucket_provenance` against the same `redb` read snapshot's `BUCKETS` table BEFORE delimiter grouping, `max_keys`, and `next_continuation_token` (`P2-DERIVATIVE-LIST-VISIBILITY`).
- `ops_multipart.rs`:
  - Pass `effective_allow_unsigned` into `PayloadVerifier::new` for `upload` and `complete`.
  - Acquire `WriteMaintenancePool` batch permits off-pool (`1` for `upload`, `2` for `complete`) so timeouts fail with `503 SlowDown` without transitioning uploads out of `Active`.
  - Enqueue derivative job after successful `complete` (if not recursive).

### 6. `crates/soko-server/src/cli.rs` & `crates/soko-server/tests/server_cli.rs`
- `cli.rs`:
  - Add `soko compact [--min-dead-ratio <ratio>] [--force]` (default `0.5`, validate `(0.0, 1.0]` exit code `2`, runs `StorageEngine::open` + `run_compaction(&CompactOptions { min_dead_ratio, force, seal_active: true }, None)`).
  - Update `soko verify` to call `StorageEngine::verify_offline(&data_dir)` directly (NO `StorageEngine::open`! Exit `1` on `DatabaseLocked` or `RepairRequired` or `CorruptedObject` with clear diagnostic).
  - Add `soko serve` flags: `--segment-max-bytes`, `--compact-interval-secs`, `--compact-dead-ratio`, `--derivatives-enabled`, `--derivatives-bucket`, `--derivatives-prefix`, `--thumbnail-sizes`, `--qpdf-bin`; wire `--zero-copy`, `--tls-cert`, `--tls-key`, `--packed-threshold` into `ServerConfig` and `StorageConfig` (`segment_max_bytes`, `compact_min_dead_ratio`, `derivatives_enabled`). Remove Phase 1 `tls_cert`/`tls_key` exit-2 early rejection (now handled by `config.validate()`).
- `crates/soko-server/tests/server_cli.rs`:
  - Update `unsupported_phase_one_features_exit_two` -> verify Phase 2 invalid CLI flags exit `2` (half-specified `--tls-cert` alone, `--tls-key` alone, `--segment-max-bytes 0`, `--compact-dead-ratio 0.0`, `soko compact --min-dead-ratio 0.0`) and verify `soko compact` succeeds on a valid store!

---

## Key Pitfalls and What NOT to Do
- **Keep every file under 1000 lines**: Keep `fast_read.rs` and `derivatives.rs` separate from `server.rs` and `ops_object.rs`.
- **Unified TLS unsigned payload**: Never pass `config.allow_unsigned_payload` directly to `PayloadVerifier::new`; ALWAYS pass `effective_allow_unsigned = is_tls || config.allow_unsigned_payload`.
- **No off-pool permit violation**: Never call `open_reader` / `acquire_batch` blocking inside `spawn_blocking`; acquire `FdPermit` / `WriteMaintenancePermit` asynchronously BEFORE entering `spawn_blocking`.
- **Cross-bucket derivative auth unconditional**: Must run in `ops_object::get`, `ops_object::copy`, `fast_read`, AND `ops_bucket::list` even when `config.derivatives.enabled == false`!

---

## Tests and Verification
- Verification commands (using authorized external build/cache locations outside the repo):
  - `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p2-server-wiring CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-server-wiring RUSTC_WRAPPER= cargo nextest run -p soko-server` -> all existing Phase 1 server tests + updated `server_cli` + Wave 2 unit tests pass!
  - `CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p2-server-wiring CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-server-wiring RUSTC_WRAPPER= cargo clippy -p soko-server --all-targets -- -D warnings` -> exit 0.
  - Verify line counts: `wc -l crates/soko-server/src/*.rs` -> every file `< 1000` lines.

---

## Amendment 2026-12-03 (blocked-wave-scope-or-contract, round 1)
- **Decision (External build/cache contract)**: Run every Cargo command with `CARGO_TARGET_DIR=/tmp/soko-p2-server-wiring CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-server-wiring RUSTC_WRAPPER=` after `mise exec -- env` (keeping `CARGO_HOME` at `~/.cargo`, `CARGO_TERM_QUIET=true`, and `artifactRoots: []`) so zero build/cache artifacts are written to `target/` or `.mise/cache/sccache/`.

---

## Completion Criteria
- [x] `fast_read.rs`, `derivatives.rs`, `server.rs`, `ops_object.rs`, `ops_bucket.rs`, `ops_multipart.rs`, and `cli.rs` wire all 6 Phase 2 server features with all 4 Step 3 review findings enforced.
- [x] Every file in `crates/soko-server/src/` is under 1000 lines.
- [x] `cargo nextest run -p soko-server` and `cargo clippy -p soko-server --all-targets -- -D warnings` pass cleanly.

## Progress Log
### Session: 2026-12-03
- **Status**: Planned (Ready for Wave 4 execution).
- **Partial implementation**: The maintenance CLI now uses read-only offline verification and supports offline compaction with validated ratio and active-segment sealing. CLI regression coverage was adjusted for compaction.
- **Outstanding**: Server fast path, TLS/H2, derivative worker and provenance, packed write and FD admission wiring, remaining CLI flags, and required final verification remain incomplete.
- **Initial aggregate verification**: `nextest-cli-partial-1.log` failed because the `soko-client` executable was absent from the isolated build directory; this is not a passing final-source gate.
- **Partial-tree verification**: After building `soko-client` in the plan's external build directory, `nextest-partial-2.log` passed 52 tests and `clippy-partial-1.log` passed. These checks do not establish completion of the outstanding wiring.
- **Continuation**: Wired TLS/H2 listener dispatch, host normalization and TLS body authorization policy, serve configuration flags, and snapshot-filtered derivative listing. Fast reads, derivative worker and object provenance checks, packed PUT, off-pool admission, connection limits, and compaction timer remain incomplete. Live TLS and listing authorization regressions remain to be added.
- **Second continuation**: Added unconditional derivative provenance authorization for GET/HEAD and CopyObject before conditional evaluation, and asynchronous reader admission with packed offsets for inline and streamed GET. Added a regression covering both read modes, denied derivative reads/copies, and recreated source buckets. Fast sendfile, derivative worker, packed PUT, write maintenance admission, connection limits, compaction timer, live TLS and listing authorization regressions remain incomplete.
- **Completion**: Implemented `crates/soko-server/src/derivatives.rs` (bounded worker, concurrency semaphore, re-pin/generation/size/recursion checks, `ensure_bucket_id`, dedicated bucket audience containment, off-pool `open_reader_async` + `WriteMaintenancePool` batch permits, WebP/qpdf codecs, packed/blob atomic publish), `crates/soko-server/src/fast_read.rs` (plaintext HTTP/1.1 zero-copy fast path with `PrefixedIo` Hyper handoff, pipelined byte preservation, unconditional provenance check, `HEAD`/`304`/`0`-byte bypass, off-pool `open_reader_async`, blocking `sendfile_response_blocking` with physical offset), `server.rs` (`ConnectionPermit` acquired before `accept()` with `TcpStream` dropped before permit, plaintext `ZeroCopyMode::Auto` dispatch, background compaction timer and derivative worker with clean shutdown), `ops_object.rs` (packed PUT with spillover + off-pool permits + derivative enqueue, `copy` off-pool permit + derivative enqueue), `ops_multipart.rs` (off-pool permits for `upload`/`complete` + derivative enqueue), and `tests/phase2_wiring.rs` integration tests. Verified `cargo fmt --all`, `cargo clippy -p soko-server --all-targets -- -D warnings` (0 warnings), `cargo nextest run -p soko-server` (57/57 passed), and `wc -l crates/soko-server/src/*.rs` (all files strictly under 1000 lines).
