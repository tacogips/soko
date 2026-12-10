# Server Binary Rename & GraphQL Config Implementation Plan

**Status**: In Progress
**Plan ID**: `server-rename-and-config`
**Design Reference**: `design-docs/specs/design-graphql.md#2-http-endpoint-routing-and-bounds-soko-server`, `design-docs/specs/design-graphql.md#7-binary-split-rename-and-migration-plan`, `design-docs/specs/command.md#soko-server-server-cli`
**Created**: 2026-12-10
**Last Updated**: 2026-12-10

---

## Design Document Reference

**Source**: `design-docs/specs/design-graphql.md` (Sections 2, 7, 8) and `design-docs/specs/command.md` (`soko-server` CLI & TOML config).

### Intent & Context

Rename the server executable target in `crates/soko-server` from `soko` to `soko-server` (unblocking Wave 2's `crates/soko-client` binary split from colliding on binary name `soko`), add the `graphql_max_object_bytes` / `--graphql-max-object-bytes` server configuration knob with bounds validation (`1..=16_777_216`, default `4_194_304`), update `mise.toml`, and update all `env!("CARGO_BIN_EXE_soko")` references in `crates/soko-server/tests/*.rs` to `env!("CARGO_BIN_EXE_soko-server")` so `soko-server` compiles and passes its tests cleanly at Wave 1.

### Non-Goals

- Do NOT implement `/graphql` HTTP routing or GraphQL execution (owned by Wave 2 `graphql-server-endpoint`).
- Do NOT touch `crates/soko-client/`, `README.md`, `console/`, or `.with_file_name("soko-client")` calls in cross-binary server tests (owned by Wave 2 `graphql-client-sdk-cli` and Wave 3 `graphql-e2e-and-migration`).
- Do NOT modify `Cargo.lock` or root `Cargo.toml`.

---

## Target Files & Contract Signatures

### 1. `crates/soko-server/Cargo.toml`

Change `[[bin]]` entry from `name = "soko"` to `name = "soko-server"` (keep `path = "src/main.rs"` and `[lib] name = "soko_server"` unchanged).

### 2. `crates/soko-server/src/config.rs`

Add GraphQL inline object payload limit constant, field, TOML key, helper, and validation:

```rust
pub const DEFAULT_GRAPHQL_MAX_OBJECT_BYTES: u64 = 4 * 1024 * 1024; // 4 MiB
pub const MAX_GRAPHQL_MAX_OBJECT_BYTES: u64 = 16 * 1024 * 1024;    // 16 MiB
pub const MAX_GRAPHQL_HTTP_BODY_CAP_BYTES: usize = 24 * 1024 * 1024; // 24 MiB

// On ServerConfig:
pub graphql_max_object_bytes: u64, // Default: DEFAULT_GRAPHQL_MAX_OBJECT_BYTES

impl ServerConfig {
    /// Derived finite HTTP POST body cap: max(1 MiB, ceil(max_object_bytes / 3) * 4 + 512 KiB), capped at 24 MiB.
    #[must_use]
    pub fn graphql_max_http_body_bytes(&self) -> usize;

    /// Derived operation-wide encoded response budget: max(2 MiB, max_object_bytes * 2 + 1 MiB), capped at 33 MiB.
    #[must_use]
    pub fn graphql_max_response_bytes(&self) -> usize;
}
```

- Add `graphql_max_object_bytes: Option<u64>` to `FileConfig` (`#[serde(default, deny_unknown_fields)]`).
- In `ServerConfig::validate(&self)`: reject `graphql_max_object_bytes == 0 || graphql_max_object_bytes > MAX_GRAPHQL_MAX_OBJECT_BYTES` with an explicit error (mapped to exit code `2` by `cli.rs`).

### 3. `crates/soko-server/src/cli.rs`

- Update `#[command(name = "soko")]` to `#[command(name = "soko-server")]`.
- Add `--graphql-max-object-bytes <bytes>` (`Option<u64>`) to `ServeArgs` and wire CLI > TOML > default precedence onto `ServerConfig.graphql_max_object_bytes` before calling `config.validate()` (exiting `2` on invalid bounds).

### 4. `mise.toml`

- Update `[tasks.run]` from `run = "cargo run --bin soko"` to `run = "cargo run --bin soko-server"`.

### 5. Server Integration Tests (`CARGO_BIN_EXE_soko` -> `CARGO_BIN_EXE_soko-server`)

Update ONLY `env!("CARGO_BIN_EXE_soko")` -> `env!("CARGO_BIN_EXE_soko-server")` in:
- `crates/soko-server/tests/audit_e2e_final.rs` (preserve `.with_file_name("soko-client")` for Wave 3)
- `crates/soko-server/tests/audit_server_hardening.rs`
- `crates/soko-server/tests/e2e_adapters_and_auth.rs`
- `crates/soko-server/tests/e2e_cli.rs` (preserve `.with_file_name("soko-client")` for Wave 3)
- `crates/soko-server/tests/e2e_phase2_sendfile_packed.rs`
- `crates/soko-server/tests/e2e_phase2_tls_h2.rs` (preserve `.with_file_name("soko-client")` for Wave 3)
- `crates/soko-server/tests/e2e_phase3.rs` (preserve `.with_file_name("soko-client")` for Wave 3)
- `crates/soko-server/tests/phase3_config_cli.rs`
- `crates/soko-server/tests/server_cli.rs` (also add `--graphql-max-object-bytes` bounds tests: `0` -> exit `2`, `16777217` -> exit `2`)

---

## Repository Conventions to Imitate

- `crates/soko-server/src/config.rs:ServerConfig::validate` and `tests::rejects_unsupported_or_invalid_configuration` for TOML parsing & validation.
- `crates/soko-server/src/cli.rs:ServeArgs` and `crates/soko-server/tests/phase3_config_cli.rs` for CLI flag precedence and exit code `2` validation.

---

## Key Pitfalls & What NOT To Do

1. **Exact arithmetic for derived limits**:
   - `graphql_max_http_body_bytes()`: `((self.graphql_max_object_bytes.div_ceil(3) * 4) + 512 * 1024).max(1024 * 1024).min(24 * 1024 * 1024) as usize` -> at `4_194_304` MUST equal `6_116_696` bytes; at `16_777_216` equals `22_893_912` bytes.
   - `graphql_max_response_bytes()`: `((self.graphql_max_object_bytes * 2) + 1024 * 1024).max(2 * 1024 * 1024).min(33 * 1024 * 1024) as usize` -> at `4_194_304` MUST equal `9_437_184` bytes (`9 MiB`); at `16_777_216` equals `34_603_008` bytes (`33 MiB`).
2. **Do NOT replace `.with_file_name("soko-client")` yet**: In Wave 1, `crates/soko-client` still produces `soko-client`. Leave `.with_file_name("soko-client")` intact so cross-binary tests remain valid until Wave 3.
3. **Preserve `FileConfig`'s `deny_unknown_fields`**: Adding `graphql_max_object_bytes` to `FileConfig` ensures TOML files with that key parse cleanly while unknown keys remain rejected.
4. **Keep every modified file under `1000` lines**.

---

## Test Cases

- Unit tests in `crates/soko-server/src/config.rs`:
  - `ServerConfig::default().graphql_max_object_bytes == 4_194_304`, `graphql_max_http_body_bytes() == 6_116_696`, `graphql_max_response_bytes() == 9_437_184`.
  - TOML `graphql_max_object_bytes = 1` and `16777216` -> `validate().is_ok()`.
  - TOML `graphql_max_object_bytes = 0` and `16777217` -> `validate().is_err()`.
- CLI tests in `crates/soko-server/tests/server_cli.rs`:
  - `soko-server --help` displays binary name `soko-server`.
  - `soko-server serve --graphql-max-object-bytes 0` -> exit code `2`.
  - `soko-server serve --graphql-max-object-bytes 16777217` -> exit code `2`.

---

## Module Status

| Module | File Path | Status | Tests |
|--------|-----------|--------|-------|
| Server manifest | `crates/soko-server/Cargo.toml` | IMPLEMENTED | `server_cli.rs` |
| Server config | `crates/soko-server/src/config.rs` | IMPLEMENTED | unit tests |
| Server CLI | `crates/soko-server/src/cli.rs` | IMPLEMENTED | `server_cli.rs`, `phase3_config_cli.rs` |
| Mise task | `mise.toml` | IMPLEMENTED | manual check |
| Server test bin refs | `crates/soko-server/tests/*.rs` (9 files) | IMPLEMENTED | `cargo check --all-targets` |

## Dependencies

| Plan | Depends On | Status |
|------|------------|--------|
| `server-rename-and-config` | None (Wave 1) | READY |

## Verification & Completion Criteria

Run in foreground:
1. `CARGO_TERM_QUIET=true mise exec -- cargo check -p soko-server --all-targets --locked` (exit 0, confirming all 9 test files compile with `CARGO_BIN_EXE_soko-server`).
2. `CARGO_TERM_QUIET=true mise exec -- cargo test -p soko-server --lib config::tests --locked` (exit 0).
3. `CARGO_TERM_QUIET=true mise exec -- cargo test -p soko-server --test server_cli --test phase3_config_cli --locked` (exit 0).
4. `rg -n 'CARGO_BIN_EXE_soko\"' crates/soko-server/tests` (exit 1 — zero stale `CARGO_BIN_EXE_soko` references remain).

Checklist:
- [x] `crates/soko-server` binary renamed to `soko-server` in `Cargo.toml`, `cli.rs`, and `mise.toml`
- [x] `graphql_max_object_bytes` config, CLI flag, derived byte helpers, and bounds validation implemented
- [x] All 9 `crates/soko-server/tests/*.rs` files updated to `CARGO_BIN_EXE_soko-server`
- [x] Verification commands pass and progress log updated

## Progress Log

### Session: 2026-12-10
**Tasks Completed**: Plan authored.
**Tasks In Progress**: Wave 1 implementation and verification.
**Blockers**: None.

## Related Plans

- **Parallel (Wave 1)**: `impl-plans/active/graphql-core-parser.md`
- **Next (Wave 2)**: `impl-plans/active/graphql-server-endpoint.md`, `impl-plans/active/graphql-client-sdk-cli.md`
- **Final (Wave 3)**: `impl-plans/active/graphql-e2e-and-migration.md`

### Session: 2026-12-10 (implementation)
**Tasks Completed**: Server binary rename, GraphQL configuration and CLI bounds, and server test reference updates. The all-targets Cargo check passed.
**Tasks In Progress**: Formal review and finalization follow in later workflow steps.
**Verification**: All-targets check passed; 4 configuration tests and 13 CLI tests passed; stale server binary references absent. Evidence is under `tmp/graphql-rw-and-cli-split-20261210-1/server-rename-and-config/`.
**Blockers**: None identified.
