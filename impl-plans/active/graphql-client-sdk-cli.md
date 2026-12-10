# Client GraphQL SDK & Split CLI (`soko` / `soko-reader`) Implementation Plan

**Status**: In Progress
**Plan ID**: `graphql-client-sdk-cli`
**Design Reference**: `design-docs/specs/design-graphql.md#6-client-sdk-graphql-apis-cratessoko-client`, `#7-binary-split-rename-and-migration-plan`, `design-docs/specs/command.md#soko-reader-read-only-client-cli`, `design-docs/specs/design-soko-client.md#layer-2-soko-client-async-sdk`
**Created**: 2026-12-10
**Last Updated**: 2026-12-10

---

## Design Document Reference

**Source**: `design-docs/specs/design-graphql.md` (Sections 5, 6, 7, 8), `design-docs/specs/command.md` (`soko-reader` & `soko`), and `design-docs/specs/design-soko-client.md`.

### Intent & Context

Add typed and raw GraphQL client APIs to the `soko-client` library (`crates/soko-client`), extend `ReadOnlyClient` with compile-time read-only GraphQL and S3 listing/benchmark methods, split the client CLI into two binaries — `soko-reader` (strictly read-only for restricted containers) and `soko` (full read+write) — retiring the legacy `soko-client` binary target while keeping library crate `soko-client`, split `crates/soko-client/src/cli.rs` into modular `src/cli/*` submodules (`< 1000` lines each), and migrate `crates/soko-client/tests/*.rs` to `CARGO_BIN_EXE_soko` plus new `CARGO_BIN_EXE_soko-reader` and GraphQL SDK tests.

### Non-Goals

- Do NOT modify `crates/soko-server/`, `crates/soko-s3-core/`, `Cargo.lock`, `mise.toml`, `README.md`, or `console/`.
- Do NOT change `SokoClientBuilder::read_only()`'s existing `can_read: true, can_list: false` bitmask (add `read_and_list()` instead for `soko-reader` so existing SDK tests remain backward-compatible).

---

## Target Files & Contract Signatures

### 1. `crates/soko-client/Cargo.toml`

Replace `[[bin]] name = "soko-client"` with two binary targets (preserving `[lib] name = "soko_client"`):

```toml
[[bin]]
name = "soko"
path = "src/bin/soko.rs"

[[bin]]
name = "soko-reader"
path = "src/bin/soko_reader.rs"
```

### 2. `crates/soko-client/src/transport.rs`

Add GraphQL error variant to `ClientError`:

```rust
#[error("GraphQL error (status {status}): {}", errors.first().map(|e| e.message.as_str()).unwrap_or("unknown"))]
GraphQl { status: u16, errors: Vec<crate::graphql::GraphQlError> },
```

### 3. `crates/soko-client/src/graphql.rs`

Typed and raw GraphQL models and methods (using `u64` / `Option<u64>` for all `UInt64` fields and arguments):

```rust
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "SCREAMING_SNAKE_CASE")]
pub enum ContentEncoding { #[default] Utf8, Base64 }

#[derive(Debug, Clone, serde::Serialize)]
pub struct GraphQlRequest {
    pub query: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub variables: Option<serde_json::Value>,
    #[serde(rename = "operationName", skip_serializing_if = "Option::is_none")]
    pub operation_name: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct GraphQlError {
    pub message: String,
    #[serde(default)]
    pub path: Vec<serde_json::Value>,
    #[serde(default)]
    pub extensions: Option<serde_json::Value>,
}
impl GraphQlError { #[must_use] pub fn code(&self) -> Option<&str>; }

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct GraphQlResponse<T = serde_json::Value> {
    pub data: Option<T>,
    #[serde(default)]
    pub errors: Vec<GraphQlError>,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Deserialize, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GqlBucket { pub name: String, pub kind: String, pub read_only: bool, pub public_read: bool, pub created_at: String }
#[derive(Debug, Clone, PartialEq, Eq, serde::Deserialize, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GqlUserMetaEntry { pub key: String, pub value: String }
#[derive(Debug, Clone, PartialEq, Eq, serde::Deserialize, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GqlObjectSummary { pub key: String, pub size: u64, pub etag: String, pub last_modified: String }
#[derive(Debug, Clone, PartialEq, Eq, serde::Deserialize, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GqlObjectList {
    pub bucket: String, pub prefix: Option<String>, pub delimiter: Option<String>,
    pub max_keys: u32, pub is_truncated: bool, pub next_continuation_token: Option<String>,
    pub objects: Vec<GqlObjectSummary>, pub common_prefixes: Vec<String>,
}
#[derive(Debug, Clone, PartialEq, Eq, serde::Deserialize, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GqlObjectMeta {
    pub bucket: String, pub key: String, pub size: u64, pub etag: String,
    pub last_modified: String, pub content_type: String, pub user_meta: Vec<GqlUserMetaEntry>,
}
#[derive(Debug, Clone, PartialEq, Eq, serde::Deserialize, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GqlObjectData {
    pub bucket: String, pub key: String, pub size: u64, pub etag: String,
    pub last_modified: String, pub content_type: String, pub user_meta: Vec<GqlUserMetaEntry>,
    pub encoding: ContentEncoding, pub byte_length: u64, pub content: String,
}
#[derive(Debug, Clone, Default)]
pub struct GqlListObjectsInput {
    pub prefix: Option<String>, pub delimiter: Option<String>, pub max_keys: Option<u32>,
    pub continuation_token: Option<String>, pub start_after: Option<String>,
}
#[derive(Debug, Clone, Default)]
pub struct GqlGetObjectInput {
    pub encoding: ContentEncoding, pub offset: Option<u64>, pub length: Option<u64>,
}
#[derive(Debug, Clone)]
pub struct GqlPutObjectInput {
    pub content: bytes::Bytes, pub encoding: ContentEncoding,
    pub content_type: Option<String>, pub user_meta: Vec<GqlUserMetaEntry>,
}
```

### 4. `crates/soko-client/src/client.rs` & `crates/soko-client/src/lib.rs`

- Add `SokoClientBuilder::read_and_list(mut self) -> Self` (`can_read: true, can_list: true`, write/delete/admin `false`).
- On `SokoClient`: implement `graphql_query`, `graphql_mutate`, `graphql_execute`, `graphql_list_buckets`, `graphql_bucket`, `graphql_list_objects`, `graphql_head_object`, `graphql_get_object`, `graphql_create_bucket`, `graphql_delete_bucket`, `graphql_put_object`, `graphql_delete_object`.
- On `ReadOnlyClient`: expose ONLY non-mutating methods — add `list_buckets`, `list_objects_v2`, `list_objects_v2_page`, `presign_head`, `run_bench_read`, `graphql_query`, `graphql_list_buckets`, `graphql_bucket`, `graphql_list_objects`, `graphql_head_object`, `graphql_get_object`. NEVER expose `graphql_mutate`, `graphql_execute`, or any write method on `ReadOnlyClient`.
- Re-export `graphql` module and public GraphQL types from `crates/soko-client/src/lib.rs`.

### 5. Split CLI Modules (`crates/soko-client/src/cli/*`) & Binaries (`src/bin/*`)

Delete legacy `crates/soko-client/src/cli.rs` and `crates/soko-client/src/main.rs` and create:
- `crates/soko-client/src/cli/mod.rs`: exports `run_cli` (read+write `soko`) and `run_reader_cli` (strictly read-only `soko-reader`).
- `crates/soko-client/src/cli/common.rs`: shared global flags (`GlobalArgs`), URI/range/input-file (`@path` and `-` stdin) loaders, exit-code mapping (`status_code` handling `ClientError::GraphQl` codes: `FORBIDDEN`/`UNAUTHENTICATED` -> `3`, `NOT_FOUND` -> `4`, `RANGE_NOT_SATISFIABLE`/`PRECONDITION_FAILED` -> `5`, `BAD_USER_INPUT`/`SYNTAX_ERROR`/`VALIDATION_ERROR` -> `2`, `CONFLICT`/`PAYLOAD_TOO_LARGE`/`INTERNAL_ERROR` -> `1`), and shared S3 read execution helpers (`get`, `cat`, `head`, `ls`, `bench-read`).
- `crates/soko-client/src/cli/graphql.rs`: `GqlReadCommand` (`buckets`, `bucket`, `ls`, `head`, `get`, `query`) and `GqlRwCommand` (all read commands + `create-bucket`, `delete-bucket`, `put`, `delete`, `mutate`), plus GraphQL formatting and lossless `--encoding` handling for `gql put`.
- `crates/soko-client/src/cli/reader.rs`: `ReaderArgs` (`#[command(name = "soko-reader")]`) and `ReaderCommand` (strictly `Get`, `Cat`, `Head`, `Ls`, `Presign { method: ["GET", "HEAD"] }`, `BenchRead`, `Gql(GqlReadCommand)` with alias `graphql`). Always builds `ReadOnlyClient` via `SokoClientBuilder::read_and_list()`.
- `crates/soko-client/src/cli/rw.rs`: `RwArgs` (`#[command(name = "soko")]`) and `RwCommand` (all `ReaderCommand` ops + `Put`, `Rm`, `Mb`, `Rb`, `Presign { method: ["GET", "PUT", "HEAD", "DELETE"] }`, `Gql(GqlRwCommand)` with alias `graphql`).
- `crates/soko-client/src/bin/soko.rs`: initializes `tracing_subscriber` to `stderr`, calls `soko_client::cli::run_cli(std::env::args_os()).await`.
- `crates/soko-client/src/bin/soko_reader.rs`: initializes `tracing_subscriber` to `stderr`, calls `soko_client::cli::run_reader_cli(std::env::args_os()).await`.

### 6. Client Test Migration & New Tests

- Update `env!("CARGO_BIN_EXE_soko-client")` -> `env!("CARGO_BIN_EXE_soko")` in:
  - `crates/soko-client/tests/audit_client_regressions.rs`
  - `crates/soko-client/tests/bench_read_profiles.rs`
  - `crates/soko-client/tests/client_cli.rs`
  - `crates/soko-client/tests/tls_http2.rs`
- Add `crates/soko-client/tests/graphql_sdk_and_reader_cli.rs` testing mock-transport GraphQL SDK calls, `ReadOnlyClient` guardrails, and `CARGO_BIN_EXE_soko-reader` + `CARGO_BIN_EXE_soko` CLI surface/read-only rejection!

---

## Repository Conventions to Imitate

- `crates/soko-client/src/client.rs:SokoClient::request` and `SokoClient::presign_url`: SigV4 signing (`sigv4::sign_request`), `AsyncTransport::send`, retry classification, response body draining.
- `crates/soko-client/tests/sdk_mock_transport.rs:read_only_denies_mutations_without_transport`: asserting `mock.calls.lock().unwrap().is_empty()` when local guardrails reject an operation.

---

## Key Pitfalls & What NOT To Do

1. **Zero network traffic on `soko-reader` rejection**: Both `ReadOnlyClient::graphql_query` and `SokoClient::graphql_query` MUST call `soko_s3_core::graphql::validate_read_only_document(query, operation_name)` BEFORE building/signing any HTTP request; `graphql_mutate` MUST call `validate_mutation_document` and check `(self.caps.can_write || self.caps.can_delete || self.caps.can_admin)` BEFORE network I/O.
2. **Mutation retry safety**: Query requests may retry transient `5xx`/transport errors within `max_retries`; Mutation requests MUST execute **at-most-once** (never retry after sending bytes).
3. **SigV4 signing of `POST /graphql`**: Sign `<endpoint_base>/graphql` (preserving scheme, authority, and any base path without double-slash) using `PayloadHashMode::ExactSha256(sha256_hex(&body_bytes))` and `content-type: application/json` when credentials are present; omit SigV4 headers when anonymous.
4. **Built-in `UInt64` variables**: Built-in `graphql_get_object` query MUST declare `$offset: UInt64, $length: UInt64` (NOT `Int`!) matching the server SDL.
5. **Exact `--encoding` behavior on `soko gql put`**:
   - `--file <path>` (or `-` stdin): when `--encoding` is omitted, defaults to `ContentEncoding::Base64`; when `--encoding utf8` is explicit, validates UTF-8 upfront (`exit 2` on invalid UTF-8) and sends wire `UTF8`.
   - `--data <text>`: when `--encoding` is omitted, defaults to `ContentEncoding::Utf8`; when `--encoding base64` is explicit, base64-encodes the UTF-8 text bytes losslessly and sends wire `BASE64`.
6. **Non-existent resource exit code `4`**: `gql bucket`, `gql head`, and `gql get` exit `4` when GraphQL returns `None` (`null`).
7. **Keep every Rust file strictly `< 1000` lines**.

---

## Test Cases (`crates/soko-client/tests/graphql_sdk_and_reader_cli.rs`)

- Mock-transport SDK tests:
  - `SokoClient::graphql_list_buckets`, `graphql_bucket`, `graphql_list_objects`, `graphql_head_object`, `graphql_get_object` (verifying `$offset: UInt64` / `$length: UInt64` variables and `> 2 GiB` `u64` sizes), `graphql_create_bucket`, `graphql_delete_bucket`, `graphql_put_object` (`UTF8` & `BASE64`), `graphql_delete_object` -> verify `POST /graphql`, `x-amz-content-sha256`, and typed results.
  - `ReadOnlyClient::graphql_query` & `SokoClient::graphql_query` with `# query\nmutation { deleteBucket(name: "x") }`, multi-operation query+mutation with `operation_name = Some("Q")`, and subscription -> `Err(ClientError::InvalidInput(_))` with **0 mock transport calls**.
  - Mutation on `500` -> executes exactly **1** transport call (no duplicate retry); Query on transient `503` then `200` -> retries and succeeds.
  - Client with `read_and_list()` calling `graphql_mutate` / `graphql_put_object` -> `Err(ClientError::CapabilityDenied(_))` with **0 transport calls**.
- Binary CLI tests (`CARGO_BIN_EXE_soko-reader` and `CARGO_BIN_EXE_soko`):
  - `soko-reader` invoking `put`, `rm`, `mb`, `rb`, `presign s3://b/k --method PUT`, `presign s3://b/k --method DELETE`, `gql create-bucket b`, `gql delete-bucket b`, `gql put s3://b/k --data hi`, `gql delete s3://b/k`, `gql mutate "mutation { deleteBucket(name: \"b\") }"` -> all exit code `2` before network I/O.
  - `soko-reader gql query` against an unreachable/counting local mock listener with raw mutation, comment-obfuscated mutation, and multi-operation query+mutation -> exit code `2` and **0 HTTP requests received**.
  - `soko-reader --help` lists only read subcommands; `soko --help` lists read+write subcommands.

---

## Module Status

| Module | File Path | Status | Tests |
|--------|-----------|--------|-------|
| Manifest | `crates/soko-client/Cargo.toml` | IMPLEMENTED | all client tests |
| GraphQL error | `crates/soko-client/src/transport.rs` | IMPLEMENTED | `graphql_sdk_and_reader_cli.rs` |
| GraphQL SDK | `crates/soko-client/src/graphql.rs` | IMPLEMENTED | `graphql_sdk_and_reader_cli.rs` |
| Client facade | `crates/soko-client/src/client.rs`, `src/lib.rs` | IMPLEMENTED | `graphql_sdk_and_reader_cli.rs` |
| Split CLI | `crates/soko-client/src/cli/{mod,common,reader,rw,graphql}.rs` | IMPLEMENTED | `client_cli.rs`, `graphql_sdk_and_reader_cli.rs` |
| Binaries | `crates/soko-client/src/bin/{soko,soko_reader}.rs` | IMPLEMENTED | `client_cli.rs`, `graphql_sdk_and_reader_cli.rs` |
| Legacy removal | delete `src/cli.rs`, `src/main.rs` | IMPLEMENTED | `cargo check` |

## Dependencies

| Plan | Depends On | Status |
|------|------------|--------|
| `graphql-client-sdk-cli` | `graphql-core-parser`, `server-rename-and-config` | ACCEPTED |

## Verification & Completion Criteria

Run in foreground:
1. `CARGO_TERM_QUIET=true mise exec -- cargo test -p soko-client --locked` (exit 0, all existing + new client tests pass).
2. `CARGO_TERM_QUIET=true mise exec -- cargo clippy -p soko-client --all-targets --locked -- -D warnings` (exit 0).
3. `wc -l crates/soko-client/src/graphql.rs crates/soko-client/src/cli/*.rs crates/soko-client/src/bin/*.rs crates/soko-client/tests/graphql_sdk_and_reader_cli.rs` (every file `< 1000` lines).

Checklist:
- [x] `crates/soko-client` exposes `soko` and `soko-reader` binaries and removes legacy `soko-client` binary
- [x] `SokoClient` & `ReadOnlyClient` GraphQL APIs implemented with zero-network read-only guard and at-most-once mutations
- [x] `soko-reader` strictly forbids all write subcommands, `PUT`/`DELETE` presign, and raw GraphQL mutations
- [x] All `soko-client` tests and clippy pass with `--locked`; progress log updated

## Progress Log

### Session: 2026-12-10
**Tasks Completed**: Plan authored.
**Tasks In Progress**: Waiting on Wave 1 (`graphql-core-parser`, `server-rename-and-config`).
**Blockers**: None.

### Session: 2026-12-10 — implementation
**Tasks Completed**: Implemented GraphQL SDK, signed transport, query guardrails and mutation retry restrictions; split client binaries and strict reader command grammar; migrated client tests and added GraphQL integration coverage.
**Verification**: Final-source `cargo test -p soko-client --locked` passed 69 tests (`tmp/graphql-rw-and-cli-split-20261210-1/graphql-client-sdk-cli/postmodify-test-4.log`); `cargo clippy -p soko-client --all-targets --locked -- -D warnings` passed (`postmodify-clippy-2.log`); source and test line counts passed (`postmodify-wc-1.log`, largest file `audit_client_regressions.rs`: 999 lines).
**Next**: Record final verification and hand off for formal review and downstream integration.


### Session: 2026-12-10 — review corrections
**Tasks Completed**: GQL-CLI-001 maps malformed BASE64 response content to a runtime error; GQL-SDK-002 selects the requested operation for `graphql_execute` while preserving the strict read-only query guard and at-most-once mutation dispatch. Added targeted regressions.
**Verification**: Both new regressions reproduced the reported failures before correction (`revision-negative-cli.log`, `revision-negative-sdk.log`, exit 101). Final-source full client tests passed 71 tests (`postmodify-test-5.log`), the focused GraphQL suite passed 8 tests (`postmodify-focused-1.log`), clippy passed (`postmodify-clippy-3.log`), and line counts passed (`postmodify-wc-2.log`). Independent review remains pending.

## Related Plans

- **Depends On (Wave 1)**: `impl-plans/active/graphql-core-parser.md`, `impl-plans/active/server-rename-and-config.md`
- **Parallel (Wave 2)**: `impl-plans/active/graphql-server-endpoint.md`
- **Next (Wave 3)**: `impl-plans/active/graphql-e2e-and-migration.md`
