# Server GraphQL Endpoint (`POST /graphql`) Implementation Plan

**Status**: In Progress
**Plan ID**: `graphql-server-endpoint`
**Design Reference**: `design-docs/specs/design-graphql.md#2-http-endpoint-routing-and-bounds-soko-server`, `#3-authentication-and-authorization-model-graphql`, `#4-graphql-schema-definition`, `#8-verification-strategy`
**Created**: 2026-12-10
**Last Updated**: 2026-12-10

---

## Design Document Reference

**Source**: `design-docs/specs/design-graphql.md` (Sections 2, 3, 4, 8) and `design-docs/specs/architecture.md` (Item 7).

### Intent & Context

Expose `POST /graphql` on `soko-server`'s primary `--listen` HTTP/HTTPS listener (exact path `/graphql`, no query string, intercepted after `validate_and_normalize_request_host` and before S3 `resolve_route`) supporting Query (`buckets`, `bucket`, `objects`, `headObject`, `object`) and Mutation (`createBucket`, `deleteBucket`, `putObject`, `deleteObject`) operations over both native `StorageEngine` and mounted `MountRegistry` buckets, with SigV4 + anonymous public-read auth, operation-level mutation gating, per-resolver `authorize_server`, cross-bucket derivative provenance enforcement, `scalar UInt64`, pre-publication S3/HTTP metadata validation, and irreversible/pre-allocation `ExecutionBudget` enforcement. Also keep `crates/soko-server/src/server.rs` strictly under `1000` lines by extracting startup helpers into `server_startup.rs`.

### Non-Goals

- Do NOT accept Web GUI `soko_session` cookies on `POST /graphql`.
- Do NOT implement `__schema`/`__type` introspection or GraphQL subscriptions (only `__typename`).
- Do NOT touch `fast_read.rs`, `ops_bucket.rs`, `ops_object*.rs`, `ops_adapter.rs`, or `crates/soko-client/`.

---

## Target Files & Contract Signatures

### 1. `crates/soko-server/src/lib.rs`

Declare `mod graphql;` and `mod server_startup;`.

### 2. `crates/soko-server/src/server_startup.rs` & `crates/soko-server/src/server.rs`

- Move `initialize_auth_and_mounts` and `spawn_compaction_timer` from `server.rs` (currently 996 lines) into `server_startup.rs` so `server.rs` stays well below `1000` lines.
- In `server.rs::process_request`, immediately AFTER `crate::tls::validate_and_normalize_request_host(...)` and BEFORE `resolve_route(...)`:
  - If `request.method() == http::Method::POST && request.uri().path() == "/graphql" && request.uri().query().is_none()`, dispatch directly to `crate::graphql::handle_graphql(request, head, ctx, is_tls).await` returning `Ok(response)` (so `handle_request` stamps `x-amz-request-id` and never wraps JSON errors as S3 XML).

### 3. `crates/soko-server/src/graphql/mod.rs`

HTTP entry point, request/response envelope, Content-Type check, upfront `http_body_util::Limited` body cap (`config.graphql_max_http_body_bytes()`), SigV4 authentication + `PayloadVerifier` body digest verification, and anonymous public-read principal resolution:

```rust
pub(crate) async fn handle_graphql(
    request: http::Request<hyper::body::Incoming>,
    head: soko_s3_core::types::HttpRequestHead,
    ctx: crate::server::ServerContext,
    is_tls: bool,
) -> http::Response<crate::response::ResponseBody>;

#[derive(Clone)]
pub(crate) struct GraphQlPrincipal {
    pub sig_valid: bool,
    pub key: Option<soko_s3_core::types::KeyEntry>,
}

#[derive(Debug, Clone, serde::Serialize)]
pub(crate) struct GraphQlErrorItem {
    pub message: String,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub path: Vec<serde_json::Value>,
    pub extensions: serde_json::Value, // { "code": "..." }
}
```

### 4. `crates/soko-server/src/graphql/budget.rs`

Operation-wide execution and response budget + zero-allocation UTF-8 JSON-escaped byte counter:

```rust
pub(crate) const MAX_GRAPHQL_ROOT_FIELDS: usize = 32;
pub(crate) const MAX_GRAPHQL_COLLECTED_FIELDS: usize = 1_024;
pub(crate) const MAX_GRAPHQL_LIST_ITEMS: usize = 2_000;
pub(crate) const ENVELOPE_AND_ERROR_HEADROOM_BYTES: usize = 65_536;

pub(crate) struct ExecutionBudget {
    max_object_bytes: u64,
    remaining_content_bytes: u64,
    remaining_list_items: usize,
    remaining_response_bytes: usize,
    remaining_error_headroom: usize,
    halted: bool,
}

impl ExecutionBudget {
    pub(crate) fn new(max_object_bytes: u64, max_response_bytes: usize) -> Self;
    /// Validates slice_len <= max_object_bytes, slice_len <= remaining_content_bytes, and
    /// min_encoded_len + field_overhead <= remaining_response_bytes; when admitted, IRREVERSIBLY
    /// debits remaining_content_bytes -= slice_len (never refunded).
    pub(crate) fn admit_raw_read(&mut self, slice_len: u64, min_encoded_len: usize, field_overhead: usize) -> Result<(), &'static str>;
    pub(crate) fn charge_response_bytes(&mut self, bytes: usize) -> Result<(), &'static str>;
    pub(crate) fn charge_list_item(&mut self, serialized_bytes: usize) -> Result<(), &'static str>;
    pub(crate) fn charge_error(&mut self, serialized_bytes: usize) -> bool;
}

/// Zero-allocation O(N) exact JSON string byte length (including surrounding quotes).
pub(crate) fn json_escaped_str_len(text: &str) -> usize;
```

### 5. `crates/soko-server/src/graphql/validate.rs`

Pre-publication S3 identifier, HTTP header metadata, and `UInt64` scalar validation:

```rust
pub(crate) const MAX_CONTENT_TYPE_BYTES: usize = 256;
pub(crate) const MAX_USER_META_ENTRIES: usize = 64;
pub(crate) const MAX_USER_META_BYTES: usize = 2_048;

pub(crate) fn coerce_uint64_value(
    value: &soko_s3_core::graphql::Value,
    variables: &serde_json::Map<String, serde_json::Value>,
    var_defs: &[soko_s3_core::graphql::VariableDefinition],
) -> Result<Option<u64>, GraphQlErrorItem>;
pub(crate) fn validate_content_type(raw: Option<&str>) -> Result<String, GraphQlErrorItem>;
pub(crate) fn validate_user_meta(entries: &[(String, String)]) -> Result<std::collections::BTreeMap<String, String>, GraphQlErrorItem>;
```

### 6. `crates/soko-server/src/graphql/executor.rs`

Field collection (alias resolution, fragment/inline-fragment expansion, `@skip`/`@include` directive evaluation, `MAX_GRAPHQL_ROOT_FIELDS` & `MAX_GRAPHQL_COLLECTED_FIELDS` pre-execution checks, variable type compatibility including strict `UInt64` vs `Int` per GraphQL §5.8.5), operation-level mutation gate, sequential root field dispatch, and selection projection (`__typename` on all 8 object types + `Query`/`Mutation`).

### 7. `crates/soko-server/src/graphql/resolvers.rs`

All 9 resolvers (`buckets`, `bucket`, `objects`, `headObject`, `object`, `createBucket`, `deleteBucket`, `putObject`, `deleteObject`) over both `StorageEngine` and `MountRegistry` + `AuthStore`.

### 8. Integration Test Suites

- `crates/soko-server/tests/graphql_api.rs` — Queries, Mutations, variables, fragments, aliases, `@skip`/`@include`, `__typename`, mounted adapters, `UInt64` `> 2 GiB` sparse-file slice, S3 bucket named `graphql` non-collision, and GraphQL-write-to-S3 `HEAD`/`GET` round-trip.
- `crates/soko-server/tests/graphql_security_bounds.rs` — Auth/capability/bucket-scope (static + SQLite `soko-auth` keys), anti-oracle auth before `null`/`NOT_FOUND`, cross-bucket derivative provenance, structural vs runtime `ExecutionBudget` tests, non-refundable raw debit on `4 MiB` `U+0000` `UTF8`, `256`-byte `contentType` & `userMeta` validation, and `3 MiB` `\n` `UTF8` (`413`) vs `BASE64` (success) boundary tests.

---

## Repository Conventions to Imitate

- `crates/soko-server/src/server.rs:verify_and_lookup_key` and `crates/soko-server/src/payload.rs:PayloadVerifier`: SigV4 + body SHA-256 verification.
- `crates/soko-server/src/ops_object.rs:check_provenance` and `crates/soko-server/src/derivatives_codec.rs:authorize_cross_bucket_provenance`: cross-bucket derivative protection.
- `crates/soko-server/src/ops_bucket.rs:list_buckets` and `list`: native + mounted bucket merging and `list_objects_v2_filtered`.
- `crates/soko-server/src/ops_object_write.rs:put`: packed vs blob routing, `derived_source = None`, and `derivatives.enqueue_if_eligible`.

---

## Key Pitfalls & What NOT To Do

1. **Auth before existence disclosure (anti-oracle)**: For `bucket`, `headObject`, `object`, resolve the live `BucketReadSnapshot` (or mount) first to read `bucket_public` (`false` if missing), then run `authorize_server(...)` BEFORE revealing `null` / `NOT_FOUND`. Never return `404`/`null` to an unauthorized principal.
2. **Invalid `Authorization` header MUST fail closed (`403`)**: Never silently fall back to anonymous when an `Authorization` header (or SigV4 query param) is present and invalid/expired/body-tampered.
3. **Operation-level mutation gate**: Reject ANY `Mutation` operation for anonymous callers or keys where `!can_write && !can_delete && !can_admin` with HTTP `403 FORBIDDEN` before executing any mutation field.
4. **Irreversible raw debit & pre-allocation UTF-8 count**: Debit `remaining_content_bytes` on read admission and NEVER refund on UTF-8/response error. Run `json_escaped_str_len` BEFORE calling `serde_json::Value::String` or `serde_json::to_string` so `4 MiB` of `U+0000` never allocates `24+ MiB`.
5. **Pre-publication validation boundary**: Validate `BucketName::new`, `validate_s3_object_key_literal` (dot-segment rejection), `contentType` (`1..=256` bytes, `HeaderValue::from_str`, `!bytes.any(|b| b < 0x20 || b == 0x7f)`, XML 1.0), and `userMeta` (`<= 64` entries, `<= 2_048` bytes, valid `x-amz-meta-<lower>` header name, no duplicate keys, same header-value check) AFTER `authorize_server` and BEFORE staging/publishing any bytes or SQLite metadata.
6. **Selection-aware `object(...)`**: If the selection set of `object(...)` does NOT select `content` (nor via fragments), do NOT open or read payload bytes from disk (still compute `byteLength` from validated slice bounds!).
7. **Sparse-file `> 2 GiB` test**: For the `$offset: UInt64 = 2147483648` slice test, create a sparse file in a temporary `LocalDirAdapter` mounted bucket (`set_len(2_147_483_648 + 16)` + seek + write 16 bytes) so the test uses ~4 KiB of real disk blocks and finishes in milliseconds.
8. **Keep `server.rs` and every `graphql/*.rs` file strictly `< 1000` lines**.

---

## Test Cases

- `graphql_api.rs`:
  - `createBucket` -> `buckets` -> `bucket(name)` -> `putObject` (`UTF8` & `BASE64` with `contentType` & `userMeta`) -> `headObject` -> `object` (full, sliced `offset`/`length`, metadata-only without selecting `content`) -> `objects` (prefix/delimiter/maxKeys/pagination) -> `deleteObject` (`true` then `false`) -> `deleteBucket` (`true`).
  - Variables, aliases, named fragments, inline fragments, `@skip`/`@include`, `__typename`.
  - Mounted `LocalDirAdapter` bucket (read-write and read-only mount rejection `FORBIDDEN`).
  - Sparse file `> 2 GiB` with `$offset: UInt64 = 2147483648` and `$length: UInt64 = 16` -> exact `size`, `byteLength: 16`, and bytes; `offset = u64::MAX, length = 1` -> `RANGE_NOT_SATISFIABLE`; negative `-1`, fractional `1.5`, string `"123"`, and `$offset: Int` variable -> `BAD_USER_INPUT` / `VALIDATION_ERROR`.
  - S3 bucket literally named `graphql` works via S3 `PUT /graphql`, `GET /graphql`, `POST /graphql?delete` alongside `POST /graphql`.
  - GraphQL `putObject` with exact 256-byte `contentType` + valid `userMeta` round-trips through S3 `HEAD` and `GET` (both `--zero-copy off` Hyper and `--zero-copy auto` `sendfile` paths).
- `graphql_security_bounds.rs`:
  - Anonymous caller on public-read bucket can run `bucket`/`headObject`/`object`, denied (`FORBIDDEN`) on `buckets`, `objects`, and HTTP `403` on any mutation; invalid `Authorization` header fails `403` even on public bucket.
  - Static and `soko-auth` SQLite read-only key (`read,list`): queries succeed, mutations return HTTP `403 FORBIDDEN`.
  - Bucket-scoped key (`buckets = ["alpha"]`): `alpha` allowed, `beta` returns `FORBIDDEN` on both queries and mutations before revealing absence; `buckets` filters out `beta`.
  - Cross-bucket derivative provenance enforced on `headObject`, `object`, and `objects`.
  - 256 root aliases -> HTTP `400 VALIDATION_ERROR` before resolution.
  - Two 3 MiB slices (`<= 32` root fields) -> first succeeds, second fails pre-read with `PAYLOAD_TOO_LARGE`.
  - `4 MiB` `U+0000` `UTF8` slice + second alias -> first permanently spends `4 MiB` raw allowance and fails pre-allocation with `PAYLOAD_TOO_LARGE`; second fails pre-read with `PAYLOAD_TOO_LARGE`; full `4 MiB` `BASE64` of `U+0000` succeeds.
  - 3 aliases of `objects(maxKeys: 1000)` -> cuts off at `2_000` items with `PAYLOAD_TOO_LARGE`.
  - `createBucket(name: "Photos")`, `putObject` key `"a/../b"`, newline in `contentType`/`userMeta`, and `contentType` of `257` bytes / `1 MiB` -> `BAD_USER_INPUT` with zero storage/SQLite mutation.
  - `3 MiB` of `\n` uploaded as `UTF8` -> HTTP `413 PAYLOAD_TOO_LARGE`; same `3 MiB` of `\n` uploaded as `BASE64` -> succeeds with exact `3,145,728` bytes; `4 MiB + 1` byte `BASE64` -> `PAYLOAD_TOO_LARGE` / `413`.

---

## Module Status

| Module | File Path | Status | Tests |
|--------|-----------|--------|-------|
| Bounded storage buckets & objects | `crates/soko-storage/src/operations.rs` | IN_PROGRESS | `list_buckets_bounded`, `list_objects_v2_filtered` unit tests |
| Bounded mount registry | `crates/soko-adapters/src/lib.rs` | IN_PROGRESS | `list_bounded` unit test and bucket resolver integration passed on moving tree |
| Bounded local-dir listing | `crates/soko-adapters/src/local_dir.rs` | NOT_STARTED | `local_dir` bounded list unit + `local_dir_adapter` tests |
| Bounded SFTP listing | `crates/soko-adapters/src/sftp.rs` | NOT_STARTED | `sftp_adapter` tests |
| Startup split | `crates/soko-server/src/server_startup.rs` | IN_PROGRESS | `graphql_api.rs` |
| Server dispatch | `crates/soko-server/src/server.rs` | IN_PROGRESS | `graphql_api.rs` |
| HTTP & auth entry | `crates/soko-server/src/graphql/mod.rs` | IN_PROGRESS | `graphql_security_bounds.rs` |
| ExecutionBudget | `crates/soko-server/src/graphql/budget.rs` | IN_PROGRESS | `graphql_security_bounds.rs` |
| Validation & UInt64 | `crates/soko-server/src/graphql/validate.rs` | IN_PROGRESS | `graphql_api.rs`, `graphql_security_bounds.rs` |
| Executor | `crates/soko-server/src/graphql/executor.rs` | IN_PROGRESS | `graphql_api.rs` |
| Resolvers | `crates/soko-server/src/graphql/resolvers.rs` | IN_PROGRESS | `graphql_api.rs`, `graphql_security_bounds.rs` |

## Dependencies

| Plan | Depends On | Status |
|------|------------|--------|
| `graphql-server-endpoint` | `graphql-core-parser`, `server-rename-and-config` | Accepted in dispatch |

## Verification & Completion Criteria

Run in foreground (if the node sandbox denies the `sccache` socket, pass `env RUSTC_WRAPPER= cargo ...` inside `mise exec --`):
1. `CARGO_TERM_QUIET=true mise exec -- cargo test -p soko-storage --lib --locked` and `CARGO_TERM_QUIET=true mise exec -- cargo test -p soko-storage --test list_copy_verify --locked` (exit 0, bounded native bucket and streaming object listing tests pass).
2. `CARGO_TERM_QUIET=true mise exec -- cargo test -p soko-adapters --locked` (exit 0, `list_bounded`, bounded `LocalDirAdapter` unit tests, `local_dir_adapter`, and `sftp_adapter` tests pass).
3. `CARGO_TERM_QUIET=true mise exec -- cargo test -p soko-server --test graphql_api --test graphql_security_bounds --locked` (exit 0, all tests including bounded `buckets`/`objects`, SQLite `soko-auth` keys, and cross-bucket derivative provenance pass).
4. `CARGO_TERM_QUIET=true mise exec -- cargo clippy -p soko-storage -p soko-adapters -p soko-server --tests --locked -- -D warnings` (exit 0).
5. `wc -l crates/soko-storage/src/operations.rs crates/soko-adapters/src/lib.rs crates/soko-adapters/src/local_dir.rs crates/soko-adapters/src/sftp.rs crates/soko-server/src/server.rs crates/soko-server/src/server_startup.rs crates/soko-server/src/graphql/*.rs crates/soko-server/tests/graphql_*.rs` (every file `< 1000` lines).

Checklist:
- [ ] `StorageEngine::list_buckets_bounded`, streaming bounded `StorageEngine::list_objects_v2_filtered`, `MountRegistry::list_bounded`, and bounded lexicographic `LocalDirAdapter`/`SftpAdapter::list_objects_v2` implemented and tested without pre-allocating excess inventories
- [ ] `POST /graphql` wired without S3 collision or `fast_read` regression
- [ ] All Query & Mutation resolvers (using bounded bucket/mount/object enumeration and `AuthStore::get_mount`), auth (static + SQLite `soko-auth`), cross-bucket provenance, `UInt64`, metadata validation, and `ExecutionBudget` rules implemented
- [ ] `graphql_api.rs` and `graphql_security_bounds.rs` (including bounded `buckets`/`objects`, SQLite credentials, and cross-bucket provenance) passing on final source
- [ ] Every touched file `< 1000` lines and progress log updated

---

## Amendment 2026-12-10 (blocked-wave-scope-or-contract, round 1)

### Blocker Resolution

- **Blocker**: `resolvers::buckets` (`crates/soko-server/src/graphql/resolvers.rs:79,106`) called unbounded `StorageEngine::list_buckets` (`crates/soko-storage/src/engine.rs:299`) and `MountRegistry::list` (`crates/soko-adapters/src/lib.rs:317`), allocating full native and mounted inventories before enforcing the `2,000`-item `ExecutionBudget` (`design-docs/specs/design-graphql.md:74`). Additionally, `resolvers::buckets` and `resolvers::bucket` called `AuthStore::list_mounts()` instead of targeted `AuthStore::get_mount(bucket)`.
- **Decision**: Authorize exact additive write scope on `crates/soko-storage/src/operations.rs` (400 lines, keeping `crates/soko-storage/src/engine.rs` untouched at 945 lines) and `crates/soko-adapters/src/lib.rs` (508 lines). No write scope is needed on `crates/soko-auth/src/store.rs` because `AuthStore::get_mount(&self, bucket: &str)` already exists (`crates/soko-auth/src/store.rs:667`).

### Additive Contract Specifications

1. **`crates/soko-storage/src/operations.rs` (`impl StorageEngine`)**:
   - Add `pub fn list_buckets_bounded<F>(&self, max_items: usize, mut predicate: F) -> Result<Option<Vec<(String, crate::meta::BucketMeta)>>, StorageError> where F: FnMut(&str) -> bool`.
   - Open one redb read transaction on `meta::BUCKETS` (lexicographically ordered), skip entries where `!predicate(name)`, and immediately return `Ok(None)` upon seeing a matching entry when `buckets.len() == max_items` BEFORE decoding `BucketMeta` or pushing. Do not pre-allocate `Vec::with_capacity(max_items)`. Leave `StorageEngine::list_buckets` unchanged for existing S3 callers.
   - Add `#[cfg(test)] mod tests` in `crates/soko-storage/src/operations.rs` testing exact limit (`Ok(Some)`), limit + 1 cutoff (`Ok(None)`), and predicate filtering (skipped entries do not count against `max_items`).
2. **`crates/soko-adapters/src/lib.rs` (`MountRegistry`)**:
   - Store mounts in `Arc<RwLock<BTreeMap<String, MountedBucket>>>` instead of `HashMap` so iteration is lexicographically ordered without per-call sorting. Keep `MountRegistry::list` returning `Vec<MountedBucket>` in lexicographic order.
   - Add `#[must_use] pub fn list_bounded<F>(&self, max_items: usize, mut predicate: F) -> Option<Vec<MountedBucket>> where F: FnMut(&str) -> bool`. Skip `!predicate(name)`, return `None` immediately upon seeing a matching mount when `items.len() == max_items` BEFORE cloning remaining mounts, and do not pre-allocate `Vec::with_capacity(max_items)`.
   - Add `#[cfg(test)] mod tests` in `crates/soko-adapters/src/lib.rs` testing exact limit, limit + 1 cutoff (`None`), predicate filtering, and sorted order.
3. **`crates/soko-server/src/graphql/{budget.rs,resolvers.rs}` & `tests/graphql_security_bounds.rs`**:
   - Expose `ExecutionBudget::remaining_list_items(&self) -> usize` in `budget.rs`.
   - In `resolvers::buckets`: pass `budget.remaining_list_items()` to `engine.list_buckets_bounded(..., allowed)` (`None` -> `PAYLOAD_TOO_LARGE`), then pass `remaining.saturating_sub(native.len())` to `ctx.mounts.list_bounded(..., |name| allowed(name) && !native_names.contains(name))` (`None` -> `PAYLOAD_TOO_LARGE`), then resolve `createdAt` ONLY for those admitted mounts via `AuthStore::get_mount(&mount.bucket)` in one `spawn_blocking` call (and replace `store.list_mounts()` in `resolvers::bucket` with `store.get_mount(name)`).
   - In `resolvers::objects`: cap listing fetch to `remaining_list_items.saturating_add(1)` (checking `budget.remaining_list_items()` before listing and charging list items + serialized bytes) so `objects` also never accumulates excess items beyond the operation budget.
   - Add integration coverage in `crates/soko-server/tests/graphql_security_bounds.rs` for: (a) `buckets` exceeding `2,000` items (single or multi-alias `buckets`) returning `PAYLOAD_TOO_LARGE` via bounded APIs, (b) SQLite `soko-auth` read-only and bucket-scoped keys, and (c) cross-bucket derivative provenance enforcement on `headObject`, `object`, and `objects`.

---

## Amendment 2026-12-10 (blocked-wave-scope-or-contract, round 2)

### Blocker Resolution

- **Blocker**: `StorageEngine::list_objects_v2_filtered` (`crates/soko-storage/src/operations.rs:221`) accumulated all prefix-matching keys in a `BTreeMap` before pagination, and mounted adapters (`crates/soko-adapters/src/local_dir.rs:368-434` and `crates/soko-adapters/src/sftp.rs:372-425`) walked and accumulated full directory trees before calling `apply_list_v2_pagination`. `local_dir.rs` and `sftp.rs` were outside `graphql-server-endpoint`'s authorized `writePaths`.
- **Decision**: Authorize exact additive write scope on `crates/soko-adapters/src/local_dir.rs` (525 lines) and `crates/soko-adapters/src/sftp.rs` (582 lines), alongside already-authorized `crates/soko-storage/src/operations.rs` and `crates/soko-adapters/src/lib.rs`. Zero overlap with any accepted or pending plan.

### Additive Bounded Object-Listing Contracts

1. **`crates/soko-storage/src/operations.rs` (`StorageEngine::list_objects_v2_filtered`)**:
   - Replace full-bucket `BTreeMap` accumulation with single-pass streaming over `meta::OBJECTS` (already lexicographically sorted by `(bucket, key)` in redb):
   - Clamp `limit = opts.max_keys.unwrap_or(1000).min(1000)` (return empty page immediately when `limit == 0`). Compute `after = continuation_token.or(start_after)` ignoring empty strings; when `delimiter` is empty/None, seek from `max(prefix, after)`.
   - Deduplicate common prefixes in O(1) using `last_common_prefix: Option<String>` (valid for any non-empty delimiter because lexicographic key order guarantees monotonically non-decreasing entry order); skip keys `<= after` or already covered by `last_common_prefix` before decoding `ObjectMeta`; only record a common prefix after at least one visible (`is_visible == true`) object confirms it.
   - Stop scanning immediately upon seeing the `(limit + 1)`-th valid entry (setting `next_continuation_token = last`), keeping memory `O(limit)`. Add inline unit tests covering `prefix`, `delimiter`, `start_after`/`continuation_token`, `max_keys` truncation, and hidden-object visibility filtering.
2. **`crates/soko-adapters/src/local_dir.rs` (`LocalDirAdapter::list_objects_v2`) & `crates/soko-adapters/src/sftp.rs` (`SftpAdapter::list_objects_v2`)**:
   - Replace full-tree walk + sort + `apply_list_v2_pagination` with deterministic lexicographic bounded DFS:
   - Return empty `AdapterListResult` immediately when `req.max_keys.min(1000) == 0`.
   - At each directory, sort only that directory's entries by canonical key order (`"{name}/"` for dirs, `name` for files) so files and subdirectories stream in exact global UTF-8 key order.
   - Prune subdirs outside `req.prefix`, subdirs strictly `<= cursor` (not a prefix of `cursor`), and files `<= cursor` or outside `req.prefix` BEFORE opening/hashing files (`LocalDirAdapter`) or collecting metadata (`SftpAdapter`).
   - Collapse delimiters with O(1) `last_common_prefix` (for `delimiter == "/"`, skip subdirs already emitted or `<= cursor`, and probe a new subdir only until one matching regular file confirms non-empty common-prefix membership).
   - Stop immediately on the `(max_keys + 1)`-th entry (`is_truncated = true`, `next_continuation_token = last_key`), so buffered items never exceed `max_keys`. Keep `apply_list_v2_pagination` intact in `lib.rs` for backward compatibility. Add inline unit tests in `crates/soko-adapters/src/local_dir.rs` covering bounded `max_keys` early-stop, `prefix`, `delimiter`, cursor pagination, and empty directories.
3. **`crates/soko-server/src/graphql/resolvers.rs` (`resolvers::objects`)**:
   - Query `remaining = budget.remaining_list_items()`. Request `fetch_limit = requested.clamp(1, 1000).min(remaining.max(1))` from storage/adapter. If `remaining == 0`, return `PAYLOAD_TOO_LARGE` when at least one item exists (or empty list when 0 items). When `remaining > 0`, if `returned_items == remaining && page.is_truncated && remaining < requested`, return `PAYLOAD_TOO_LARGE` (requested page exceeds operation budget without over-allocating); otherwise charge every returned object/common prefix against `budget` (items + serialized bytes).
   - Add bounded mounted-`LocalDirAdapter` `objects` truncation/budget test alongside native `objects` 3-alias cutoff in `crates/soko-server/tests/graphql_security_bounds.rs`.

## Progress Log

### Session: 2026-12-10 (object budget integration)
**Tasks Completed**: Capped GraphQL object listing requests to the remaining item budget and reserved list entries before projection.
**Tasks In Progress**: Bounded local and SFTP traversal, dedicated native and mounted object-budget regressions, SQLite authentication and provenance coverage, and final stable verification remain incomplete.
**Verification**: The existing GraphQL integration suites passed 19 tests on the moving shared tree; log `tmp/graphql-rw-and-cli-split-20261210-1/graphql-server-endpoint/object-budget-tests-20261210.log`. The new budget behavior still requires its dedicated regression tests.

### Session: 2026-12-10 (streaming inventory and bucket resolver)
**Tasks Completed**: Streamed native object listings with bounded pagination and visibility filtering; integrated bounded native and mount bucket enumeration and targeted mount metadata lookups into GraphQL.
**Tasks In Progress**: Bounded local and SFTP object traversal, GraphQL object-list budget integration, required security coverage, and final stable verification remain incomplete.
**Verification**: On the moving shared tree, storage library tests passed 6 tests, `list_copy_verify` passed 3 tests, and GraphQL integration suites passed 19 tests. Complete logs are in the plan evidence directory. These checks do not replace final-source gates.

### Session: 2026-12-10 (bounded mount registry)
**Tasks Completed**: Changed the mount registry to ordered storage and added bounded, predicate-filtered enumeration with a focused unit test.
**Tasks In Progress**: Streaming native and mounted object listings, budget-limited resolver integration, security regression coverage, and final verification remain incomplete.
**Verification**: `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo test -p soko-adapters --lib --locked` passed one test on the moving shared tree; the complete log is `tmp/graphql-rw-and-cli-split-20261210-1/graphql-server-endpoint/mount-registry-test-20261210.log`. Final-source gates remain pending.

### Session: 2026-12-10 (bounded inventory continuation)
**Tasks Completed**: Added `StorageEngine::list_buckets_bounded` and its unit test in `crates/soko-storage/src/operations.rs`.
**Tasks In Progress**: Mount inventory, resolver integration, and required security coverage remain incomplete.
**Verification**: The required storage test command failed before compilation because `sccache` returned permission denied. The same test passed (1 test) with `RUSTC_WRAPPER` cleared inside `mise exec`; complete logs are in the plan evidence directory. Final-source gates remain pending.
**Blocker**: Native `list_objects_v2_filtered` and mounted `LocalDirAdapter::list_objects_v2_sync` collect full matching inventories before pagination. The latter is outside this plan's authorized write paths; capping the resolver request alone cannot enforce the required pre-allocation list bound. Amend the scope and contract for bounded backend listing and regression tests before resuming.

### Session: 2026-12-10 (implementation)
**Tasks Completed**: Startup extraction, endpoint and resolver drafts, and initial integration tests.
**Tasks In Progress**: Security review and remaining coverage for SQLite credentials and cross-bucket provenance.
**Verification**: The two integration targets passed 19 tests; clippy passed with `--locked -D warnings`; all touched Rust files are under 1000 lines. Logs are under `tmp/graphql-rw-and-cli-split-20261210-1/graphql-server-endpoint/`.
**Blockers**: Bounded bucket enumeration requires changes to `crates/soko-storage/src/engine.rs` and `crates/soko-adapters/src/lib.rs`, outside this plan's authorized write paths. Both existing list APIs allocate complete inventories before GraphQL can enforce its item limit. Resume after a scope amendment and bounded APIs.

### Session: 2026-12-10
**Tasks Completed**: Plan authored.
**Tasks In Progress**: Waiting on Wave 1 (`graphql-core-parser`, `server-rename-and-config`).
**Blockers**: None.

## Related Plans

- **Depends On (Wave 1)**: `impl-plans/active/graphql-core-parser.md`, `impl-plans/active/server-rename-and-config.md`
- **Parallel (Wave 2)**: `impl-plans/active/graphql-client-sdk-cli.md`
- **Next (Wave 3)**: `impl-plans/active/graphql-e2e-and-migration.md`
