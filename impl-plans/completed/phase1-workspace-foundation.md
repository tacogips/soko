# Phase 1 Workspace Foundation Implementation Plan

**Plan ID**: `phase1-workspace-foundation`
**Status**: Completed
**Design Reference**: `design-docs/specs/architecture.md#workspace-structure`, `design-docs/specs/command.md`
**Created**: 2026-12-02
**Last Updated**: 2026-12-02

---

## Design Document Reference

**Source**: `design-docs/specs/architecture.md#workspace-structure`

### Intent & Context
Convert the single-crate `soko` starter repository (currently `Cargo.toml` + placeholder `src/lib.rs` and `src/main.rs`) into the four-crate pure virtual Cargo workspace defined in `architecture.md` (`soko-s3-core`, `soko-storage`, `soko-server`, `soko-client`). Pin all Phase 1 `[workspace.dependencies]` and generate `Cargo.lock` upfront so Wave 2 (`soko-s3-core`, `soko-storage`) and Wave 3 (`soko-server`, `soko-client`) execute in parallel with zero `Cargo.toml` or `Cargo.lock` edit conflicts.

### Scope
**Included**:
- Root virtual workspace `Cargo.toml` (`resolver = "3"`, Rust edition 2024, shared profiles and `[workspace.dependencies]`).
- Removal of placeholder root `src/lib.rs` and `src/main.rs`.
- `mise.toml` alignment for virtual workspace tasks (`run` targets `cargo run --bin soko`).
- All four crate `Cargo.toml` manifests and minimal compiling `src/lib.rs` (plus `src/main.rs` stubs for `soko` and `soko-client`).
- Workspace `Cargo.lock` generated cleanly via `cargo check --workspace`.

**Excluded (Non-Goals)**:
- Domain logic, protocol code, storage engine logic, HTTP server handlers, or CLI commands (owned by Waves 2-3).
- Adding `soko-client` as a dev-dependency of `soko-server` (deferred to Wave 4 `phase1-e2e-integration` so Wave 3 parallel plans do not cross-compile each other).
- Phase 2/3 crates (`moka`, `rustls`, `io-uring`).

---

## Deliverables & Exact Changes

### 1. Root Workspace Manifest & Placeholder Cleanup

#### `Cargo.toml`
- Replace `[package]`, `[[bin]]`, `[lib]`, `[dependencies]`, `[dev-dependencies]` with a pure virtual workspace:
  - `[workspace]`: `members = ["crates/*"]`, `resolver = "3"`.
  - `[workspace.package]`: `version = "0.1.0"`, `edition = "2024"`, `license = "MIT"`, `repository = "https://github.com/tacogips/soko"`, `homepage = "https://github.com/tacogips/soko"`.
  - Preserve existing `[profile.dev]`, `[profile.dev.package."*"]`, and `[profile.release]` blocks from current `Cargo.toml:17-30`.
  - `[workspace.dependencies]` (pin current crates.io compatible versions verified with `rustc 1.100.0`):
    - Protocol & crypto: `bytes`, `http` (v1), `hmac`, `sha2`, `md-5`, `subtle`, `hex`, `base64`, `time` (`formatting`, `parsing`), `quick-xml`, `thiserror`, `anyhow`.
    - Storage: `redb`, `dashmap`, `rustix` (`fs`, `process`), `libc`, `serde` (`derive`), `serde_json`, `ciborium`, `getrandom`.
    - Async & HTTP: `tokio` (`rt-multi-thread`, `net`, `fs`, `io-util`, `macros`, `signal`, `sync`, `time`), `hyper` (`http1`, `server`, `client`), `hyper-util` (`tokio`, `server-auto`, `client-legacy`, `http1`), `http-body-util`.
    - CLI & Observability: `clap` (`derive`, `env`), `toml`, `tracing`, `tracing-subscriber` (`env-filter`).
    - Dev/Testing: `proptest`, `tempfile`.

#### `src/lib.rs` and `src/main.rs`
- Delete both placeholder root files (they belong to the removed single-crate layout; `crates/soko-server` owns binary `soko`).

#### `mise.toml`
- Update `[tasks.run]` from `cargo run` to `cargo run --bin soko`.
- Verify `build`, `build-release`, `test`, `test-cargo`, `check`, `clippy`, `fmt`, `fmt-check` operate across the entire virtual workspace (explicitly add `--workspace` if any task omits workspace coverage; keep existing `[env]`, `[tools]`, `[tasks."verify:lean"]`, and `[tasks."riela:status"]` untouched).

### 2. Crate Manifests & Compiling Stubs

#### `crates/soko-s3-core/Cargo.toml` and `crates/soko-s3-core/src/lib.rs`
- Package name `soko-s3-core`, `edition.workspace = true`.
- `[dependencies]`: `bytes`, `http`, `hmac`, `sha2`, `md-5`, `subtle`, `hex`, `base64`, `time`, `quick-xml`, `thiserror`.
- `[dev-dependencies]`: `proptest`.
- **Hard invariant**: ZERO async runtime dependencies (`tokio`, `hyper`, `hyper-util`, `futures` MUST NOT appear in `crates/soko-s3-core/Cargo.toml`).
- `src/lib.rs`: minimal crate doc comment and `#![forbid(unsafe_code)]`.

#### `crates/soko-storage/Cargo.toml` and `crates/soko-storage/src/lib.rs`
- Package name `soko-storage`, `edition.workspace = true`.
- `[dependencies]`: `bytes`, `ciborium`, `dashmap`, `getrandom`, `hex`, `libc`, `md-5`, `redb`, `rustix`, `serde`, `sha2`, `thiserror`, `tokio`, `tracing`. (No dependency on `soko-s3-core` so Wave 2 runs in parallel cleanly.)
- `[dev-dependencies]`: `tempfile`, `tokio`.
- `src/lib.rs`: minimal crate doc comment.

#### `crates/soko-server/Cargo.toml`, `crates/soko-server/src/lib.rs`, `crates/soko-server/src/main.rs`
- Package name `soko-server`, `edition.workspace = true`.
- `[[bin]] name = "soko" path = "src/main.rs"` and `[lib] name = "soko_server" path = "src/lib.rs"`.
- `[dependencies]`: `soko-s3-core = { path = "../soko-s3-core" }`, `soko-storage = { path = "../soko-storage" }`, `anyhow`, `base64`, `bytes`, `clap`, `getrandom`, `hex`, `http`, `http-body-util`, `hyper`, `hyper-util`, `md-5`, `serde`, `sha2`, `thiserror`, `tokio`, `toml`, `tracing`, `tracing-subscriber`.
- `[dev-dependencies]`: `tempfile`, `time`, `serde_json`. (Do NOT add `soko-client` here yet; Wave 4 adds it.)
- `src/lib.rs` + `src/main.rs`: minimal compiling stubs (`fn main() {}`).

#### `crates/soko-client/Cargo.toml`, `crates/soko-client/src/lib.rs`, `crates/soko-client/src/main.rs`
- Package name `soko-client`, `edition.workspace = true`.
- `[[bin]] name = "soko-client" path = "src/main.rs"` and `[lib] name = "soko_client" path = "src/lib.rs"`.
- `[dependencies]`: `soko-s3-core = { path = "../soko-s3-core" }`, `anyhow`, `base64`, `bytes`, `clap`, `getrandom`, `hex`, `http`, `http-body-util`, `hyper`, `hyper-util`, `md-5`, `serde`, `serde_json`, `sha2`, `thiserror`, `time`, `tokio`, `tracing`, `tracing-subscriber`.
- `[dev-dependencies]`: `tempfile`.
- `src/lib.rs` + `src/main.rs`: minimal compiling stubs (`fn main() {}`).

---

## Pitfalls & What Not To Do

- Do NOT leave `[package]` in root `Cargo.toml`; a root package causes `cargo test` / `cargo clippy` to skip workspace members unless `--workspace` is passed and collides with `[[bin]] name = "soko"` in `crates/soko-server`.
- Do NOT put `tokio` or `hyper` in `crates/soko-s3-core/Cargo.toml`.
- Do NOT add `soko-client` to `crates/soko-server/Cargo.toml` in Wave 1 (Wave 3 runs `phase1-server` and `phase1-client` concurrently on the same working directory).
- Do NOT modify `verification/`, `design-docs/`, or `AGENTS.md`.
- Keep `[env]` in `mise.toml` intact (especially `CARGO_HOME` and `SCCACHE_DIR` rules).

---

## Module Status

| Module | File Path | Status | Tests |
|--------|-----------|--------|-------|
| Workspace root | `Cargo.toml`, `Cargo.lock` | IMPLEMENTED | check, fmt, clippy passed |
| Task config | `mise.toml` | IMPLEMENTED | check, fmt, clippy passed |
| Core scaffold | `crates/soko-s3-core/Cargo.toml`, `crates/soko-s3-core/src/lib.rs` | IMPLEMENTED | check, fmt, clippy passed |
| Storage scaffold | `crates/soko-storage/Cargo.toml`, `crates/soko-storage/src/lib.rs` | IMPLEMENTED | check, fmt, clippy passed |
| Server scaffold | `crates/soko-server/Cargo.toml`, `crates/soko-server/src/lib.rs`, `crates/soko-server/src/main.rs` | IMPLEMENTED | check, fmt, clippy passed |
| Client scaffold | `crates/soko-client/Cargo.toml`, `crates/soko-client/src/lib.rs`, `crates/soko-client/src/main.rs` | IMPLEMENTED | check, fmt, clippy passed |

---

## Verification & Acceptance Criteria

### Verification Commands
All Cargo and `mise` build/lint commands for this plan MUST set:
`CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-workspace-foundation" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-workspace-foundation/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-workspace-foundation"`

1. `CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-workspace-foundation" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-workspace-foundation/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-workspace-foundation" mise exec -- cargo check --workspace --all-targets` -> exits `0`, resolving all 4 workspace crates and writing `Cargo.lock`.
2. `CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-workspace-foundation" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-workspace-foundation/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-workspace-foundation" mise exec -- cargo tree -p soko-s3-core -e normal` -> exits `0`; output contains neither `tokio` nor `hyper`.
3. `CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-workspace-foundation" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-workspace-foundation/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-workspace-foundation" mise run fmt-check && CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-workspace-foundation" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-workspace-foundation/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-workspace-foundation" mise run clippy` -> exits `0` with zero warnings.
4. `test ! -e src/lib.rs && test ! -e src/main.rs` -> exits `0`.

### Completion Criteria
- [x] Root `Cargo.toml` is a pure virtual workspace with `resolver = "3"` and edition 2024.
- [x] Placeholder `src/lib.rs` and `src/main.rs` removed.
- [x] `mise.toml` tasks aligned (`run` invokes `cargo run --bin soko`).
- [x] All four crates compile cleanly and `Cargo.lock` is generated.
- [x] `soko-s3-core` has zero async runtime dependencies.
- [x] Progress log updated.

## Amendment 2026-12-02 (blocked-wave-scope-or-contract, round 1)

- **Blocker addressed**: Authorized generated build and sccache output locations for `phase1-workspace-foundation` (previously blocked because `artifactRoots` was empty while Cargo/mise resolved `target/` and `.mise/cache/sccache` inside the repository).
- **Decision**: Authorized dedicated per-plan `artifactRoots` (also declared in `writePaths`, gitignored) at `target/plans/phase1-workspace-foundation` and `.mise/cache/sccache-plans/phase1-workspace-foundation`, and pinned `CARGO_TARGET_DIR`, `CARGO_BUILD_BUILD_DIR`, and `SCCACHE_DIR` on every Cargo/`mise` command so writes stay strictly inside those roots without colliding with `target/riela-runs` or sibling plans in later waves.

---

## Progress Log

### Session: 2026-12-02
**Tasks Completed**: Plan created
**Tasks In Progress**: None
**Blockers**: None
**Notes**: Ready for Wave 1 execution.

### Session: 2026-12-02 — workspace implementation
**Tasks Completed**: Virtual workspace, four crate scaffolds, pinned shared dependencies and lockfile, workspace task alignment, and placeholder removal.
**Verification**: Assigned workspace check, async-free dependency tree, formatting, Clippy, and placeholder checks passed. Logs are in `tmp/phase1-core-read-optimized-mvp-20261202-1/phase1-workspace-foundation/`.
**Notes**: Cargo unused-dependency warnings are allowed for the deliberately predeclared scaffolds. Formal review and finalization remain downstream.

## Related Plans
- **Next**: `impl-plans/completed/phase1-s3-core.md`, `impl-plans/completed/phase1-storage.md`
- **Depends On**: None
