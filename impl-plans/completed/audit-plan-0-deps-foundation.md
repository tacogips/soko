# Audit Plan 0: Workspace Manifest, Lockfile & Dependency Audit Remediation

**Plan ID**: `audit-plan-0-deps-foundation`
**Wave**: 1 (Foundation — runs in parallel with `audit-plan-1-lean-verification`)
**Status**: Ready
**Design Reference**: `design-docs/specs/notes.md#security-audit-dependency-hygiene-and-rollout-constraints`, `design-docs/specs/architecture.md#layer-breakdown`, `design-docs/specs/design-soko-client.md#transport-connection-management-and-capability-guardrails`
**Created**: 2026-12-03
**Last Updated**: 2026-12-03

---

## Intent and Repository Context

Resolve all RustSec security vulnerabilities, unmaintained crate warnings, yanked crate warnings, and unused crate dependencies in a single exclusive owner plan so all downstream parallel crate plans (Plans 2–6) run strictly with `--locked` against a clean, audited `Cargo.lock` without manifest or lockfile merge conflicts.

Current baseline findings from `cargo audit --no-fetch`:
- `quick-xml 0.38.4`: `RUSTSEC-2026-0195` (unbounded namespace-declaration allocation DoS) and `RUSTSEC-2026-0194` (quadratic duplicate-attribute check). Cached locally in `~/.cargo/registry/cache/`: `quick-xml-0.41.0.crate`, `quick-xml-0.42.0.crate`.
- `rustls-pemfile 2.2.0`: `RUSTSEC-2025-0134` (unmaintained). Replace with `rustls-pki-types` (`1.16.0` already in `Cargo.lock`).
- `pin-project-lite 0.2.18`: yanked release. Cached locally: `pin-project-lite-0.2.17.crate`.
- Unused direct dependencies: `bytes` and `base64` in `crates/soko-s3-core/Cargo.toml`; `thiserror` in `crates/soko-server/Cargo.toml`; `anyhow` in `crates/soko-client/Cargo.toml`.

### Non-Goals
- Do **not** implement protocol/XML/TLS behavioral refactors beyond the minimal compile-clean `quick-xml >= 0.41` and `rustls-pki-types` PEM call-site swaps required for `cargo check --workspace --locked` and existing tests to pass.
- Do **not** touch `crates/soko-storage/`, `verification/*.lean`, `design-docs/`, `README.md`, or `impl-plans/README.md`.
- Do **not** enable any Linux-only crate dependency on macOS (`io-uring` remains strictly under `[target.'cfg(target_os = "linux")'.dependencies]` in `crates/soko-storage/Cargo.toml`).
- Do **not** write build artifacts to `target/` or `.mise/cache/sccache/`. Always pass external `CARGO_TARGET_DIR` and `CARGO_BUILD_BUILD_DIR` with `RUSTC_WRAPPER=`.

---

## Ownership & Worker Hygiene

- **Exclusive `writePaths`**:
  - `Cargo.toml`
  - `Cargo.lock`
  - `crates/soko-s3-core/Cargo.toml`
  - `crates/soko-s3-core/src/xml_tree.rs`
  - `crates/soko-server/Cargo.toml`
  - `crates/soko-server/src/tls.rs`
  - `crates/soko-client/Cargo.toml`
  - `crates/soko-client/src/transport.rs`
  - `impl-plans/active/audit-plan-0-deps-foundation.md`
- **`sharedPaths`**: `[]`
- **`artifactRoots`**: `[]`
- Re-read each owned file immediately before editing; verify no unintended edits outside `writePaths`; never run concurrent git operations, create worktrees, or create branches; update only this plan's progress log.

---

## Target Files and Exact Contracts

### 1. Root Workspace Manifest (`Cargo.toml`) & Lockfile (`Cargo.lock`)
- Update `[workspace.dependencies]`:
  - Replace `quick-xml = "0.38"` with `quick-xml = "0.41"` (or `"0.42"` matching the locally cached non-vulnerable version; avoid network fetch if offline by pinning to a cached `>= 0.41` version).
  - Remove `rustls-pemfile = "2"`.
  - Add `rustls-pki-types = "1"` (resolving to `1.16.0` already in `Cargo.lock`).
- Update `Cargo.lock` offline/cleanly so:
  - `quick-xml` resolves to `>= 0.41.0` (e.g., `0.41.0` or `0.42.0`).
  - `rustls-pemfile` is completely absent from `Cargo.lock`.
  - `pin-project-lite` is downgraded/updated off yanked `0.2.18` to non-yanked `0.2.17` (`cargo update -p pin-project-lite --precise 0.2.17 --offline` or equivalent).

### 2. Crate Manifest Cleanup
- `crates/soko-s3-core/Cargo.toml`:
  - Remove unused `bytes.workspace = true` and `base64.workspace = true`. Keep `quick-xml.workspace = true` and all remaining dependencies unchanged (zero async runtime dependencies).
- `crates/soko-server/Cargo.toml`:
  - Replace `rustls-pemfile.workspace = true` with `rustls-pki-types.workspace = true`.
  - Remove unused `thiserror.workspace = true`. Keep `tracing-subscriber.workspace = true` (wired by Plan 4).
- `crates/soko-client/Cargo.toml`:
  - Replace `rustls-pemfile.workspace = true` with `rustls-pki-types.workspace = true`.
  - Remove unused `anyhow.workspace = true`. Keep `tracing-subscriber.workspace = true` (wired by Plan 5).

### 3. Minimal Compile-Clean Adapter Swaps
- `crates/soko-server/src/tls.rs` (`build_tls_acceptor`, lines 10–29):
  - Imitate existing error context style (`anyhow::Context` / `anyhow::ensure!`).
  - Replace `rustls_pemfile::certs(&mut cert_file)` with `rustls_pki_types::CertificateDer::pem_file_iter(cert_path)` (or `pem_reader_iter(&mut cert_file)` using `rustls_pki_types::pem::PemObject`), preserving the non-empty cert chain check (`anyhow::ensure!(!certs.is_empty(), ...)`).
  - Replace `rustls_pemfile::private_key(&mut key_file)` with `rustls_pki_types::PrivateKeyDer::from_pem_file(key_path)` (or `from_pem_reader(&mut key_file)`), handling missing/malformed key errors with clear `anyhow` context.
  - Preserve `normalize_request_host` unchanged (owned by Plan 4 in Wave 3).
- `crates/soko-client/src/transport.rs` (`HyperTransport::with_ca_cert_pem`, lines 225–271):
  - Replace `rustls_pemfile::certs(&mut cursor)` with `rustls_pki_types::CertificateDer::pem_slice_iter(pem)` (via `rustls_pki_types::pem::PemObject`).
  - Preserve empty/invalid PEM error behavior (rejecting empty PEM or malformed cert blocks cleanly as `ClientError::InvalidInput` / `ClientError::Transport`, matching existing `crates/soko-client/tests/tls_http2.rs`).
- `crates/soko-s3-core/src/xml_tree.rs` (`parse`, `validate_attributes`):
  - Adjust ONLY any `quick-xml >= 0.41` API differences (such as `Event::GeneralRef` / `unescape` / `BytesText::decode` / `Reader` method signatures if changed between `0.38` and `0.41`/`0.42`) so all existing `soko-s3-core` XML tests pass unchanged. Leave new XML hardening (node limit, strict XML 1.0 whitespace, leaf child checks) to Plan 2.

---

## Key Pitfalls & Constraints

- **Offline / Cached Resolution**: Do not rely on network access if offline; `quick-xml-0.41.0.crate`, `quick-xml-0.42.0.crate`, `rustls-pki-types-1.16.0.crate`, and `pin-project-lite-0.2.17.crate` are already present in `~/.cargo/registry/cache/`.
- **PEM Compatibility**: `rustls_pki_types::PrivateKeyDer::from_pem_file` supports PKCS#8, PKCS#1 (`RSA PRIVATE KEY`), and SEC1 (`EC PRIVATE KEY`), matching `rustls_pemfile::private_key`. Verify `crates/soko-server/tests/config_and_tls.rs`, `crates/soko-server/tests/e2e_phase2_tls_h2.rs`, and `crates/soko-client/tests/tls_http2.rs` all pass.
- **No Unintended Scope**: Do not touch `normalize_request_host` logic in `tls.rs` or timeout/scheme logic in `transport.rs`; those are owned by Plans 4 and 5 in Wave 3.
- **File Size & Hygiene**: Every touched Rust file stays strictly `< 1000` lines with zero `TODO`/`FIXME`/`todo!()`/`unimplemented!()`.

---

## Required Verification & Test Cases

Existing tests that MUST pass after the swap:
- `soko-s3-core`: `xml_parser_invariants` and `sigv4_and_xml` -> XML decoding with `quick-xml >= 0.41` preserves all existing parsing/escaping/error invariants.
- `soko-server`: `config_and_tls` and `e2e_phase2_tls_h2` -> PEM cert chain & private key loading via `rustls-pki-types` succeeds on valid certs/keys and fails cleanly on empty/invalid PEM.
- `soko-client`: `tls_http2` -> custom PEM CA bundle loading via `rustls-pki-types` succeeds on valid CA PEM and fails cleanly on empty/invalid PEM.
- `cargo audit --no-fetch` -> `0` vulnerabilities, `0` unmaintained warnings, `0` yanked warnings.
- `cargo check --workspace --locked` -> succeeds without rewriting `Cargo.lock`.

Exact verification commands (run from repository root; clean `/tmp/soko-audit-plan-0` afterward if desired):
```bash
CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-audit-plan-0 CARGO_BUILD_BUILD_DIR=/tmp/soko-audit-plan-0 RUSTC_WRAPPER= cargo check --workspace --all-targets --locked
CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-audit-plan-0 CARGO_BUILD_BUILD_DIR=/tmp/soko-audit-plan-0 RUSTC_WRAPPER= NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run --locked -p soko-s3-core --test xml_parser_invariants --test sigv4_and_xml
CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-audit-plan-0 CARGO_BUILD_BUILD_DIR=/tmp/soko-audit-plan-0 RUSTC_WRAPPER= NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run --locked -p soko-server --test config_and_tls --test e2e_phase2_tls_h2
CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-audit-plan-0 CARGO_BUILD_BUILD_DIR=/tmp/soko-audit-plan-0 RUSTC_WRAPPER= NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run --locked -p soko-client --test tls_http2
CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-audit-plan-0 CARGO_BUILD_BUILD_DIR=/tmp/soko-audit-plan-0 RUSTC_WRAPPER= cargo audit --no-fetch
CARGO_TERM_QUIET=true mise exec -- rustfmt --edition 2024 --check crates/soko-s3-core/src/xml_tree.rs crates/soko-server/src/tls.rs crates/soko-client/src/transport.rs
```

---

## Completion Criteria

- [x] `quick-xml >= 0.41` locked in `Cargo.toml` and `Cargo.lock`
- [x] `rustls-pemfile` completely removed from `Cargo.toml`, `Cargo.lock`, `crates/soko-server/Cargo.toml`, and `crates/soko-client/Cargo.toml`; replaced with `rustls-pki-types` (`PemObject`) in `tls.rs` and `transport.rs`
- [x] Yanked `pin-project-lite 0.2.18` replaced with non-yanked release in `Cargo.lock`
- [x] Unused dependencies removed from `soko-s3-core`, `soko-server`, and `soko-client` manifests
- [x] `cargo check --workspace --all-targets --locked` exits `0` without modifying `Cargo.lock`
- [x] `cargo audit --no-fetch` reports `0` vulnerabilities and `0` warnings
- [x] Targeted XML and TLS nextest suites pass (`0` failed, `0` skipped)
- [x] Owned Rust files pass `rustfmt --edition 2024 --check` and stay strictly `< 1000` lines

## Progress Log

### Session: 2026-12-03
- **Status**: Implementation verified; formal reviews remain pending.
- Upgraded quick-xml to 0.41.0 and pin-project-lite to 0.2.19; replaced rustls-pemfile with rustls-pki-types and removed unused dependencies.
- Locked workspace check, clean dependency audit, rustfmt, and XML/TLS suites passed (17, 8, and 4 tests respectively; no failures or skips). The server suite required building the client binary in the prescribed external target directory.
- Final logs: `tmp/full-spec-impl-lean-audit-20261203-1/audit-plan-0-deps-foundation/verification/`. Formal review and workflow finalization remain downstream.
