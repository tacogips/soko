# Phase 2: soko-server Configuration, Built-in Rustls TLS, and HTTP/2 Authority Normalization

**Plan ID**: `phase2-server-tls-config`
**Status**: In Progress
**Design Reference**: `design-docs/specs/architecture.md#layer-breakdown`, `design-docs/specs/command.md#soko-serve-flags-and-options`
**Created**: 2026-12-03
**Last Updated**: 2026-12-03
**Depends On**: `phase2-foundation`

---

## Intent and Repository Context

Extend `ServerConfig` (and TOML `[derivatives]` parsing/validation) with all Phase 2 server options and implement `crates/soko-server/src/tls.rs` providing `rustls` TLS server configuration (`tokio_rustls::TlsAcceptor` with ALPN `["h2", "http/1.1"]`) and HTTP/2 `:authority` -> `host` normalization.

### Non-Goals
- Do not modify `server.rs`, `cli.rs`, `ops_*.rs`, `sendfile.rs`, or `derivatives_codec.rs` here (wired in Wave 4 `phase2-server-wiring`).
- Do not break any existing `ServerConfig` field names/types used by Phase 1 tests (all Phase 1 tests construct `ServerConfig { listen: ..., ..ServerConfig::default() }`).

---

## Target Files and Exact Contracts

### 1. `crates/soko-server/src/config.rs`
- Imitate `ServerConfig`, `FileConfig`, and `validate()` in `config.rs:10-204`.
- Add types:
  ```rust
  #[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
  pub enum ZeroCopyMode { #[default] Auto, Off }

  #[derive(Debug, Clone, PartialEq, Eq)]
  pub struct DerivativesConfig {
      pub enabled: bool,                    // default false
      pub target_bucket: Option<String>,    // default None
      pub prefix: String,                   // default "_soko_derived/"
      pub thumbnail_sizes: Vec<u32>,        // default vec![256, 512, 1024]
      pub max_source_bytes: u64,            // default 67_108_864 (64 MiB)
      pub max_concurrency: usize,           // default 2
      pub queue_capacity: usize,            // default 256
      pub qpdf_bin: PathBuf,                // default "qpdf"
      pub qpdf_timeout_secs: u64,           // default 30
  }
  ```
- Extend `ServerConfig` (keeping every Phase 1 field intact):
  - Change default `packed_threshold` from `0` to `1_048_576` (1 MiB) per `command.md` and `qa-storage-defaults.md` #1.
  - Add `pub segment_max_bytes: u64` (default `268_435_456`), `pub compact_interval_secs: u64` (default `60`), `pub compact_dead_ratio: f64` (default `0.5`), `pub zero_copy: ZeroCopyMode` (default `Auto`), `pub tls_cert: Option<PathBuf>`, `pub tls_key: Option<PathBuf>`, `pub derivatives: DerivativesConfig`.
- Extend `FileConfig` (`#[serde(default, deny_unknown_fields)]`) to parse all new top-level keys (`segment_max_bytes`, `compact_interval_secs`, `compact_dead_ratio`, `zero_copy`, `tls_cert`, `tls_key`) and optional `[derivatives]` table (`FileDerivativesConfig` with `deny_unknown_fields`).
- Add `pub fn parse_thumbnail_sizes_csv(csv: &str) -> anyhow::Result<Vec<u32>>` (non-empty, `1..=8` entries, each `1..=4096`, deduplicated or validated cleanly).
- Update `ServerConfig::validate(&self)`:
  - Remove Phase 1 `packed_threshold > 0` rejection.
  - Validate `segment_max_bytes > 0`.
  - Validate `compact_dead_ratio.is_finite() && compact_dead_ratio > 0.0 && compact_dead_ratio <= 1.0`.
  - Validate TLS cert/key pairing: `self.tls_cert.is_some() == self.tls_key.is_some()` (half-specified returns error -> CLI exits `2`).
  - Validate `derivatives`: `prefix` non-empty; if `target_bucket` is `Some(ref b)` validate `BucketName::new(b)`; `thumbnail_sizes` has `1..=8` elements all in `1..=4096`; `max_source_bytes > 0`, `max_concurrency > 0`, `queue_capacity > 0`, `qpdf_timeout_secs > 0`.
- Update inline unit test `rejects_unsupported_or_invalid_configuration` in `config.rs` (lines 229-238) so `packed_threshold = 1` is now accepted and invalid Phase 2 values (half-specified TLS, `segment_max_bytes = 0`, `compact_dead_ratio = 0.0`, empty `derivatives.prefix`, invalid `thumbnail_sizes`) are rejected.

### 2. `crates/soko-server/src/tls.rs`
- `pub fn build_tls_acceptor(cert_path: &Path, key_path: &Path) -> anyhow::Result<tokio_rustls::TlsAcceptor>`:
  - Reads PEM certificate chain via `rustls_pemfile::certs` (must be non-empty) and PEM private key via `rustls_pemfile::private_key` (must be present).
  - Builds `rustls::ServerConfig` with `rustls::crypto::ring::default_provider()`, `with_no_client_auth()`, `with_single_cert(certs, key)`.
  - Sets `server_config.alpn_protocols = vec![b"h2".to_vec(), b"http/1.1".to_vec()]`.
  - Returns `TlsAcceptor::from(Arc::new(server_config))`.
- `pub fn normalize_request_host(uri: &http::Uri, headers: &mut Vec<(String, String)>) -> Result<(), S3Error>`:
  - Collects existing `host` header values (case-insensitive). Rejects multiple `host` headers with `400 InvalidRequest`.
  - Checks `uri.authority().map(Authority::as_str)` (which Hyper populates from HTTP/2 `:authority` or absolute-form HTTP/1.1 URI).
  - If `host` is absent and `:authority` is present: pushes `("host".into(), authority.to_owned())`.
  - If BOTH `host` and `:authority` are present and differ (case-insensitive ASCII comparison): rejects with `400 InvalidRequest`!
  - Leaves single matching `host` unchanged.

---

## Key Pitfalls and What NOT to Do
- **Half-specified TLS flags/config**: Both CLI and TOML can supply `tls_cert` without `tls_key` or vice versa; checking in `ServerConfig::validate()` catches both paths uniformly.
- **HTTP/2 `:authority` vs `host` conflict**: Must reject conflicting values with `400 InvalidRequest` rather than silently overwriting `host`, preventing virtual-host routing / SigV4 canonicalization drift.
- **TOML `deny_unknown_fields`**: Every key documented in `design-docs/specs/command.md` lines 59-92 MUST be accepted by `FileConfig` and `FileDerivativesConfig`.
- **Keep `soko-server/src/config.rs` under 450 lines**.

---

## Tests and Verification
- Add `crates/soko-server/tests/config_and_tls.rs`:
  - Full TOML config snippet from `design-docs/specs/command.md` parses and validates cleanly.
  - Default `ServerConfig::default()` has `packed_threshold == 1_048_576`, `segment_max_bytes == 268_435_456`, `compact_interval_secs == 60`, `compact_dead_ratio == 0.5`, `zero_copy == ZeroCopyMode::Auto`, `derivatives.enabled == false`.
  - Invalid configs rejected: `tls_cert` alone, `tls_key` alone, `segment_max_bytes = 0`, `compact_dead_ratio = 0.0` / `1.5` / `NaN`, invalid `zero_copy = "maybe"`, empty `derivatives.prefix`, invalid `derivatives.target_bucket`, `thumbnail_sizes` empty / `0` / `4097` / 9 sizes.
  - `build_tls_acceptor`: valid `rcgen` PEM cert+key loads and completes TLS handshake with `tokio-rustls` client advertising ALPN `h2` (verifies `h2` negotiated) and `http/1.1` (verifies `http/1.1` negotiated); corrupt/missing PEM fails with clear error.
  - `normalize_request_host`: HTTP/2 URI with `:authority` and no `host` synthesizes single `host`; matching `host` + `:authority` succeeds; conflicting `host` vs `:authority` returns `400 InvalidRequest`; duplicate `host` headers return `400 InvalidRequest`.
- Verification commands (using authorized external build/cache locations outside the repo):
  - `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p2-server-tls-config CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-server-tls-config RUSTC_WRAPPER= cargo nextest run -p soko-server --lib --test config_and_tls` -> all pass.
  - `CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p2-server-tls-config CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-server-tls-config RUSTC_WRAPPER= cargo clippy -p soko-server --test config_and_tls --lib -- -D warnings` -> exit 0.

---

## Amendment 2026-12-03 (blocked-wave-scope-or-contract, round 1)
- **Decision (External build/cache contract)**: Run every Cargo command with `CARGO_TARGET_DIR=/tmp/soko-p2-server-tls-config CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-server-tls-config RUSTC_WRAPPER=` after `mise exec -- env` (keeping `CARGO_HOME` at `~/.cargo`, `CARGO_TERM_QUIET=true`, and `artifactRoots: []`) so zero build/cache artifacts are written to `target/` or `.mise/cache/sccache/` and parallel Wave 2 workers never contend on build locks.

---

## Completion Criteria
- [x] `ServerConfig` and TOML parser support all Phase 2 options with strict validation.
- [x] `tls.rs` implements `build_tls_acceptor` (ALPN `h2` + `http/1.1`) and `normalize_request_host`.
- [x] Unit tests in `config.rs` and `tests/config_and_tls.rs` pass cleanly.

## Progress Log
### Session: 2026-12-03
- **Status**: Planned (Ready for Wave 2 execution).

### Session: 2026-12-03 (implementation)
- Implemented Phase 2 configuration, validation, TLS acceptor, host normalization, and scoped tests.
- Required nextest and Clippy gates remain blocked by concurrent sibling compilation/lint failures in `crates/soko-client/src/transport.rs` and `crates/soko-storage/src/io_ops.rs`; complete logs are in `tmp/phase2-read-acceleration-20261203-1/phase2-server-tls-config/nextest-2.log` and `clippy-2.log`. Rerun both after those files are repaired.
- Formal review and integration remain downstream.

### Session: 2026-12-03 (verification retry)
- Scoped nextest passed 13 tests and scoped Clippy passed after the sibling fixes; logs: `tmp/phase2-read-acceleration-20261203-1/phase2-server-tls-config/nextest-retry-3.log` and `clippy-retry-3.log` in the same directory.
- Formal review and integration remain downstream.
