# Phase 1 End-to-End Integration & Workspace Verification Plan

**Plan ID**: `phase1-e2e-integration`
**Status**: Completed
**Design Reference**: `design-docs/specs/architecture.md`, `design-docs/specs/command.md`, `design-docs/specs/design-soko-client.md`, `design-docs/specs/design-storage-engine.md`
**Created**: 2026-12-02
**Last Updated**: 2026-12-02

---

## Design Document Reference

**Sources**: All Phase 1 specs in `design-docs/specs/` and all 6 Lean proofs in `verification/`.

### Intent & Context
Wire `soko-client` as a local path `[dev-dependencies]` of `soko-server` (deferred until Wave 4 so Wave 3 `phase1-server` and `phase1-client` compiled independently in parallel), add comprehensive end-to-end server+client SDK and CLI integration tests against real `soko-server` TCP listeners and both compiled binaries (`soko` and `soko-client`), and run all workspace-wide acceptance gates.

### Scope
**Included**:
- Add `soko-client = { path = "../soko-client" }` under `[dev-dependencies]` in `crates/soko-server/Cargo.toml` (updating `Cargo.lock` with zero external crate additions).
- `crates/soko-server/tests/e2e_sdk.rs`: live end-to-end `soko-server` + `soko-client` SDK tests covering SigV4, presigned URLs (`GET`/`PUT`), Range GET `206`/`416`, conditionals `304`/`412` + `If-Range`, `HEAD` zero-body Keep-Alive reuse, `PUT`/`DELETE`/`DeleteObjects`/`CopyObject`, Multipart upload (`>10 MiB` multi-part), parallel range `download_file` (with concurrent overwrite `412` retry), `AsyncObjectReader` (`read_ranges_batch` + `prefetch_tail`), `CachedClient` `304` hit, and capability/ReadOnlyClient enforcement.
- `crates/soko-server/tests/e2e_cli.rs`: live end-to-end CLI tests exercising `soko-client` subcommands (`mb`, `put`, `head`, `ls`, `cat`, `get`, `presign`, `bench-read`, `rm`, `rb`, `--if-none-match`, `--fail-on-304`, `--cache-dir`, `--range`, `--json`, exit codes `0..=6`) and `soko` maintenance subcommands against a live/stopped `soko` server.
- Full workspace build, nextest, `fmt-check`, `clippy`, line-count audit (`<1000` lines per `.rs` file), and `verify:lean` verification.

**Excluded (Non-Goals)**:
- Modifying production code outside test wiring (unless an integration defect is discovered and routed via review/repair).
- Phase 2/3 benchmarks or optimizations.

---

## Deliverables & Exact Changes

### 1. Dev-Dependency Wiring

#### `crates/soko-server/Cargo.toml` and `Cargo.lock`
- Add `soko-client = { path = "../soko-client" }` under `[dev-dependencies]`.
- Update `Cargo.lock` via `CARGO_TERM_QUIET=true mise exec -- cargo check --workspace --all-targets`.

### 2. End-to-End SDK Integration Suite

#### `crates/soko-server/tests/e2e_sdk.rs` (keep under 800 lines)
Test cases against real `soko_server::server::start_server` on `127.0.0.1:0` with `tempfile::TempDir`:
- **SigV4 & Bucket/Object CRUD**: `create_bucket`, `head_bucket`, `list_buckets`, `put_object`, `head_object`, `get_object`, `list_objects_v2` (prefix, delimiter, pagination), `copy_object` (same & cross-bucket dual-bucket auth), `delete_object`, `delete_objects`, `delete_bucket`; verify `ReadOnlyClient` blocks mutations locally and server rejects unauthorized keys with `403`.
- **Presigned URLs (`DESIGN-003`)**: presigned `GET` succeeds with `X-Amz-Expires=3600` (and with fixed-clock server at `T+1800`); expired `60s` presigned URL rejected at `T+61` (`403`); presigned `PUT` rejected without `--allow-unsigned-payload` and accepted with `--allow-unsigned-payload`.
- **Range GET & Conditionals (`DESIGN-004`, `DESIGN-005`)**: `206` single-range (`bytes=0-9`, `bytes=10-`, `bytes=-5`), `416` out-of-bounds/inverted/empty object, malformed & multi-range -> `200`, `If-None-Match` -> `304`, `If-Match` mismatch -> `412`, `If-Range` strong ETag -> `206`, `If-Range` HTTP-date after same-second overwrite -> `200`, `HEAD` `404`/`403` zero-body followed by `GET` on reused Keep-Alive connection.
- **Multipart Upload**: `upload_file` on a `12 MiB` file (`2+` parts >= `5 MiB` each) completes with multipart ETag, downloads byte-identically, and `AbortMultipartUpload` cleans up parts cleanly.
- **Parallel Range Download & `AsyncObjectReader` & `CachedClient`**:
  - `download_file` on a `12 MiB` object with `parallel_threshold = 4 MiB`, `chunk_size = 2 MiB`, `concurrency = 4` writes exact bytes atomically without leaving `.soko-part-*` temp files.
  - Concurrent overwrite during parallel `download_file` triggers `412` retry and produces a clean single-version file (never mixed bytes).
  - `AsyncObjectReader` (`read_ranges_batch` with adjacent/overlapping/duplicate intervals + `prefetch_tail`) returns exact byte slices in caller order.
  - `CachedClient` populates `--cache-dir` on first read and serves `304` on second read.

### 3. End-to-End CLI Integration Suite

#### `crates/soko-server/tests/e2e_cli.rs` (keep under 500 lines)
Test cases invoking `soko_client::cli::run_cli` and/or compiled `soko-client` and `soko` binaries against a live `start_server` instance:
- `mb` -> `put` (file and stdin) -> `head --json` -> `ls --json` -> `cat --range bytes=0-15` -> `get` (atomic file + `--if-none-match` returning exit `0` / `--fail-on-304` returning exit `6`) -> `get --cache-dir <dir>` -> `presign --method GET --expires 3600` (fetch with HTTP client -> `200`) -> `bench-read --iterations 3 --json` -> `rm` -> `rb`.
- Error exit codes end-to-end: bad creds (`3`), missing object (`4`), `If-Match` fail / invalid range `416` (`5`), `--expires 0` (`2`).
- After shutting down server: `soko verify --data-dir <dir>` and `soko gc --data-dir <dir>` exit `0`.

---

## Pitfalls & What Not To Do

- Do NOT bind fixed ports (e.g. `9000`); always bind `127.0.0.1:0` so tests run cleanly in parallel under `cargo nextest`.
- Do NOT spawn unawaited orphan server processes; always shut down `RunningServer` cleanly at the end of every test.
- Do NOT leave any Rust source/test file at 1000+ lines; split test helpers if needed.
- Do NOT modify `verification/*.lean` or `design-docs/`.

---

## Verification & Acceptance Criteria

### Verification Commands (Full Phase 1 Workspace Acceptance Gates)
All Cargo/`mise` build/test/lint commands for this plan MUST set:
`CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-e2e-integration" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-e2e-integration/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-e2e-integration"`

1. `CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-e2e-integration" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-e2e-integration/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-e2e-integration" mise exec -- cargo build --workspace` -> exits `0`, builds all 4 crates and both binaries (`soko`, `soko-client`).
2. `CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-e2e-integration" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-e2e-integration/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-e2e-integration" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --workspace` -> exits `0`, all unit, property, and E2E tests pass.
3. `CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-e2e-integration" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-e2e-integration/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-e2e-integration" mise run fmt-check && CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-e2e-integration" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-e2e-integration/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-e2e-integration" mise run clippy` -> exits `0` with zero warnings.
4. `for f in verification/Smoke.lean verification/ByteRange.lean verification/StorageEngine.lean verification/Conditional.lean verification/ClientRangePlan.lean verification/AuthCapability.lean; do mise run verify:lean "$f" || exit $?; done` -> exits `0` for all 6 Lean files.
5. `find crates -name '*.rs' -exec wc -l {} + | awk '$1 >= 1000 && $2 != "total" { exit 1 }'` -> exits `0` (every `.rs` file strictly `< 1000` lines).

## Amendment 2026-12-02 (blocked-wave-scope-or-contract, round 1)

- **Blocker addressed**: Authorized isolated generated build and sccache output locations for Wave 4 workspace verification without touching unowned `target/` or `.mise/cache/sccache` roots.
- **Decision**: Authorized per-plan `artifactRoots` (and matching `writePaths`) at `target/plans/phase1-e2e-integration` and `.mise/cache/sccache-plans/phase1-e2e-integration`, and pinned `CARGO_TARGET_DIR`, `CARGO_BUILD_BUILD_DIR`, and `SCCACHE_DIR` on all Cargo/`mise` commands.

### Completion Criteria
- [x] `crates/soko-server/Cargo.toml` dev-dependency on `soko-client` added and `Cargo.lock` updated cleanly.
- [x] `e2e_sdk.rs` and `e2e_cli.rs` implemented (< 1000 lines each) and passing.
- [x] All 5 workspace acceptance gates pass with exit code `0`.
- [x] Progress log updated.

---

## Module Status

| Module | File Path | Status | Tests |
|--------|-----------|--------|-------|
| Server dev-dep wiring | `crates/soko-server/Cargo.toml`, `Cargo.lock` | IMPLEMENTED | `e2e_sdk.rs`, `e2e_cli.rs` |
| E2E SDK integration | `crates/soko-server/tests/e2e_sdk.rs` | IMPLEMENTED | `e2e_sdk.rs` |
| E2E CLI integration | `crates/soko-server/tests/e2e_cli.rs` | IMPLEMENTED | `e2e_cli.rs` |

---

## Progress Log

### Session: 2026-12-02
**Tasks Completed**: Plan created
**Tasks In Progress**: None
**Blockers**: None
**Notes**: Ready for Wave 4 execution after `phase1-server` and `phase1-client`.

### Session: 2026-12-02 — integration implementation
**Tasks Completed**: Added local client dev-dependency and initial live SDK and CLI suites. Workspace build and 125 tests passed on the initial snapshot.
**Tasks In Progress**: Formal review and workflow finalization.
**Verification**: Final workspace build, nextest (128 passed), fmt-check, clippy, line audit, and six Lean proofs passed. Logs: `tmp/phase1-core-read-optimized-mvp-20261202-1/phase1-e2e-integration/` (final5 and lean-elan). SDK and CLI tests contain 793 and 243 lines respectively.
**Blockers**: None.

## Related Plans
- **Depends On**: `impl-plans/completed/phase1-server.md`, `impl-plans/completed/phase1-client.md`
- **Next**: None (completes Phase 1 Core Read-Optimized MVP)
