# Phase 2: End-to-End Integration Verification and Full Acceptance Gate

**Plan ID**: `phase2-e2e-verification`
**Status**: Completed
**Design Reference**: `design-docs/specs/architecture.md`, `design-docs/specs/design-storage-engine.md`, `design-docs/specs/design-soko-client.md`, `design-docs/specs/command.md`, `design-docs/user-qa/qa-storage-defaults.md`
**Created**: 2026-12-03
**Last Updated**: 2026-12-03
**Depends On**: `phase2-server-wiring`, `phase2-client-tls-h2`

---

## Intent and Repository Context

Add comprehensive end-to-end tests exercising the complete Phase 2 stack (`soko-server` + `soko-storage` + `soko-client` SDK & CLI + `soko` CLI) across all six Phase 2 deliverables and all four Step 3 adversarial review regression scenarios, then run the full workspace acceptance suite (build, nextest, fmt-check, clippy, and all six Lean 4 proofs).

### Non-Goals
- Do not add production code changes unless a real integration defect is uncovered (if a defect outside `writePaths` is discovered, report it cleanly rather than silently editing unowned files).
- Do not modify `design-docs/` or `verification/*.lean`.

---

## Target Files and Exact Test Matrix

### 1. `crates/soko-server/tests/e2e_phase2_tls_h2.rs`
- Imitate `crates/soko-server/tests/e2e_sdk.rs` and `e2e_cli.rs` harness patterns (ephemeral loopback port `127.0.0.1:0`, `tempfile::tempdir()`).
- Test cases (`input -> expected outcome`):
  - `soko-server` with `rcgen` PEM `--tls-cert`/`--tls-key` + `soko-client` SDK (`ca_cert_pem`, `https://127.0.0.1:<port>`) -> ALPN negotiates `h2`; `PUT`, `GET`, `Range GET 206`, `HEAD`, `CopyObject`, `ListObjectsV2`, multipart upload, and `DELETE` all succeed over HTTPS/HTTP/2.
  - `soko-client` CLI (`run_cli`) with `--ca-cert <pem>` and `SOKO_CA_CERT` env var against HTTPS `soko-server` -> `put`, `head`, `get`, `cat`, `ls`, `presign` (returning `https://`), `rm` all exit `0`.
  - Untrusted CA on `soko-client` -> rejected with TLS verification error.
  - HTTP/2 `:authority` normalization: request over `h2` with `:authority` and no `host` header succeeds in both `PathStyle` and `VirtualHost`; conflicting `host` and `:authority` returns `400 InvalidRequest`.
  - Unified TLS unsigned-payload policy: over TLS with `allow_unsigned_payload = false`, `UNSIGNED-PAYLOAD` succeeds on ALL 4 body-carrying ops (`PutObject`, `UploadPart`, `CompleteMultipartUpload`, `DeleteObjects`) while `Content-MD5` mismatch still fails with `400 BadDigest` and invalid SigV4 still fails `403`; over plaintext HTTP/1.1 with `allow_unsigned_payload = false`, `UNSIGNED-PAYLOAD` on body-carrying ops remains rejected (`403`).

### 2. `crates/soko-server/tests/e2e_phase2_sendfile_packed.rs`
- Test cases (`input -> expected outcome`):
  - Plaintext `--zero-copy auto` vs `--zero-copy off` serving BOTH small packed objects (`< packed_threshold`, including `0`-byte packed object) AND large blob objects (`>= packed_threshold`):
    - Full `200`, single-range `206` (including sub-slice inside a packed segment with adjacent objects before/after verifying zero cross-object byte leakage), `0`-byte `GET` (`Content-Length: 0`, zero body bytes), `HEAD` (`200` with `Content-Length: <size>`, `304`, `404` all zero wire body bytes), `304 Not Modified`, `416 InvalidRange`, and `412 PreconditionFailed`.
  - **`P2-HTTP-FRAMING` body-bearing keep-alive regressions**:
    - On a raw plaintext keep-alive TCP socket, send `HEAD /bucket/key` with `Content-Length: 5` + 5-byte body followed immediately by pipelined `GET /bucket/key` -> hands off to Hyper before raw writes, both responses arrive cleanly in order, and the pipelined `GET` is executed exactly once.
    - Send `GET /bucket/missing` with `Transfer-Encoding: chunked` (non-empty chunked body) followed immediately by pipelined `GET /bucket/existing` -> `404` + `200` arrive cleanly with zero framing desync!
    - Keep-alive reuse after direct body-free `404` XML error + subsequent `200` `GET` on the same TCP connection -> both succeed cleanly.
  - Mid-body premature EOF fault on `sendfile` -> TCP connection closes immediately without corrupting a subsequent response.
  - Packed storage + online/offline compaction + reader-pin isolation + `soko verify`:
    - Write/overwrite/delete packed objects to exceed dead-byte ratio -> hold an active streaming reader on old generation while running `run_compaction` -> active reader receives exact old bytes; once reader drops, GC/compaction unlinks retired segment and evicts FD from `moka`.
    - Restart with `--packed-threshold 0` -> previously packed objects remain readable; new small writes use blobs.
    - Run `soko verify` CLI against clean packed+blob store -> exits `0`; against locked store while `soko serve` holds `metadata.db` -> exits `1` with lock error; against trailing-tail segment -> exits `1` WITHOUT mutating/truncating the segment file!
    - Run `soko compact --force` CLI offline -> reclaims dead packed bytes and exits `0`, followed by `soko verify` exiting `0`.
  - Fast `CopyObject` clone (large single-part Blob) + streaming fallback (multipart ETag & packed source) verified via HTTP `CopyObject`.
  - **`P2-FD-POOL-PROGRESS` server-level saturation regression**: run `soko-server` with a 1-thread blocking disk pool (`max_blocking_threads(1)`), `max_concurrent_reads = 1` (both `fd_cache_size = 0` and `fd_cache_size = 1`), issue overlapping large streaming `GET`s -> admitted stream finishes and queued request makes bounded progress without deadlock.

### 3. `crates/soko-server/tests/e2e_phase2_derivatives.rs`
- Test cases (`input -> expected outcome`):
  - Same-bucket reserved prefix mode (`_soko_derived/`): upload PNG/JPEG -> worker asynchronously publishes `thumb_256.webp`, `thumb_512.webp` with original bytes & ETag untouched; pre-existing ordinary object at `_soko_derived/<key>/thumb_256.webp` is NOT overwritten (bytes & ETag preserved!); recursion guard prevents derivatives-of-derivatives.
  - PDF linearization: upload minimal valid PDF with default `qpdf` -> produces `linearized.pdf` (`application/pdf`); with nonexistent `--qpdf-bin` -> gracefully skips with warning, original PDF untouched.
  - Dedicated derived bucket mode (`--derivatives-bucket`):
    - Audience containment: private `src` + public `dst` (or key with read access to `dst` but not `src`) -> publication fails closed (no derivative written).
    - Authorized publication -> derivative written under `<src>/<key>/<artifact>` with trusted `derived_source`.
    - **Unconditional cross-bucket `GET`/`HEAD`/`CopyObject`/`ListObjectsV2` provenance enforcement (`P2-DERIVATIVE-LIST-VISIBILITY`)** tested on BOTH plaintext `--zero-copy auto` (`sendfile`) and Hyper `pread`:
      - Restart server with `--derivatives-enabled=false` and revoke caller's `READ` scope on `src` (keeping `READ` + `LIST` on `dst`): `GET`, `HEAD` (even with `If-None-Match` — must return `403`, never `304` or `ETag`!), and `CopyObject` from `dst` return `403 AccessDenied`; `ListObjectsV2` on `dst` (with and without `delimiter="/"`, and with `max-keys=1` pagination) omits unauthorized derivative entries, derivative-only `CommonPrefixes`, and never leaks hidden keys in `NextContinuationToken`, while ordinary objects in `dst` remain listed cleanly!
      - Delete `src` bucket and recreate a new bucket with the same name `src` (new `bucket_id`) -> stale persisted cross-bucket derivatives in `dst` are denied (`403`) on `GET`/`HEAD`/`CopyObject` and omitted from `ListObjectsV2` even for admin keys, while uploading a new image to recreated `src` refreshes the stale worker artifact cleanly!

---

## Verification Commands and Required Evidence
- `CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p2-e2e-verification CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-e2e-verification RUSTC_WRAPPER= cargo build --workspace` -> exit 0.
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p2-e2e-verification CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-e2e-verification RUSTC_WRAPPER= cargo nextest run --workspace` -> exit 0, all unit, fault/recovery, and Phase 1 + Phase 2 E2E tests pass.
- `CARGO_TERM_QUIET=true mise exec -- cargo fmt --all -- --check` -> exit 0.
- `CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p2-e2e-verification CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-e2e-verification RUSTC_WRAPPER= cargo clippy --workspace --all-targets -- -D warnings` -> exit 0 (zero warnings).
- `for proof in verification/*.lean; do mise exec -- lean -DwarningAsError=true -- "$proof" || exit $?; done` -> exit 0 for all 6 Lean modules (`Smoke.lean`, `ByteRange.lean`, `StorageEngine.lean`, `Conditional.lean`, `AuthCapability.lean`, `ClientRangePlan.lean`).
- Line-count check: `wc -l crates/*/src/*.rs` -> every Rust source file strictly under 1000 lines.

---

## Amendment 2026-12-03 (blocked-wave-scope-or-contract, round 1)
- **Decision (External build/cache contract)**: Run every Cargo command with `CARGO_TARGET_DIR=/tmp/soko-p2-e2e-verification CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-e2e-verification RUSTC_WRAPPER=` after `mise exec -- env` (keeping `CARGO_HOME` at `~/.cargo`, `CARGO_TERM_QUIET=true`, and `artifactRoots: []`) so zero build/cache artifacts are written to `target/` or `.mise/cache/sccache/`.

---

## Completion Criteria
- [x] All three Phase 2 E2E suites (`e2e_phase2_tls_h2.rs`, `e2e_phase2_sendfile_packed.rs`, `e2e_phase2_derivatives.rs`) implemented and passing.
- [x] Full workspace build, nextest, fmt-check, clippy, and all 6 Lean 4 proofs pass with exit 0.
- [x] Every Rust source file under `crates/*/src/` is under 1000 lines.

## Progress Log
### Session: 2026-12-03
- **Status**: Planned (Ready for Wave 5 execution).

### Session: 2026-12-03 (Implementation & Verification)
- **Status**: Completed.
- **Deliverables**:
  - `crates/soko-server/tests/e2e_phase2_tls_h2.rs` (842 lines, 4 tests)
  - `crates/soko-server/tests/e2e_phase2_sendfile_packed.rs` (920 lines, 6 tests)
  - `crates/soko-server/tests/e2e_phase2_derivatives.rs` (888 lines, 4 tests)
- **Verification**:
  - `cargo build --workspace`: exit 0
  - `cargo fmt --all -- --check`: exit 0
  - `cargo clippy --workspace --all-targets -- -D warnings`: exit 0
  - `cargo nextest run --workspace`: 199 tests run, 199 passed, 0 failed, 0 skipped
  - Lean 4 proofs (`verification/*.lean`, all 6 modules with `-DwarningAsError=true`): exit 0
  - Line counts: all `crates/*/src/*.rs` (max 898 lines) and all new `e2e_phase2_*.rs` (max 920 lines) are strictly under 1000 lines.
  - No production defects were uncovered; zero production files modified.
