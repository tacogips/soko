# Phase 3: Enhanced `soko-client bench-read` Workload Profiles (`sequential|range|tail`)

**Plan ID**: `phase3-client-bench`
**Status**: Completed
**Design Reference**: `design-docs/specs/command.md#soko-client-bench-read-profiles--output-schema`, `design-docs/specs/notes.md#benchmark-targets--optimization-priority`
**Created**: 2026-12-03
**Last Updated**: 2026-12-03
**Depends On**: `phase3-foundation`

---

## Intent and Repository Context

Extract `bench-read` execution from `crates/soko-client/src/cli.rs` (keeping `cli.rs` compact and well under 1000 lines) into a dedicated module `crates/soko-client/src/bench.rs`, and add `--profile sequential|range|tail` and `--tail-bytes <n>` reporting throughput (MB/s), ops/s, and p50/p95/p99 latency in text and `--json` formats while preserving 100% backward compatibility with existing `client_cli.rs` and `e2e_cli.rs` tests.

### Non-Goals
- Do not modify `crates/soko-s3-core/`, `crates/soko-storage/`, or `crates/soko-server/`.
- Do not change any non-`bench-read` CLI subcommands (`get`, `cat`, `head`, `put`, `rm`, `ls`, `mb`, `rb`, `presign`).

---

## Target Files and Exact Contracts

### 1. `crates/soko-client/src/bench.rs` (NEW)
- Imitate existing benchmark chunk validation in `crates/soko-client/src/cli.rs:552-653`.
- Public types & functions:
```rust
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "lowercase")]
pub enum BenchProfile {
    #[default]
    Sequential,
    Range,
    Tail,
}

#[derive(Debug, Clone)]
pub struct BenchConfig {
    pub profile: BenchProfile,
    pub iterations: u32,
    pub range: Option<soko_s3_core::range::RangeSpec>,
    pub chunk_size: u64,
    pub concurrency: usize,
    pub tail_bytes: u64,
}

#[derive(Debug, Clone, serde::Serialize)]
pub struct BenchReport {
    pub profile: BenchProfile,
    pub iterations: u32,
    pub bytes_transferred: u64,
    pub elapsed_ms: f64,
    pub throughput_mb_s: f64,
    pub ops_per_sec: f64,
    pub p50_ms: f64,
    pub p95_ms: f64,
    pub p99_ms: f64,
}

pub fn format_bench_text(report: &BenchReport) -> String;
pub fn percentile_ms(sorted_secs: &[f64], percentile: usize) -> f64;
pub fn plan_range_offsets(size: u64, chunk_size: u64, iterations: u32) -> Vec<(u64, u64)>;
pub async fn run_bench_read(
    client: &crate::SokoClient,
    bucket: &soko_s3_core::types::BucketName,
    key: &soko_s3_core::types::ObjectKey,
    cfg: &BenchConfig,
) -> Result<BenchReport, crate::transport::ClientError>;
```
- **Profile Semantics**:
  - Pin `(size, strong_etag)` **once** via `HEAD` before starting the benchmark timer (so for default `bench-read s3://bucket/key --iterations 1`, total HTTP requests remain 2: `HEAD` + `GET Range: bytes=0-3`, preserving `crates/soko-client/tests/client_cli.rs:230-237`!).
  - **`Sequential`** (default):
    - If `size == 0 && cfg.range.is_none()`: run `cfg.iterations` full `GET` requests, recording per-iteration latency.
    - Else resolve `cfg.range` (or `[0, size - 1]` if `None`), returning S3 `416 InvalidRange` if unsatisfiable, and for each of `cfg.iterations` read all ETag-pinned `chunk_size` slices with `cfg.concurrency` workers via `read_validated_range_body`, recording per-iteration latency.
  - **`Range`**:
    - Reject `size == 0` cleanly with `ClientError::S3(416 InvalidRange)` (CLI exit code `5`).
    - If `cfg.range` is `Some(spec)`: resolve once (`416` if unsatisfiable) and execute `cfg.iterations` concurrent ETag-pinned `Range GET` operations of that resolved interval at `cfg.concurrency`.
    - If `cfg.range` is `None`: deterministically stride `min(cfg.chunk_size, size)` byte intervals across `[0, size)` (`plan_range_offsets`: e.g., coprime/golden-ratio stride over available chunks so consecutive ops exercise distinct offsets across the file rather than repeating offset `0`) and execute `cfg.iterations` concurrent ETag-pinned `Range GET` operations at `cfg.concurrency`.
    - Record per-operation latency for every completed `Range GET`.
  - **`Tail`**:
    - Reject `size == 0` cleanly with `ClientError::S3(416 InvalidRange)` (CLI exit code `5`).
    - Compute `effective_tail = cfg.tail_bytes.min(size)`, `first = size - effective_tail`, `last = size - 1`.
    - Execute `cfg.iterations` concurrent ETag-pinned `Range: bytes={first}-{last}` `GET` operations at `cfg.concurrency`, recording per-operation latency for every completed tail read.
- **Metrics & Formatting**:
  - `elapsed_secs = wall_elapsed.as_secs_f64().max(1e-9)` (prevents `NaN`/`inf` on ultra-fast localhost runs).
  - `throughput_mb_s = bytes_transferred as f64 / 1_000_000.0 / elapsed_secs`.
  - `ops_per_sec = iterations as f64 / elapsed_secs`.
  - `percentile_ms(sorted_secs, p)`: `sorted_secs[((sorted_secs.len() - 1) * p) / 100] * 1000.0` (guarantees `p50_ms <= p95_ms <= p99_ms`).
  - `format_bench_text`: `profile={profile} {throughput_mb_s:.2} MB/s {ops_per_sec:.2} ops/s p50={p50_ms:.2}ms p95={p95_ms:.2}ms p99={p99_ms:.2}ms`.

### 2. `crates/soko-client/src/lib.rs` & `crates/soko-client/src/cli.rs`
- `lib.rs`: add `pub mod bench;`.
- `cli.rs`:
  - Extend `Command::BenchRead`:
    - `#[arg(long, default_value = "sequential", value_parser = ["sequential", "range", "tail"])] profile: String`
    - `#[arg(long, default_value_t = 65_536)] tail_bytes: u64`
  - Validate before connecting (returning `CliError::Invalid` -> exit code `2`):
    - `*iterations == 0` -> invalid.
    - `*tail_bytes == 0` -> invalid.
    - `profile == "tail" && args.range.is_some()` -> invalid (conflicting `--profile tail` and `--range`).
  - Delegate `Command::BenchRead` execution to `crate::bench::run_bench_read`, printing `serde_json::to_string(&report)` when `args.json` is set or `format_bench_text(&report)` otherwise; remove the old `benchmark_iteration` helper from `cli.rs`.

---

## Key Pitfalls and What NOT to Do
- **Backward compatibility with `client_cli.rs:230-237`**: Default `bench-read s3://bucket/key --iterations 1` MUST still send 1 `HEAD` + 1 `GET` with `range: bytes=0-3` and print text containing `"MB/s"`.
- **Backward compatibility with `e2e_cli.rs:200-205`**: `--json` output MUST preserve `"throughput_mb_s"`, `"p50_ms"`, `"p99_ms"` alongside `"profile"`, `"iterations"`, `"bytes_transferred"`, `"elapsed_ms"`, `"ops_per_sec"`, `"p95_ms"`.
- **No `NaN`/`inf` JSON numbers**: `serde_json` serializes `NaN`/`inf` as `null`! Always guard `elapsed_secs.max(1e-9)` so all numeric fields are finite JSON numbers.

---

## Tests and Verification
- Add `crates/soko-client/tests/bench_read_profiles.rs`:
  - Unit tests: `percentile_ms` monotonicity (`p50 <= p95 <= p99`) on 1, 2, 10, 100 samples; `plan_range_offsets` stays strictly within `[0, size)` and covers distinct offsets when `size > chunk_size`.
  - Mock-transport / mock-server CLI tests for all 3 profiles:
    - `--profile sequential --iterations 3 --json`: verifies JSON contains finite `profile == "sequential"`, `iterations == 3`, `bytes_transferred`, `elapsed_ms`, `throughput_mb_s`, `ops_per_sec`, `p50_ms`, `p95_ms`, `p99_ms`.
    - `--profile range --chunk-size 16 --iterations 4 --json`: verifies 4 `Range GET` requests with `If-Match`, exact bytes transferred, and finite JSON schema.
    - `--profile tail --tail-bytes 16 --iterations 5 --json`: verifies `Range: bytes=<size-16>-<size-1>` on all 5 requests, `bytes_transferred == 80`, `profile == "tail"`; verifies text output includes `profile=tail`, `MB/s`, `ops/s`, `p50=`, `p95=`, `p99=`.
    - `--profile tail` with `--tail-bytes` > object size clamps cleanly to `[0, size - 1]`.
    - Validation errors (exit code `2`): `--iterations 0`, `--tail-bytes 0`, `--profile invalid`, `--profile tail --range bytes=0-3`.
    - Empty `0`-byte object with `--profile tail` or `--profile range` exits with code `5` (`416 InvalidRange`).
- Verification commands:
  - `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p3-client-bench CARGO_BUILD_BUILD_DIR=/tmp/soko-p3-client-bench RUSTC_WRAPPER= cargo nextest run -p soko-client` -> all pass (including existing `client_cli`, `sdk_mock_transport`, `range_response_regressions`, `tls_http2`, and new `bench_read_profiles`).
  - `CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p3-client-bench CARGO_BUILD_BUILD_DIR=/tmp/soko-p3-client-bench RUSTC_WRAPPER= cargo clippy -p soko-client --all-targets -- -D warnings` -> exit 0.

---

## Completion Criteria
- [x] `crates/soko-client/src/bench.rs` implemented and wired into `cli.rs` and `lib.rs`.
- [x] All existing `soko-client` tests and new `bench_read_profiles` tests pass cleanly.
- [x] `cargo clippy -p soko-client --all-targets -- -D warnings` passes cleanly.
- [x] Progress log updated.

## Progress Log
### Session: 2026-12-03
- **Status**: Completed.
- **Summary**: Implemented `crates/soko-client/src/bench.rs` (`BenchProfile`, `BenchConfig`, `BenchReport`, `format_bench_text`, `percentile_ms`, `plan_range_offsets`, `run_bench_read`), exposed `pub mod bench` in `crates/soko-client/src/lib.rs`, extended `Command::BenchRead` in `crates/soko-client/src/cli.rs` with `--profile sequential|range|tail` and `--tail-bytes` plus pre-connect validation, removed the legacy `benchmark_iteration` helper, and added unit and mock-server CLI tests in `crates/soko-client/tests/bench_read_profiles.rs`.
- **Verification**: `cargo clippy -p soko-client --all-targets -- -D warnings` exited 0; `cargo nextest run -p soko-client` passed 37/37 tests across 7 binaries.
