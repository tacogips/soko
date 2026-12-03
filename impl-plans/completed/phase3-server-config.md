# Phase 3: Server Configuration & CLI Flags (`--tail-cache-*`, `--read-hint`, `--io-engine`)

**Plan ID**: `phase3-server-config`
**Status**: Completed
**Design Reference**: `design-docs/specs/command.md#soko-serve-flags-and-options`, `design-docs/specs/design-storage-engine.md#phase-3-extreme-nvme-read-scaling`
**Created**: 2026-12-03
**Last Updated**: 2026-12-03
**Depends On**: `phase3-foundation`

---

## Intent and Repository Context

Add Phase 3 configuration fields, validation rules, and CLI/TOML parsing to `soko-server` (`crates/soko-server/src/config.rs` and `crates/soko-server/src/cli.rs`), wire them into `StorageConfig` when starting `soko serve`, and map `StorageError::UnsupportedIoEngine` to CLI exit code `2`.

### Non-Goals
- Do not modify `ops_object.rs`, `fast_read.rs`, `server.rs`, `soko-storage/`, or `soko-client/`.
- Do not change any existing Phase 1/2 CLI flag defaults or exit codes.

---

## Target Files and Exact Contracts

### 1. `crates/soko-server/src/config.rs`
- Imitate `ZeroCopyMode`, `ServerConfig`, `FileConfig`, `from_toml`, and `validate` in `crates/soko-server/src/config.rs:10-327`.
- Add helper parsers:
  - `pub fn parse_read_hint(value: &str) -> anyhow::Result<ReadHintPolicy>` (`"auto" | "sequential" | "random" | "off"`).
  - `pub fn parse_io_engine(value: &str) -> anyhow::Result<IoEngineMode>` (`"auto" | "pread" | "io_uring"`).
- Extend `ServerConfig` (with defaults in `ServerConfig::default()`):
  - `pub tail_cache_bytes: u64` (`0`)
  - `pub tail_cache_max_slice: u64` (`262_144`)
  - `pub read_hint: ReadHintPolicy` (`ReadHintPolicy::Auto`)
  - `pub io_engine: IoEngineMode` (`IoEngineMode::Auto`)
- Extend `FileConfig` (`#[serde(default, deny_unknown_fields)]`):
  - `tail_cache_bytes: Option<u64>`
  - `tail_cache_max_slice: Option<u64>`
  - `read_hint: Option<String>`
  - `io_engine: Option<String>`
- Parse all four in `ServerConfig::from_toml`.
- Extend `ServerConfig::validate(&self)`:
  - Reject `self.tail_cache_max_slice == 0 || self.tail_cache_max_slice > u64::from(u32::MAX)` with descriptive error (`exit 2`).
  - When `self.io_engine == IoEngineMode::IoUring`: on `#[cfg(not(all(target_os = "linux", feature = "io-uring")))]`, fail validation immediately with a clear error message stating whether `io_uring` is unsupported on this platform (non-Linux) or requires building with Cargo feature `io-uring` (Linux without feature), so `soko serve` exits with code `2` before opening storage! (On Linux with feature `io-uring`, runtime probe validation happens in `StorageEngine::open`, whose `UnsupportedIoEngine` also maps to exit code `2`.)

### 2. `crates/soko-server/src/cli.rs`
- Imitate `ServeArgs` and `serve()` in `crates/soko-server/src/cli.rs:56-350`.
- Add CLI flags to `ServeArgs`:
  - `#[arg(long)] tail_cache_bytes: Option<u64>`
  - `#[arg(long)] tail_cache_max_slice: Option<u64>`
  - `#[arg(long, value_parser = ["auto", "sequential", "random", "off"])] read_hint: Option<String>`
  - `#[arg(long, value_parser = ["auto", "pread", "io_uring"])] io_engine: Option<String>`
- Apply CLI overrides on top of TOML `ServerConfig` in `serve()` before `config.validate().map_err(invalid)?`.
- Propagate all four fields into `StorageConfig` before calling `StorageEngine::open(storage)`:
  - `storage.tail_cache_bytes = config.tail_cache_bytes;`
  - `storage.tail_cache_max_slice = config.tail_cache_max_slice;`
  - `storage.read_hint = config.read_hint;`
  - `storage.io_engine = config.io_engine;`
- Map `StorageEngine::open(storage)` errors so `StorageError::UnsupportedIoEngine(msg)` returns `invalid(anyhow::anyhow!(msg))` (exit code `2`) while other storage errors continue returning `runtime(err)` (exit code `1`).

---

## Key Pitfalls and What NOT to Do
- **TOML `deny_unknown_fields`**: Every new TOML key (`tail_cache_bytes`, `tail_cache_max_slice`, `read_hint`, `io_engine`) must match `design-docs/specs/command.md` spelling exactly.
- **Exit code `2` guarantee for `--io-engine io_uring`**: Must exit `2` (never `1`) both via CLI flag (`soko serve --io-engine io_uring`) and via TOML (`io_engine = "io_uring"`) on macOS and feature-disabled Linux builds.
- **Precedence**: CLI flags MUST override TOML values, which override defaults.

---

## Tests and Verification
- Add `crates/soko-server/tests/phase3_config_cli.rs`:
  - `ServerConfig::default()` has `tail_cache_bytes == 0`, `tail_cache_max_slice == 262_144`, `read_hint == Auto`, `io_engine == Auto`.
  - TOML parsing accepts valid `tail_cache_bytes`, `tail_cache_max_slice`, `read_hint` (`auto`/`sequential`/`random`/`off`), and `io_engine` (`auto`/`pread`) and rejects invalid values (`read_hint = "fast"`, `io_engine = "epoll"`).
  - `validate()` rejects `tail_cache_max_slice = 0` and `tail_cache_max_slice = u64::from(u32::MAX) + 1`, and rejects `io_engine = IoUring` when `#[cfg(not(all(target_os = "linux", feature = "io-uring")))]`.
  - Binary CLI invocation tests (imitating `crates/soko-server/tests/server_cli.rs`):
    - `soko serve --io-engine io_uring` exits with code `2` on non-Linux / non-feature builds and writes a clear diagnostic to stderr.
    - `soko serve --config <toml-with-io_engine=io_uring>` exits with code `2` on non-Linux / non-feature builds.
    - `soko serve --tail-cache-max-slice 0` exits with code `2`.
    - `soko serve --read-hint invalid` and `soko serve --io-engine invalid` exit with code `2`.
- Verification commands:
  - `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p3-server-cfg CARGO_BUILD_BUILD_DIR=/tmp/soko-p3-server-cfg RUSTC_WRAPPER= cargo nextest run -p soko-server --test phase3_config_cli --test server_cli --test config_and_tls` -> all pass.
  - `CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p3-server-cfg CARGO_BUILD_BUILD_DIR=/tmp/soko-p3-server-cfg RUSTC_WRAPPER= cargo clippy -p soko-server --all-targets -- -D warnings` -> exit 0.

---

## Completion Criteria
- [x] `ServerConfig`, `FileConfig`, `validate()`, and `ServeArgs`/`serve()` support all 4 Phase 3 flags/TOML fields with exit code `2` on invalid values and unsupported explicit `io_uring`.
- [x] `phase3_config_cli`, `server_cli`, `config_and_tls`, and clippy `-D warnings` pass cleanly.
- [x] Progress log updated.

## Progress Log
### Session: 2026-12-03
- **Status**: Completed
- **Changes**:
  - `crates/soko-server/src/config.rs`: Added `parse_read_hint` and `parse_io_engine`, extended `ServerConfig` and `FileConfig` with `tail_cache_bytes` (default `0`), `tail_cache_max_slice` (default `262_144`), `read_hint` (default `ReadHintPolicy::Auto`), and `io_engine` (default `IoEngineMode::Auto`), wired TOML parsing in `from_toml`, and added `validate()` checks for `tail_cache_max_slice` bounds (`1..=u32::MAX`) and unsupported `IoEngineMode::IoUring` on non-Linux or non-`io-uring`-feature builds.
  - `crates/soko-server/src/cli.rs`: Added `--tail-cache-bytes`, `--tail-cache-max-slice`, `--read-hint`, and `--io-engine` flags to `ServeArgs`, applied CLI overrides over TOML values in `serve()`, propagated all 4 fields into `StorageConfig`, and mapped `StorageError::UnsupportedIoEngine` to CLI exit code `2`.
  - `crates/soko-server/tests/phase3_config_cli.rs`: Added unit and CLI integration tests covering defaults, parsers, TOML parsing, `validate()` bounds/unsupported `io_uring`, CLI precedence over TOML, and exit code `2` diagnostics.
- **Verification**:
  - `rustfmt --edition 2024` on owned files passed.
  - `cargo clippy -p soko-server --lib --bin soko --test phase3_config_cli --test server_cli --test config_and_tls --no-deps -- -D warnings` exited 0 (note: `--no-deps` used because sibling `soko-client` crate is concurrently edited by another Wave 2 subagent).
  - `cargo nextest run -p soko-server --lib --test phase3_config_cli --test server_cli --test config_and_tls`: 27 passed, 0 failed.
