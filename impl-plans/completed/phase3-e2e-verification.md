# Phase 3: End-to-End Integration & Full Workspace Verification

**Plan ID**: `phase3-e2e-verification`
**Status**: Completed
**Design Reference**: `design-docs/specs/architecture.md`, `design-docs/specs/design-storage-engine.md`, `design-docs/specs/command.md`, `design-docs/specs/notes.md`
**Created**: 2026-12-03
**Last Updated**: 2026-12-03
**Depends On**: `phase3-server-read-wiring`, `phase3-client-bench`

---

## Intent and Repository Context

Add full end-to-end tests exercising the `soko` server and `soko-client` CLI binary together across all four Phase 3 deliverables (`--tail-cache-bytes`, `--tail-cache-max-slice`, `--read-hint`, `--io-engine`, and `soko-client bench-read --profile sequential|range|tail --tail-bytes ... --json`), and verify all workspace acceptance gates (build, nextest, fmt-check, clippy `-D warnings`, `< 1000`-line file policy, and all 6 Lean 4 proofs).

### Non-Goals
- Do not modify `crates/soko-s3-core/`, `crates/soko-storage/src/`, `crates/soko-server/src/`, `crates/soko-client/src/`, `design-docs/`, or `verification/*.lean`.

---

## Target Files and Exact Contracts

### 1. `crates/soko-server/tests/e2e_phase3.rs` (NEW)
- Imitate `crates/soko-server/tests/e2e_cli.rs:16` and `crates/soko-server/tests/e2e_phase2_sendfile_packed.rs` for starting live servers and invoking the sibling `soko-client` binary via `std::path::Path::new(env!("CARGO_BIN_EXE_soko")).with_file_name("soko-client")` alongside `env!("CARGO_BIN_EXE_soko")`.
- Required end-to-end test scenarios:
  1. **`bench_read_profiles_against_live_soko_with_tail_cache_and_read_hints`**:
     - Start `soko` with `tail_cache_bytes = 1_048_576`, `tail_cache_max_slice = 262_144`, `read_hint = ReadHintPolicy::Auto`, `zero_copy = ZeroCopyMode::Auto`, upload a 512 KiB object (blob) and a 64 KiB object (packed).
     - Run `soko-client --json bench-read s3://bench/large.parquet --profile sequential --iterations 3 --concurrency 4 --chunk-size 131072` -> exit `0`, valid JSON with `profile == "sequential"`, `bytes_transferred == 3 * 524_288`, finite `throughput_mb_s > 0`, `ops_per_sec > 0`, `p50_ms <= p95_ms <= p99_ms`.
     - Run `soko-client --json bench-read s3://bench/large.parquet --profile range --iterations 6 --concurrency 2 --chunk-size 32768` -> exit `0`, valid JSON with `profile == "range"`, `iterations == 6`, `bytes_transferred == 6 * 32_768`.
     - Run `soko-client --json bench-read s3://bench/large.parquet --profile tail --tail-bytes 16384 --iterations 10 --concurrency 2` -> exit `0`, valid JSON with `profile == "tail"`, `iterations == 10`, `bytes_transferred == 163_840`; assert `engine.tail_cache_stats().hits >= 8` (confirming repeated tail reads hit RAM with zero disk syscalls!).
     - Run `soko-client bench-read s3://bench/packed.bin --profile tail --tail-bytes 4096 --iterations 5` (text mode) -> exit `0`, stdout contains `profile=tail`, `MB/s`, `ops/s`, `p50=`, `p95=`, `p99=`.
  2. **`tail_cache_disabled_by_default_and_zero_copy_off_parity`**:
     - Start `soko` with default `tail_cache_bytes = 0` and `zero_copy = ZeroCopyMode::Off`, `read_hint = ReadHintPolicy::Random`, `io_engine = IoEngineMode::Pread`; run `bench-read --profile tail --iterations 5` -> exit `0`, `engine.tail_cache_stats().hits == 0` and `entry_count == 0`.
  3. **`cross_bucket_provenance_enforced_over_http_before_tail_cache_hit`**:
     - Warm a cross-bucket derivative's tail slice via an authorized client (`soko-client --range bytes=-64 cat ...`), assert `hits` increments on repeat authorized call; then call with a key lacking source-bucket `READ` -> exit `3` (`403 AccessDenied`) and `hits` does NOT increment.
  4. **`soko_cli_rejects_unsupported_io_uring_with_exit_code_2`**:
     - On non-Linux / non-`io-uring` feature builds, invoke `soko serve --data-dir <tmp> --io-engine io_uring` -> assert exit code `2`!

---

## Key Pitfalls and What NOT to Do
- **Build `soko-client` binary before running E2E test** when using an isolated `CARGO_TARGET_DIR`: run `cargo build --workspace` before `cargo nextest run --workspace` in the same `/tmp/soko-p3-e2e` directory so the `soko-client` binary is placed beside `env!("CARGO_BIN_EXE_soko")` for `Path::new(env!("CARGO_BIN_EXE_soko")).with_file_name("soko-client")`.
- **Run all 6 Lean 4 proofs explicitly**: verify `Smoke.lean`, `ByteRange.lean`, `Conditional.lean`, `StorageEngine.lean`, `ClientRangePlan.lean`, and `AuthCapability.lean`.

---

## Tests and Verification
- Verification commands (using external build dir `/tmp/soko-p3-e2e` with `RUSTC_WRAPPER=`):
  - `CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p3-e2e CARGO_BUILD_BUILD_DIR=/tmp/soko-p3-e2e RUSTC_WRAPPER= cargo build --workspace` -> exit 0.
  - `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p3-e2e CARGO_BUILD_BUILD_DIR=/tmp/soko-p3-e2e RUSTC_WRAPPER= cargo nextest run --workspace` -> all workspace tests pass (Phase 1 + Phase 2 + Phase 3).
  - `CARGO_TERM_QUIET=true mise run fmt-check` -> exit 0.
  - `CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p3-e2e CARGO_BUILD_BUILD_DIR=/tmp/soko-p3-e2e RUSTC_WRAPPER= cargo clippy --workspace --all-targets -- -D warnings` -> exit 0.
  - `for f in verification/Smoke.lean verification/ByteRange.lean verification/Conditional.lean verification/StorageEngine.lean verification/ClientRangePlan.lean verification/AuthCapability.lean; do mise run verify:lean "$f" || exit 1; done` -> all 6 pass.
  - `wc -l crates/*/src/*.rs` -> every Rust source file strictly `< 1000` lines.

---

## Completion Criteria
- [x] `crates/soko-server/tests/e2e_phase3.rs` implemented and passing.
- [x] Full workspace build, nextest, fmt-check, clippy `-D warnings`, `< 1000`-line check, and all 6 Lean 4 proofs pass cleanly.
- [x] Progress log updated.

## Progress Log
### Session: 2026-12-03
- **Status**: Completed. Implemented `crates/soko-server/tests/e2e_phase3.rs` and verified 254/254 workspace tests, release build, `mise run lint`, all 6 Lean 4 proofs, `< 1000`-line check across all 95 Rust files, and zero `TODO`/`unimplemented!` markers.
