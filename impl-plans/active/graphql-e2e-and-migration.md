# End-to-End GraphQL, Split CLI, and Migration Verification Plan

**Status**: Ready
**Plan ID**: `graphql-e2e-and-migration`
**Design Reference**: `design-docs/specs/design-graphql.md#7-binary-split-rename-and-migration-plan`, `#8-verification-strategy`
**Created**: 2026-12-10
**Last Updated**: 2026-12-10

---

## Design Document Reference

**Source**: `design-docs/specs/design-graphql.md` (Sections 7 & 8) and `design-docs/specs/command.md`.

### Intent & Context

Complete the remaining cross-binary migration touchpoints after Wave 2 introduces `soko` and `soko-reader` (replacing the retired `soko-client` binary): update the four cross-binary E2E test suites in `crates/soko-server/tests/` from `.with_file_name("soko-client")` to `.with_file_name("soko")`, update `README.md` and `console/src/components/AccessKeys.tsx` to document `soko-server`, `soko`, `soko-reader`, and `/graphql`, add a comprehensive end-to-end integration test suite (`crates/soko-server/tests/e2e_graphql_and_cli_split.rs`) exercising live `soko-server` + `soko` + `soko-reader` binaries and asserting workspace executable targets via `cargo metadata`, and run full workspace verification.

### Non-Goals

- Do NOT modify core/server/client library implementation code unless a genuine integration defect surfaces (report as blocker if out of scope).
- Do NOT modify `Cargo.toml`, `Cargo.lock`, or `design-docs/`.
- Do NOT push any commits to remote (`gitPush: false`).

---

## Target Files & Deliverables

### 1. Cross-Binary Server E2E Test Migration (`.with_file_name("soko-client")` -> `.with_file_name("soko")`)

Update client binary lookup helper from `"soko-client"` to `"soko"` in:
- `crates/soko-server/tests/audit_e2e_final.rs`
- `crates/soko-server/tests/e2e_cli.rs`
- `crates/soko-server/tests/e2e_phase2_tls_h2.rs`
- `crates/soko-server/tests/e2e_phase3.rs`

### 2. New Live E2E Test Suite: `crates/soko-server/tests/e2e_graphql_and_cli_split.rs`

Spawns a live `soko-server` instance (with both static keys and SQLite `soko-auth` dynamic keys — full read+write+admin key, read+list read-only key, and bucket-scoped key) and invokes the real compiled `soko` and `soko-reader` binaries (`Path::new(env!("CARGO_BIN_EXE_soko-server")).with_file_name("soko")` and `.with_file_name("soko-reader")`):

- **Full `soko` read+write S3 & GraphQL CLI E2E**:
  - `soko gql create-bucket`, `soko gql buckets --json`, `soko gql bucket`, `soko gql put --data` (UTF-8), `soko gql put --file` (binary/escape-heavy BASE64), `soko gql put --data ... --encoding base64` (lossless escape-heavy text), `soko gql head --json`, `soko gql get` (UTF-8 & BASE64 + `--offset`/`--length` + `--output`), `soko gql ls --json`, `soko gql query` with `--variables`, `soko gql mutate` with `--variables`, `soko gql delete`, `soko gql delete-bucket`.
  - Cross-protocol interoperability: object written via `soko gql put` with custom `--content-type` and `--meta` read via `soko-reader head` and `soko-reader cat` (S3) and vice versa (`soko put` read via `soko-reader gql head` / `soko-reader gql get`).
- **Strict `soko-reader` read-only CLI E2E**:
  - With full read+write credentials in env, `soko-reader` succeeds on S3 reads (`get`, `cat`, `head`, `ls`, `presign --method GET`, `presign --method HEAD`, `bench-read`) and GraphQL reads (`gql buckets`, `gql bucket`, `gql ls`, `gql head`, `gql get`, `gql query`).
  - Even WITH full admin credentials in env, `soko-reader` rejects `put`, `rm`, `mb`, `rb`, `presign --method PUT`, `presign --method DELETE`, `gql create-bucket`, `gql delete-bucket`, `gql put`, `gql delete`, `gql mutate`, and `gql query` with raw/comment-obfuscated/multi-operation mutation documents with exit code `2` AND verifies the server bucket/object state is untouched.
- **Server-side defense-in-depth E2E**:
  - Using `soko` CLI with a read-only (`read,list`) dynamic key from `soko-auth` SQLite DB: `soko gql buckets`/`gql head`/`gql get` succeed, while `soko gql create-bucket`/`gql put`/`gql delete`/`gql mutate` exit code `3` (`FORBIDDEN`) and mutate nothing.
  - Using `soko` CLI with a bucket-scoped key (`buckets = ["alpha"]`): operations on `alpha` succeed, operations on `beta` exit code `3` (`FORBIDDEN`).
- **TLS + HTTPS E2E**:
  - `soko` and `soko-reader` executing GraphQL queries/mutations over `https://` with `--ca-cert`.

### 3. Documentation & Console Snippet Updates

- `README.md`: Update workspace tree, feature summary, quickstart examples (`cargo run --bin soko-server`, `cargo run --bin soko`, `cargo run --bin soko-reader`, GraphQL `/graphql` usage, exit codes) to match the renamed server and split client binaries.
- `console/src/components/AccessKeys.tsx`: Update the CLI example snippet on line 92 from `soko-client --endpoint ...` to `soko --endpoint ...` (or show `soko` / `soko-reader`).

---

## Key Pitfalls & What NOT To Do

1. **Build workspace binaries before running cross-binary `soko-server` tests**: Cargo does not automatically compile `soko-client`'s binaries when running `cargo test -p soko-server --test ...` alone. Always run `cargo build --workspace --bins --locked` before running targeted `-p soko-server` cross-binary tests (or run `cargo test --workspace --locked` which builds all binaries).
2. **Verify exact workspace binary targets**: Run `cargo metadata --no-deps --format-version 1` and verify workspace `bin` target names are strictly `["soko", "soko-reader", "soko-server"]` (confirming retired `soko-client` binary is absent while library crate `soko-client` remains present).
3. **Keep `e2e_graphql_and_cli_split.rs` strictly `< 1000` lines**.

---

## Module Status

| Module | File Path | Status | Tests |
|--------|-----------|--------|-------|
| Cross-bin tests | `crates/soko-server/tests/{audit_e2e_final,e2e_cli,e2e_phase2_tls_h2,e2e_phase3}.rs` | NOT_STARTED | all 4 suites |
| GraphQL/CLI E2E | `crates/soko-server/tests/e2e_graphql_and_cli_split.rs` | NOT_STARTED | `e2e_graphql_and_cli_split.rs` |
| README | `README.md` | NOT_STARTED | stale-ref scan |
| Console snippet | `console/src/components/AccessKeys.tsx` | NOT_STARTED | stale-ref scan |

## Dependencies

| Plan | Depends On | Status |
|------|------------|--------|
| `graphql-e2e-and-migration` | `server-rename-and-config`, `graphql-server-endpoint`, `graphql-client-sdk-cli` | BLOCKED |

## Verification & Completion Criteria

Run in foreground:
1. `CARGO_TERM_QUIET=true mise exec -- cargo metadata --no-deps --format-version 1 | python3 -c 'import json,sys; d=json.load(sys.stdin); bins=sorted(t["name"] for p in d["packages"] for t in p["targets"] if "bin" in t["kind"]); print(bins); assert bins == ["soko", "soko-reader", "soko-server"]'` (exit 0, prints `['soko', 'soko-reader', 'soko-server']`).
2. `CARGO_TERM_QUIET=true mise exec -- cargo build --workspace --bins --locked` (exit 0).
3. `CARGO_TERM_QUIET=true mise exec -- cargo test -p soko-server --test audit_e2e_final --test e2e_cli --test e2e_phase2_tls_h2 --test e2e_phase3 --test e2e_graphql_and_cli_split --locked` (exit 0, all E2E suites pass).
4. `CARGO_TERM_QUIET=true mise exec -- cargo test --workspace --locked` (exit 0, full workspace test suite passes).
5. `CARGO_TERM_QUIET=true mise exec -- cargo clippy --workspace --all-targets --locked -- -D warnings` (exit 0).
6. `rg -n 'CARGO_BIN_EXE_soko"' crates/soko-server/` (exit 1 — zero stale server `CARGO_BIN_EXE_soko` references remain).
7. `rg -n 'CARGO_BIN_EXE_soko-client|with_file_name\("soko-client"\)|--bin soko-client|soko-client --endpoint|--bin soko -- (serve|bucket|key|user|compact|gc|verify)|--bin soko"' crates/ mise.toml README.md console/` (exit 1 — zero retired `soko-client` binary or stale server `--bin soko` invocations remain).

Checklist:
- [ ] All 4 cross-binary E2E test files migrated to `soko` binary and passing
- [ ] `e2e_graphql_and_cli_split.rs` covers `soko` R/W, `soko-reader` strict RO, SQLite `soko-auth` defense in depth, and HTTPS GraphQL
- [ ] `README.md` and `console/src/components/AccessKeys.tsx` updated
- [ ] `cargo metadata` confirms exact binaries `["soko", "soko-reader", "soko-server"]`
- [ ] Full workspace test & clippy suite passes with `--locked`; progress log updated

## Progress Log

### Session: 2026-12-10
**Tasks Completed**: Plan authored.
**Tasks In Progress**: Waiting on Wave 2 (`graphql-server-endpoint`, `graphql-client-sdk-cli`).
**Blockers**: None.

## Related Plans

- **Depends On**: `impl-plans/active/server-rename-and-config.md`, `impl-plans/active/graphql-server-endpoint.md`, `impl-plans/active/graphql-client-sdk-cli.md`
