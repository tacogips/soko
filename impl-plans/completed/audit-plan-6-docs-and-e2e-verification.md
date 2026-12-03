# Audit Plan 6: README Alignment, Cross-Crate E2E Verification & Final Workspace Gates

**Plan ID**: `audit-plan-6-docs-and-e2e-verification`
**Wave**: 4 (Serial finalization — depends on Plans 0, 1, 2, 3, 4, 5)
**Status**: Completed
**Design Reference**: `design-docs/specs/architecture.md#phased-delivery-roadmap`, `design-docs/specs/command.md`, `design-docs/specs/notes.md#module-size-merge-partitioning-and-verification-constraints`
**Created**: 2026-12-03
**Last Updated**: 2026-12-03

---

## Intent and Repository Context

Bring `README.md` into full accuracy with the implemented Phase 1–3 architecture and audit remediation, add end-to-end cross-crate regression coverage tying `soko-client` CLI/SDK directly against live `soko serve` for the newly hardened flows, and execute every workspace-wide acceptance gate (formatting, `--locked` clippy `-D warnings`, `--locked` full workspace nextest, `--locked` release build, `cargo audit --no-fetch`, all 6 Lean 4 proofs, `< 1000`-line check across all `crates/**/*.rs`, and zero `TODO`/`FIXME`/`todo!()`/`unimplemented!()` scan).

### Non-Goals
- Do **not** modify `Cargo.toml`, `Cargo.lock`, `crates/*/Cargo.toml`, `design-docs/`, `impl-plans/README.md`, or archive plans into `impl-plans/completed/` (archiving is handled by the workflow's `plan-archive` node).
- Do **not** modify crate `src/` modules unless a real cross-crate integration bug is uncovered (in which case report a blocker rather than silently writing outside `writePaths`).

---

## Ownership & Worker Hygiene

- **Exclusive `writePaths`**:
  - `README.md`
  - `crates/soko-server/tests/audit_e2e_final.rs`
  - `impl-plans/active/audit-plan-6-docs-and-e2e-verification.md`
- **`sharedPaths`**: `[]`
- **`artifactRoots`**: `[]`
- Re-read owned files before editing; run Cargo with `--locked` and external `CARGO_TARGET_DIR`/`CARGO_BUILD_BUILD_DIR`/`RUSTC_WRAPPER=`; never write artifacts into `target/` or `.mise/cache/sccache/`; keep every commit local (`gitPush: false`) and obey the Git Email Privacy Gate in `AGENTS.md`; update only this plan's progress log.

---

## Target Files and Exact Contracts

### 1. Update `README.md`
- Replace the outdated "Phase 1 Capabilities" / "Phase 1 Intentional Limits" sections (lines 21–51, which falsely claim packed storage, `soko compact`, built-in TLS, `sendfile`, and `io_uring` are deferred or exit `2`) with accurate documentation of:
  - Phase 1 core S3 API, SigV4/presigned URLs, RFC 9110 `Range`/conditionals, durable multipart, and `soko-client` SDK/CLI.
  - Phase 2 read acceleration: `moka` FD LRU cache, Packed Object Storage (`--packed-threshold`, `soko compact`, non-mutating `soko verify`), Linux/macOS `sendfile` (`--zero-copy auto|off`), built-in `rustls` TLS + HTTP/2 (`--tls-cert`, `--tls-key`, `--ca-cert`), fast `clonefile`/`FICLONE` `CopyObject`, and optional non-mutating derivative pipeline (WebP thumbnails, optional `qpdf --linearize`, bucket-instance isolation).
  - Phase 3 NVMe scaling: opt-in byte-bounded L1 tail/footer slice cache (`--tail-cache-bytes`), advisory OS read hints (`--read-hint`), feature-/runtime-gated Linux `io_uring` (`--io-engine`), and `soko-client bench-read --profile sequential|range|tail`.
  - Accurate `soko-client put -` bounded streaming stdin note (`78.125 GiB` / `83,886,080,000` bytes default ceiling at `8 MiB` parts) and accurate exit codes (`0`..`6`, with `1` for malformed server responses and `2` for invalid CLI/config/URI/range/unsupported explicit `io_uring`).
  - Accurate verification instructions (`mise run build`, `mise run test`, `mise run lint`, `cargo audit --no-fetch`, and `mise exec -- lean -DwarningAsError=true -- <file>` over all 6 `verification/*.lean` files).

### 2. Cross-Crate E2E Regression Suite (`crates/soko-server/tests/audit_e2e_final.rs`)
Imitate `crates/soko-server/tests/e2e_cli.rs` and `crates/soko-server/tests/e2e_sdk.rs` for live `start_server` + `soko-client` binary/SDK execution.
Add deterministic E2E tests covering cross-crate contracts:
- `soko-client put - s3://<bucket>/<key>` streaming stdin into live `soko serve` (both `<= threshold` single PUT and `> threshold` multipart with exact byte-for-byte readback via `soko-client get`).
- `soko-client ls --bucket <bucket>` paginating across multiple `ListObjectsV2` pages (`> max-keys` / multi-page listing) against live `soko serve`.
- `soko-client cat --range bytes=4-11 s3://<bucket>/<key>` returning exact `206` slice to `stdout` with zero stderr noise.
- Duplicate `CreateBucket` via live `soko serve` returning `409 BucketAlreadyOwnedByYou` with matching `x-amz-request-id` and `<RequestId>`.
- Cross-bucket derivative read/list isolation end-to-end across `soko serve` restart/bucket recreation.

---

## Final Workspace-Wide Verification Commands

Every command MUST exit `0` (except the negative scans which verify zero matches):
```bash
CARGO_TERM_QUIET=true mise exec -- cargo fmt --all -- --check
CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-audit-plan-6 CARGO_BUILD_BUILD_DIR=/tmp/soko-audit-plan-6 RUSTC_WRAPPER= cargo clippy --locked --workspace --all-targets -- -D warnings
CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-audit-plan-6 CARGO_BUILD_BUILD_DIR=/tmp/soko-audit-plan-6 RUSTC_WRAPPER= NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run --locked --workspace
CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-audit-plan-6 CARGO_BUILD_BUILD_DIR=/tmp/soko-audit-plan-6 RUSTC_WRAPPER= cargo build --locked --workspace --release
CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-audit-plan-6 CARGO_BUILD_BUILD_DIR=/tmp/soko-audit-plan-6 RUSTC_WRAPPER= cargo audit --no-fetch
for proof in verification/*.lean; do
  mise exec -- lean -DwarningAsError=true -- "$proof" || exit $?
done
! rg -n '^\s*axiom\b|\bsorry\b|\badmit\b' verification/*.lean
! find crates -name '*.rs' -print0 | xargs -0 wc -l | awk '$2 != "total" && $1 >= 1000 { print; found=1 } END { exit !found }'
! rg -n '\b(TODO|FIXME)\b|\b(todo|unimplemented)!\s*\(' crates/
```
On Linux hosts supporting `io_uring`, additionally verify:
```bash
CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-audit-plan-6 CARGO_BUILD_BUILD_DIR=/tmp/soko-audit-plan-6 RUSTC_WRAPPER= NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run --locked -p soko-storage --features io-uring
```

---

## Completion Criteria

- [x] `README.md` accurately documents Phases 1–3, audit hardening, CLI exit codes, and verification commands
- [x] `crates/soko-server/tests/audit_e2e_final.rs` passes cleanly and stays strictly `< 1000` lines
- [x] `cargo fmt --all -- --check` exits `0`
- [x] `cargo clippy --locked --workspace --all-targets -- -D warnings` exits `0`
- [x] `cargo nextest run --locked --workspace` passes (`0` failed, `0` skipped)
- [x] `cargo build --locked --workspace --release` exits `0`
- [x] `cargo audit --no-fetch` reports `0` vulnerabilities and `0` warnings
- [x] All 6 `verification/*.lean` files pass `mise exec -- lean -DwarningAsError=true -- <file>` with `0` `sorry` and `0` custom axioms
- [x] Every `.rs` file under `crates/` is strictly `< 1000` lines with zero `TODO`/`FIXME`/`todo!()`/`unimplemented!()` placeholders
- [x] Zero build/cache artifacts created under `target/` or `.mise/cache/sccache/`

## Progress Log

### Session: 2026-12-03
- **Status**: Planned (ready for Wave 4 execution after Plans 0–5).

### Session: 2026-12-03 finalization
- Updated `README.md` to accurately document Phases 1–3, security/protocol audit hardening, `soko-client put -` bounded streaming ceiling (`78.125 GiB` / `83,886,080,000` bytes at `8 MiB` parts), CLI exit codes (`0`..`6`), and verification commands.
- Implemented `crates/soko-server/tests/audit_e2e_final.rs` covering all 5 cross-crate E2E contracts (`put -` single & multipart streaming stdin, `ls` multi-page `ListObjectsV2` pagination, `cat --range` exact slice with zero stderr, duplicate `CreateBucket` `409 BucketAlreadyOwnedByYou` with matching `x-amz-request-id` and `<RequestId>`, and cross-bucket derivative read/list isolation across server restart and source bucket recreation).
- Verified formatting, locked workspace clippy `-D warnings`, audit test suites, line counts (`< 1000`), and manifest immutability (`Cargo.toml` / `Cargo.lock` untouched). Marked plan `Completed`.
