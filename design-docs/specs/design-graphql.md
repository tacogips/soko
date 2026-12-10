# GraphQL API and Read-Only/Read-Write CLI Split Design

This document specifies the GraphQL HTTP endpoint (`POST /graphql`) in `soko-server`, the shared Sans I/O GraphQL parser and read-only validator in `soko-s3-core`, the GraphQL client SDK APIs in `soko-client`, and the binary split/rename (`soko-server`, `soko`, `soko-reader`).

---

## 1. Overview and Goals

`soko` adds a GraphQL read/write interface alongside its existing S3-compatible HTTP API and splits its client CLI into two purpose-built binaries:

- **`soko-server`** (renamed from `soko` in `crates/soko-server`): Serves both S3 HTTP endpoints and `POST /graphql` on the primary `--listen` listener, reusing existing SigV4 authentication (static TOML/env keys + `soko-auth` SQLite dynamic keys), capability bitmasks, bucket allowlists, native `soko-storage` engine, cross-bucket derivative provenance enforcement, and mounted `soko-adapters` buckets.
- **`soko-reader`** (new read-only client CLI in `crates/soko-client`): Designed for restricted containers where writes MUST NOT be permitted. Exposes only read-only S3 and GraphQL commands at the CLI surface, enforces read+list-only SDK capabilities, and parses/rejects raw GraphQL mutation or subscription documents client-side before sending any HTTP request.
- **`soko`** (new read+write client CLI in `crates/soko-client`, replacing the old `soko-client` binary target): Exposes all `soko-reader` capabilities plus S3 write commands, typed GraphQL mutations, and raw GraphQL mutation execution. The Rust library crate remains `soko-client` (`lib: soko_client`).

### Engine Choice Decision (Zero New External Dependencies)

Rather than adding a heavy external GraphQL framework crate (such as `async-graphql`, which introduces dozens of transitive/proc-macro crates and cannot be shared inside the minimal-dependency Sans I/O `soko-s3-core` crate), `soko` implements:

1. **`soko-s3-core::graphql` (Sans I/O)**: A focused, spec-compliant GraphQL executable-document lexer, recursive-descent AST parser, complexity limiter, and strict read-only document validator with zero new external crate dependencies.
2. **`soko-server::graphql` (Async Executor)**: A schema-typed executor built directly on `soko-s3-core::graphql` that resolves variables, fragments, aliases, directives (`@skip`/`@include`), `__typename`, and bucket/object Query and Mutation resolvers.

Sharing a single GraphQL lexer/parser between `soko-reader` (client-side read-only gate) and `soko-server` (server-side execution) eliminates client/server parser-differential bypasses, preserves `soko-s3-core`'s zero-async-runtime Sans I/O boundary, and keeps `Cargo.lock` and `cargo audit` clean.

---

## 2. HTTP Endpoint, Routing, and Bounds (`soko-server`)

### Listener Placement and Route Dispatch

- **Listener**: Served on the main S3 HTTP/HTTPS listener (`--listen`, default `127.0.0.1:9000`) over both plaintext HTTP/1.1 and built-in `rustls` TLS (HTTP/1.1 and HTTP/2). Not placed on `--admin-listen` (which is optional and reserved for the cookie-authenticated management console API).
- **Zero-Collision Route Rule**:
  - `process_request` runs HTTP-version-aware `Host` validation and HTTP/2 `:authority` normalization (`validate_and_normalize_request_host`) first.
  - Before invoking S3 `resolve_route`, `process_request` intercepts requests matching **`method == POST && uri.path() == "/graphql" && uri.query().is_none()`** and dispatches them to `graphql::handle_graphql`.
  - Plaintext `fast_read.rs` only handles eligible `GET`/`HEAD` object reads, so `POST /graphql` hands off cleanly to Hyper with zero regression on the `sendfile` fast path.
  - Because bare `POST /<bucket>` without `?delete` is never a valid S3 operation, even a bucket literally named `graphql` retains full S3 compatibility (`GET /graphql`, `HEAD /graphql`, `PUT /graphql`, `DELETE /graphql`, `POST /graphql?delete`, `GET /graphql/<key>`).
- **Content-Type**: Requires `application/json` or `application/graphql+json` (ignoring `; charset=...` parameters). Other media types fail with HTTP `415 Unsupported Media Type` and a JSON GraphQL error body.

### Request/Response Wire Contract

- **Request JSON envelope**:
  ```json
  {
    "query": "...",
    "variables": {},
    "operationName": "OptionalName"
  }
  ```
  - `query` MUST be a JSON string.
  - `variables`, when present and non-null, MUST be a JSON object.
  - `operationName`, when present and non-null, MUST be a JSON string.
- **Response JSON envelope** (`Content-Type: application/json`, stamped with `x-amz-request-id`):
  - Execution responses return HTTP `200 OK` with `{ "data": <object|null>, "errors": [...] }` (`errors` omitted when empty).
  - Pre-execution transport/request/auth failures return JSON `{ "errors": [{ "message": "...", "extensions": { "code": "..." } }] }` with:
    - `400 Bad Request`: malformed JSON, missing `query`, invalid `variables` type, GraphQL `SYNTAX_ERROR`, `VALIDATION_ERROR`, document/collected-field limit exceeded, ambiguous/unknown `operationName`, or `UNSUPPORTED_OPERATION` (`subscription`).
    - `403 Forbidden`: invalid/expired/tampered SigV4 signature or body digest mismatch, or operation-level rejection when an anonymous or zero-write-capability principal submits a `mutation` operation.
    - `413 Payload Too Large`: HTTP request body exceeds the finite transport body cap (`PAYLOAD_TOO_LARGE`).
    - `415 Unsupported Media Type`: non-JSON `Content-Type` (`UNSUPPORTED_MEDIA_TYPE`).

### Resource Exhaustion Bounds & Operation-Wide Execution Budget

`soko-server` enforces both syntactic document limits and a **shared operation-wide execution and response budget** spanning all aliases, expanded named/inline fragments, list results, and encoded payload bytes so a small request cannot amplify disk reads or memory allocation on the shared S3 listener:

| Limit | Default | Config / Constant | Behavior on Exceeding |
|-------|---------|-------------------|-----------------------|
| Max decoded inline object payload (`max_object_bytes`) | `4 MiB` (`4,194,304` bytes) | `--graphql-max-object-bytes` / `graphql_max_object_bytes` (valid `1..=16,777,216`, exit `2` outside bounds) | Single `object` slice or `putObject` decoded payload > limit rejected before disk read / staging (`PAYLOAD_TOO_LARGE`) |
| Max HTTP POST request body (`max_http_body_bytes`) | `max(1 MiB, ceil(max_object_bytes / 3) * 4 + 512 KiB)` (capped at `24 MiB`; `6,116,696` bytes at default `4 MiB`) | Derived from `graphql_max_object_bytes` | Rejected upfront via `http_body_util::Limited` before buffering (`413 PAYLOAD_TOO_LARGE`) |
| Max GraphQL document length | `256 KiB` | `MAX_GRAPHQL_DOCUMENT_BYTES` (`soko-s3-core`) | `400 VALIDATION_ERROR` |
| Max tokens | `16,384` | `MAX_GRAPHQL_TOKENS` (`soko-s3-core`) | `400 VALIDATION_ERROR` |
| Max nesting depth | `32` | `MAX_GRAPHQL_DEPTH` (`soko-s3-core`) | `400 VALIDATION_ERROR` |
| Max AST selection nodes | `1,024` | `MAX_GRAPHQL_SELECTIONS` (`soko-s3-core`) | `400 VALIDATION_ERROR` |
| Max post-expansion root fields | `32` | `MAX_GRAPHQL_ROOT_FIELDS` | Checked after expanding aliases/fragments/directives and before running resolvers (`400 VALIDATION_ERROR`) |
| Max post-expansion collected fields | `1,024` | `MAX_GRAPHQL_COLLECTED_FIELDS` | Checked across full expanded selection tree (including repeated fragment spreads and aliases) before execution (`400 VALIDATION_ERROR`) |
| Operation-wide aggregate raw content budget | `graphql_max_object_bytes` (`4 MiB` default) | `ExecutionBudget.remaining_content_bytes` | Checked and **permanently debited** (`remaining_content_bytes -= slice_len`, never refunded if later encoding/accounting discards the field) **before** every `object` disk/adapter read across all aliases and fragments; fails over-budget field with `PAYLOAD_TOO_LARGE` without reading from disk |
| Operation-wide aggregate list item budget | `2,000` items | `ExecutionBudget.remaining_list_items` | Enforced across all `buckets` and `objects` fields in one operation; cuts off before accumulating excess items (`PAYLOAD_TOO_LARGE`) |
| Operation-wide encoded response byte budget | `max(2 MiB, graphql_max_object_bytes * 2 + 1 MiB)` (capped at `33 MiB`; `9 MiB` / `9,437,184` bytes at default `4 MiB`), with `64 KiB` pre-reserved for JSON envelope (`{"data":...,"errors":...}`) and error entries | `ExecutionBudget.remaining_response_bytes` | Checked **before** allocating encoded output (exact base64 length pre-read; zero-allocation O(N) exact JSON-escaped byte count scan for UTF-8 before any output string allocation, plus field/metadata/list JSON overhead); fails with `PAYLOAD_TOO_LARGE` without allocating an oversized encoded string |

#### Pre-Read & Pre-Allocation Budget Enforcement Rules

1. **Fragment & Alias Expansion Check (Structural, Pre-Execution)**: Before executing any resolver, the executor collects effective fields (evaluating `@skip`/`@include` and expanding fragment spreads/inline fragments) and enforces `MAX_GRAPHQL_ROOT_FIELDS` (`32`) and `MAX_GRAPHQL_COLLECTED_FIELDS` (`1,024`). Any violation returns HTTP `400 VALIDATION_ERROR` with zero storage reads.
2. **Sequential Pre-Read Admission & Irreversible Raw Charge**: Root fields execute sequentially against a single shared `ExecutionBudget` initialized with `remaining_content_bytes = graphql_max_object_bytes`, `remaining_list_items = 2_000`, and `remaining_response_bytes = max_response_bytes - ENVELOPE_AND_ERROR_HEADROOM_BYTES` (`ENVELOPE_AND_ERROR_HEADROOM_BYTES = 65_536`). Before `object(...)` invokes `StorageEngine::read_slice_owned_with_reader` (or `BucketAdapter::get_object`), it validates:
   - `slice_len <= graphql_max_object_bytes`
   - `slice_len <= budget.remaining_content_bytes`
   - `min_encoded_len(slice_len, encoding) + field_overhead <= budget.remaining_response_bytes` (for `BASE64`, `min_encoded_len = ceil(slice_len / 3) * 4 + 2` is the exact JSON string byte length; for `UTF8`, `min_encoded_len = slice_len + 2` is a lower bound)
   If any check fails, the resolver returns a GraphQL error (`extensions.code = "PAYLOAD_TOO_LARGE"`) **before** touching disk or allocating a payload buffer. When the read IS admitted, `budget.remaining_content_bytes` is immediately and **irreversibly debited** by `slice_len`; this raw read charge is **never refunded** even if subsequent UTF-8 validation or encoded-response accounting rejects the field, guaranteeing that a subsequent alias cannot repeat storage reads against spent raw allowance.
3. **Zero-Oversized-Allocation Encoding & Envelope Accounting**:
   - **`BASE64`**: Exact JSON-encoded string length (`ceil(slice_len / 3) * 4 + 2`) plus serialized metadata/field overhead is verified against `remaining_response_bytes` before allocating the base64 output string; once verified, the exact byte count is debited from `remaining_response_bytes`.
   - **`UTF8`**: After validating UTF-8 on the raw slice buffer, the executor computes the exact JSON-escaped byte length in a single zero-allocation O(N) pass (counting `"`/`\`/`\b`/`\f`/`\n`/`\r`/`\t` as `2` bytes, all other `U+0000`–`U+001F` control characters as `6` bytes `\u00XX`, other UTF-8 bytes as `1` byte, plus `2` quote bytes) **before** allocating any encoded JSON string or `serde_json::Value::String`. If `exact_escaped_len + field_overhead > budget.remaining_response_bytes`, the raw slice is immediately dropped and the field fails with `PAYLOAD_TOO_LARGE` without allocating an oversized JSON string (while retaining the spent `remaining_content_bytes` debit). For example, at default `4 MiB` (`9,437,184`-byte encoded response budget), a `4 MiB` `UTF8` slice of `U+0000` bytes (`25,165,858` JSON bytes) is rejected by the zero-allocation size count before any `24+ MiB` string allocation; callers can preserve those exact bytes within the budget by requesting `encoding: BASE64` (`5,592,408` JSON bytes) or using a smaller `offset`/`length` slice.
   - **List & Error Accounting**: `buckets` and `objects` charge `remaining_list_items` and exact serialized item bytes incrementally before appending each entry, cutting off with `PAYLOAD_TOO_LARGE` if either counter would be exceeded. Every emitted GraphQL error entry charges its serialized size against the reserved envelope/error headroom (and remaining response budget if headroom is exhausted); if remaining budget cannot fit another error entry, execution halts immediately with a single terminal `PAYLOAD_TOO_LARGE` error so total serialized HTTP response bytes never exceed `max_response_bytes`.

#### Decoded Payload Limit vs Encoded HTTP Body Cap (`UTF8` vs `BASE64`)

- **`BASE64` (Guaranteed Lossless Full-Limit Path)**: Base64 output uses only `[A-Za-z0-9+/=]` and requires zero JSON string escaping. Because `max_http_body_bytes = max(1 MiB, ceil(max_object_bytes / 3) * 4 + 512 KiB)`, any binary or UTF-8 payload up to the full `graphql_max_object_bytes` (default `4 MiB`) is guaranteed to fit inside `max_http_body_bytes` when sent with `encoding: BASE64` (with `512 KiB` headroom for the query document, variables wrapper, and metadata).
- **`UTF8` (JSON-Escaping Expansion)**: JSON string serialization escapes characters such as `\n` (`2x`) and control characters `\u0000`–`\u001f` (`6x`). An escape-heavy `UTF8` payload whose decoded byte length is `<= graphql_max_object_bytes` (for example, `3 MiB` of `\n` serializing to `~6.29 MiB` in JSON) can therefore exceed `max_http_body_bytes` and be rejected upfront with HTTP `413 PAYLOAD_TOO_LARGE` before JSON parsing or decoding.
- **Explicit Guidance & Lossless Path**: Callers sending escape-heavy UTF-8 or arbitrary binary data up to `graphql_max_object_bytes` MUST use `encoding: BASE64` (which stores the exact decoded bytes identically to `UTF8`). Objects larger than `graphql_max_object_bytes` remain readable via sliced `object(offset, length)` or standard S3 streaming `GET`/`PUT`.

---

## 3. Authentication and Authorization Model (`/graphql`)

### Authentication Schemes

- **Primary Auth (AWS SigV4 Header)**: Verified via `verify_and_lookup_key(&head, &config, auth_store.as_deref(), clock(), is_tls, true)` followed by `PayloadVerifier` digest verification over the POST body bytes (enforcing `ExactSha256` on plaintext HTTP unless `--allow-unsigned-payload` is enabled, or `is_tls`). Covers both static TOML/env keys (`config.keys`) and dynamic SQLite access keys (`soko-auth` `AuthStore`).
  - If an `Authorization` header (or SigV4 query parameter) is present and fails verification, the request fails closed immediately with HTTP `403 FORBIDDEN` (never downgraded to anonymous).
- **Anonymous Public-Read Mode**: When no `Authorization` header is present, the caller executes as an anonymous principal (`sig_valid = false, key = None`). Anonymous callers are permitted ONLY on `bucket`, `headObject`, and `object` queries targeting buckets where `config.public_read || bucket.public_read` is true.
- **Session Cookies Not Accepted**: Web GUI `soko_session` cookies are intentionally NOT accepted on `POST /graphql` because GUI user accounts lack fine-grained capability bitmasks and bucket allowlists, and excluding cookie auth prevents CSRF against `POST /graphql`.

### Defense-in-Depth Authorization Matrix

Every GraphQL request enforces authorization at two layers:

1. **Operation-Level Mutation Gate**: If the resolved operation is a `Mutation`, the caller MUST be SigV4-authenticated (`sig_valid == true`, `key.is_some()`) AND possess at least one mutating capability (`can_write || can_delete || can_admin`). Anonymous callers and read-only keys (e.g., `caps = ["read", "list"]`) are rejected immediately with HTTP `403 FORBIDDEN` before any resolver executes.
2. **Per-Resolver Capability, Bucket-Scope, and Provenance Checks**: Every resolver delegates to `soko_s3_core::auth::authorize_server` using the exact target bucket name **before** revealing bucket or object existence:

| GraphQL Field | Op Kind | Required `S3Op` | Public Read Allowed? | Additional Invariants |
|---------------|---------|-----------------|----------------------|-----------------------|
| `buckets` | Query | `ListBuckets` (`can_list`) | No | Merges native + mounted buckets; filters result by `BucketScope::AllowList`; respects `ExecutionBudget.remaining_list_items` |
| `bucket(name)` | Query | `HeadBucket` (`can_read`) | Yes (if `config.public_read \|\| bucket.public_read`) | Validates `BucketName`; auth checked before revealing absence; absent bucket contributes `bucket_public = false`; authorized missing bucket returns `null` |
| `objects(bucket, ...)` | Query | `ListObjects` (`can_list` + scope) | No | Validates `BucketName` and XML 1.0 filter strings; native buckets apply `list_objects_v2_filtered` + `authorize_cross_bucket_provenance` before delimiter grouping, `maxKeys` (clamped `1..=1000`), and pagination tokens; respects `ExecutionBudget.remaining_list_items`; missing bucket returns `NOT_FOUND` |
| `headObject(bucket, key)` | Query | `HeadObject` (`can_read` + scope) | Yes (if `config.public_read \|\| bucket.public_read`) | Validates S3-compatible `BucketName` + `ObjectKey` (no dot segments); uses lock-free `get_pinned_with_bucket` (or mount); enforces `authorize_server` BEFORE revealing absence; native objects enforce `check_provenance` before returning metadata; authorized missing bucket/key returns `null` |
| `object(bucket, key, ...)` | Query | `GetObject` (`can_read` + scope) | Yes (if `config.public_read \|\| bucket.public_read`) | Same validation + snapshot + auth + `check_provenance` order as `headObject`; skips disk payload read if `content` field is not selected; enforces checked `u64` `offset`/`length` bounds and `ExecutionBudget` before reading disk bytes |
| `createBucket(name, publicRead)` | Mutation | `CreateBucket` (`can_admin` + scope) | No | Enforces `authorize_server` + S3 `BucketName` validation (`BAD_USER_INPUT`) before storage call; rejects collision with mounted adapter bucket or existing native bucket (`CONFLICT`) |
| `deleteBucket(name)` | Mutation | `DeleteBucket` (`can_admin` + scope) | No | Enforces `authorize_server` + `BucketName` validation; rejects mounted adapter bucket (`CONFLICT`), non-empty bucket (`CONFLICT`), missing bucket (`NOT_FOUND`) |
| `putObject(bucket, key, ...)` | Mutation | `PutObject` (`can_write` + scope) | No | Enforces `authorize_server`, pre-publication S3 identifier and HTTP header metadata validation (`BAD_USER_INPUT`), and `graphql_max_object_bytes`; native buckets use packed-vs-blob threshold (`derived_source = None`) and enqueue derivative worker if enabled; writable mounts delegate to adapter + SQLite `object_meta`; read-only mounts return `FORBIDDEN` |
| `deleteObject(bucket, key)` | Mutation | `DeleteObject` (`can_delete` + scope) | No | Enforces `authorize_server` + S3 identifier validation; returns `true` if object existed and was deleted, `false` if absent in existing bucket; `NOT_FOUND` if bucket missing; read-only mounts return `FORBIDDEN` |

Mutation root fields execute strictly sequentially per GraphQL specification §6.3.

---

## 4. GraphQL Schema Definition

```graphql
scalar UInt64

enum ContentEncoding {
  UTF8
  BASE64
}

type Bucket {
  name: String!
  kind: String!          # "native" | "local_dir" | "sftp"
  readOnly: Boolean!
  publicRead: Boolean!
  createdAt: String!     # ISO 8601 UTC
}

type UserMetaEntry {
  key: String!
  value: String!
}

input UserMetaInput {
  key: String!
  value: String!
}

type ObjectSummary {
  key: String!
  size: UInt64!
  etag: String!
  lastModified: String!  # ISO 8601 UTC
}

type ObjectList {
  bucket: String!
  prefix: String
  delimiter: String
  maxKeys: Int!
  isTruncated: Boolean!
  nextContinuationToken: String
  objects: [ObjectSummary!]!
  commonPrefixes: [String!]!
}

type ObjectMeta {
  bucket: String!
  key: String!
  size: UInt64!
  etag: String!
  lastModified: String!
  contentType: String!
  userMeta: [UserMetaEntry!]!
}

type ObjectData {
  bucket: String!
  key: String!
  size: UInt64!
  etag: String!
  lastModified: String!
  contentType: String!
  userMeta: [UserMetaEntry!]!
  encoding: ContentEncoding!
  byteLength: UInt64!
  content: String!
}

type Query {
  buckets: [Bucket!]!
  bucket(name: String!): Bucket
  objects(
    bucket: String!
    prefix: String
    delimiter: String
    maxKeys: Int
    continuationToken: String
    startAfter: String
  ): ObjectList!
  headObject(bucket: String!, key: String!): ObjectMeta
  object(
    bucket: String!
    key: String!
    encoding: ContentEncoding = UTF8
    offset: UInt64
    length: UInt64
  ): ObjectData
}

type Mutation {
  createBucket(name: String!, publicRead: Boolean = false): Bucket!
  deleteBucket(name: String!): Boolean!
  putObject(
    bucket: String!
    key: String!
    content: String!
    encoding: ContentEncoding = UTF8
    contentType: String
    userMeta: [UserMetaInput!]
  ): ObjectMeta!
  deleteObject(bucket: String!, key: String!): Boolean!
}
```

### Schema Semantics, Wide Scalar (`UInt64`), and Pre-Publication S3/HTTP Validation

- **`scalar UInt64` Wire & Coercion Contract**:
  - Used consistently in the SDL for all unsigned 64-bit byte counts and offsets (`ObjectSummary.size`, `ObjectMeta.size`, `ObjectData.size`, `ObjectData.byteLength`, `Query.object(offset, length)`). `maxKeys` remains standard GraphQL `Int` (`1..=1000`).
  - **GraphQL literals**: accepts non-negative integer literals in `0..=18446744073709551615` (`u64::MAX`). Rejects negative integers, fractional floats, booleans, strings, and overflow literals with `BAD_USER_INPUT`.
  - **Operation variables**: variables passed to `UInt64` argument locations MUST be declared as `UInt64` (per GraphQL October 2021 §5.8.5 variable type compatibility; passing an `Int`-declared variable to a `UInt64` argument fails with `VALIDATION_ERROR`). JSON variable values MUST be non-negative JSON integers representable as `u64` (`serde_json::Value::Number` with `as_u64().is_some()`); negative numbers, fractional floats, strings, booleans, and values `> u64::MAX` fail with `BAD_USER_INPUT`.
  - **Result encoding & Rust SDK**: serialized as lossless JSON unsigned integers (`serde_json::Number::from(u64)`) and typed as `u64` / `Option<u64>` across `soko-client` SDK structs and built-in GraphQL queries (`$offset: UInt64, $length: UInt64`).
- **Slicing on `object(...)`**:
  - `offset` defaults to `0`; `length` defaults to `size - offset`.
  - Uses checked `u64` arithmetic (`offset.checked_add(length)`): any overflow, `offset > size`, or `offset + length > size` returns `RANGE_NOT_SATISFIABLE` without reading disk bytes.
  - `byteLength` reports the exact raw byte count of the returned slice (before base64 encoding).
- **Content Encoding**:
  - `UTF8` (default): `object` validates UTF-8 (`BAD_USER_INPUT` if binary/non-UTF-8, advising `BASE64`); `putObject` writes raw UTF-8 bytes.
  - `BASE64`: Standard base64 encoding/decoding (`BAD_USER_INPUT` on invalid base64 in `putObject`).
- **Pre-Publication S3 Identifier & HTTP Header Metadata Validation Boundary**:
  - GraphQL shares the exact same persistent buckets, objects, and metadata with S3 `GET`/`HEAD` (Hyper `HeaderValue` and plaintext `sendfile::format_http1_headers`) and storage adapters (`soko-adapters`). All GraphQL string arguments are treated as **literal names** (never percent-decoded) and MUST pass validation **before** staging or publishing any storage or SQLite metadata state (while still running bucket-scope `authorize_server` checks before revealing resource existence):
    1. **Bucket names** (`bucket` / `name`): MUST satisfy `soko_s3_core::types::BucketName::new` (DNS-compatible lowercase `a-z`, `0-9`, `.`, `-`, `3..=63` chars, alphanumeric endpoints, no `..`, `-.`, `.-`, not IPv4; rejects e.g. `"Photos"` with `BAD_USER_INPUT`).
    2. **Object keys** (`key`): MUST satisfy `soko_s3_core::types::ObjectKey::new` (non-empty UTF-8 `<= 1024` bytes, XML 1.0 valid) **AND** S3 routing dot-segment rejection (`!key.split('/').any(|s| s == "." || s == "..")`, matching `crates/soko-s3-core/src/auth.rs`). Mounted adapter buckets additionally retain their existing path-containment validation (no leading/trailing `/`, no backslashes, no NUL bytes).
    3. **`contentType`** (when supplied; defaults to `"application/octet-stream"`): MUST be non-empty, bounded to at most **`256` bytes** (`1..=256` bytes, leaving ample headroom alongside `userMeta <= 2,048` bytes and standard S3 headers well below Hyper's ~400 KiB HTTP/1 response header buffer and HTTP/2 header-list limits), satisfy `http::HeaderValue::from_str(v).is_ok()`, contain NO ASCII control characters (`!v.bytes().any(|b| b < 0x20 || b == 0x7f)`, explicitly rejecting `\r`, `\n`, `\t`, NUL), and satisfy `v.chars().all(is_valid_xml_1_0_char)`.
    4. **`userMeta`** (`[UserMetaInput!]`):
       - Keys: non-empty ASCII HTTP header-name tokens (`HeaderName::from_bytes(format!("x-amz-meta-{lower}").as_bytes()).is_ok()`), normalized to lowercase; duplicate normalized keys fail with `BAD_USER_INPUT`. Bounded to at most `64` entries and `2,048` combined key+value bytes (so `contentType` + `userMeta` + standard S3 headers always stay strictly `< 4 KiB` on S3 `HEAD`/`GET` responses).
       - Values: MUST satisfy BOTH `http::HeaderValue::from_str(v).is_ok()` AND `!v.bytes().any(|b| b < 0x20 || b == 0x7f)` (rejecting `\r`, `\n`, NUL, and control characters that Hyper rejects or `sendfile::format_http1_headers` drops) AND `v.chars().all(is_valid_xml_1_0_char)`.
    5. Any validation failure (including `contentType.len() > 256` or `userMeta` overflow) returns `BAD_USER_INPUT` with zero mutation to `StorageEngine`, mounted adapters, or `AuthStore`.
- **Introspection**: `__typename` is supported on all object types (`Query`, `Mutation`, `Bucket`, `ObjectSummary`, `ObjectList`, `ObjectMeta`, `ObjectData`, `UserMetaEntry`). Full `__schema` / `__type` introspection is out of scope for this iteration.
- **Error Codes (`extensions.code`)**: `FORBIDDEN`, `NOT_FOUND`, `CONFLICT`, `BAD_USER_INPUT`, `RANGE_NOT_SATISFIABLE`, `PAYLOAD_TOO_LARGE`, `SYNTAX_ERROR`, `VALIDATION_ERROR`, `UNSUPPORTED_OPERATION`, `UNSUPPORTED_MEDIA_TYPE`, `INTERNAL_ERROR`.

---

## 5. Shared Sans I/O GraphQL Parser & Read-Only Guard (`soko-s3-core::graphql`)

### Lexical & Grammar Coverage

`crates/soko-s3-core/src/graphql/` (`mod.rs`, `lexer.rs`, `parser.rs`, `validate.rs`) implements the GraphQL October 2021 executable document grammar:

- **Lexer**: Handles UTF-8 BOM, whitespace, commas (ignored punctuation), `# ...` single-line comments, punctuators (`!`, `$`, `&`, `(`, `)`, `...`, `:`, `=`, `@`, `[`, `]`, `{`, `|`, `}`), names, integers (preserving raw lexeme / signed & unsigned 64-bit parsing), floats, single-line strings (including escape sequences and `\uXXXX` surrogate pairs), and triple-quoted `"""..."""` block strings (including escaped `\"""`).
- **Parser**: Parses shorthand queries (`{ ... }`), named/anonymous `query`/`mutation`/`subscription` definitions with variable definitions and defaults, field selections with optional aliases, arguments, directives (`@skip`, `@include`), fragment definitions (`fragment Name on Type { ... }`), fragment spreads (`...Name`), inline fragments (`... on Type { ... }` / `... { ... }`), and all value literals (variable, int, float, string, boolean, null, enum, list, object).
- **Structural Validation**: Enforces `MAX_GRAPHQL_DOCUMENT_BYTES`, `MAX_GRAPHQL_TOKENS`, `MAX_GRAPHQL_DEPTH`, `MAX_GRAPHQL_SELECTIONS`, duplicate operation/fragment name rejection, undefined fragment spread rejection, and fragment cycle detection.

### Strict Read-Only Document Validation (`validate_read_only_document`)

Used by `soko-reader`, `ReadOnlyClient::graphql_query`, and `SokoClient::graphql_query`:

1. Parses the full document with `parse_document(source)`. Any lexical, syntax, or limit error is rejected immediately.
2. Inspects **every** operation definition in the document:
   - If **any** operation has `OperationKind::Mutation` or `OperationKind::Subscription`, the entire document is **rejected unconditionally** with `GraphQlError::ReadOnlyViolation` — even if `operationName` selects a `query` operation, and regardless of comments, leading whitespace, aliases, block strings containing keywords, or multi-operation ordering.
3. Resolves the target operation per GraphQL §6.1:
   - Requires at least one executable `Query` operation.
   - If `operation_name` is `Some(name)`, requires a matching named `Query` operation.
   - If `operation_name` is `None`, requires exactly one `Query` operation (rejects multi-operation ambiguity).

Because comments, block strings, aliases, and whitespace are tokenized by a real GraphQL lexer/parser rather than substring or regex matching, tricks like `# query\nmutation { deleteBucket(name: "x") }`, `mutation/*...*/`, multi-operation documents with a hidden mutation, or whitespace-obfuscated tokens cannot bypass the read-only guard, while legitimate queries containing the word `"mutation"` inside a string literal or comment are not falsely blocked.

---

## 6. Client SDK GraphQL APIs (`crates/soko-client`)

### Types (`crates/soko-client/src/graphql.rs`)

- `GraphQlRequest { query, variables, operation_name }`
- `GraphQlError { message, path, extensions }` with `code(&self) -> Option<&str>`
- `GraphQlResponse<T = serde_json::Value> { data: Option<T>, errors: Vec<GraphQlError> }`
- `ContentEncoding { Utf8, Base64 }`
- Typed domain models (using `u64` / `Option<u64>` for all `UInt64` fields/arguments): `GqlBucket`, `GqlObjectSummary`, `GqlObjectList`, `GqlObjectMeta`, `GqlObjectData`, `GqlUserMetaEntry`, `GqlListObjectsInput`, `GqlGetObjectInput { encoding, offset: Option<u64>, length: Option<u64> }`, `GqlPutObjectInput { content: Bytes, encoding: ContentEncoding, content_type: Option<String>, user_meta: Vec<GqlUserMetaEntry> }`.
  - When `GqlPutObjectInput.encoding == ContentEncoding::Base64`, `soko-client` base64-encodes `content` losslessly and sends `encoding: BASE64` (guaranteeing exact bytes up to `graphql_max_object_bytes` with zero JSON-escaping overhead).
  - When `GqlPutObjectInput.encoding == ContentEncoding::Utf8`, `soko-client` validates UTF-8 upfront (`ClientError::InvalidInput` if invalid) and sends the UTF-8 string with `encoding: UTF8`.

### Transport & Signing Contract

- Sends `POST <endpoint_base>/graphql` through the existing `AsyncTransport` (preserving `rustls` TLS, custom `--ca-cert`, HTTP/2, Keep-Alive, timeouts, and mock-transport unit testability).
- Signs the request with `soko_s3_core::sigv4::sign_request` using `PayloadHashMode::ExactSha256(sha256_hex(body))` when credentials are configured (omitting auth headers when anonymous).
- **Retry Safety**: Query requests may retry transient transport / HTTP `5xx` errors within `max_retries`; Mutation requests execute **at-most-once** (no automatic retry after dispatch) to prevent duplicate write side effects.
- **Error Classification**: Adds `ClientError::GraphQl { status: u16, errors: Vec<GraphQlError> }` (and preserves `ClientError::InvalidInput` for client-side read-only/syntax rejection). Typed methods return `Err(ClientError::GraphQl { .. })` whenever the response contains GraphQL `errors`.

### `SokoClient` vs `ReadOnlyClient` Surface

| Capability | `SokoClient` (Read+Write) | `ReadOnlyClient` (Read-Only Facade) |
|------------|---------------------------|-------------------------------------|
| Raw Query | `graphql_query(query, vars, op)` (validates read-only via `validate_read_only_document`) | `graphql_query(query, vars, op)` (validates read-only via `validate_read_only_document`) |
| Raw Mutation / Execute | `graphql_mutate(doc, vars, op)`, `graphql_execute(doc, vars, op)` (checks write/delete/admin capability guardrail) | **Not exposed at compile time** |
| Typed Reads | `graphql_list_buckets`, `graphql_bucket`, `graphql_list_objects`, `graphql_head_object`, `graphql_get_object` | `graphql_list_buckets`, `graphql_bucket`, `graphql_list_objects`, `graphql_head_object`, `graphql_get_object` |
| Typed Writes | `graphql_create_bucket`, `graphql_delete_bucket`, `graphql_put_object`, `graphql_delete_object` | **Not exposed at compile time** |
| S3 Listing / Read Bench | `list_buckets`, `list_objects_v2`, `list_objects_v2_page`, `presign_url`, `run_bench_read` | Also exposes non-mutating `list_buckets`, `list_objects_v2`, `list_objects_v2_page`, `presign_head`, `run_bench_read` |

`SokoClientBuilder::read_only()` preserves its existing `can_read: true` bitmask for backward compatibility; `SokoClientBuilder::read_and_list()` (or explicit `.capabilities(...)`) sets `can_read: true, can_list: true` with `can_write = can_delete = can_admin = false` and is used unconditionally by `soko-reader`.

---

## 7. Binary Split, Rename, and Migration Plan

### Binary Targets

| Crate | Previous Binary Target | New Binary Target(s) | Purpose |
|-------|------------------------|----------------------|---------|
| `crates/soko-server` | `soko` (`src/main.rs`) | `soko-server` (`src/main.rs`) | S3 + GraphQL storage server and maintenance CLI |
| `crates/soko-client` | `soko-client` (`src/main.rs`) | `soko` (`src/bin/soko.rs`), `soko-reader` (`src/bin/soko_reader.rs`) | Full read+write client CLI (`soko`) and strictly read-only client CLI (`soko-reader`) |

The legacy `soko-client` binary target is removed so `cargo build --workspace` produces exactly three unambiguous binaries: `soko-server`, `soko`, and `soko-reader` (while preserving the `soko-client` library crate `lib: soko_client`).

### Codebase Migration Touchpoints

- `crates/soko-server/Cargo.toml`, `crates/soko-server/src/cli.rs` (`#[command(name = "soko-server")]`)
- `crates/soko-client/Cargo.toml`, `crates/soko-client/src/bin/soko.rs`, `crates/soko-client/src/bin/soko_reader.rs`, split `crates/soko-client/src/cli/` submodules (`mod.rs`, `common.rs`, `reader.rs`, `rw.rs`, `graphql.rs`)
- `mise.toml` (`[tasks.run]` -> `cargo run --bin soko-server`)
- `README.md`, `console/src/components/AccessKeys.tsx`
- Active design specifications: `design-docs/specs/architecture.md`, `design-docs/specs/command.md`, `design-docs/specs/design-soko-client.md`, `design-docs/specs/design-gui-auth-adapters.md`, `design-docs/specs/design-storage-engine.md`, `design-docs/specs/notes.md`
- Server tests referencing `CARGO_BIN_EXE_soko` and `.with_file_name("soko-client")` -> `CARGO_BIN_EXE_soko-server` and `.with_file_name("soko")` / `"soko-reader"`
- Client tests referencing `CARGO_BIN_EXE_soko-client` -> `CARGO_BIN_EXE_soko` plus new `CARGO_BIN_EXE_soko-reader` test suites

### Module Size & Rollout Constraints

- Keep every touched Rust source file strictly under `1000` lines:
  - `crates/soko-server/src/server.rs` is currently `996` lines; keep GraphQL handling in dedicated `crates/soko-server/src/graphql/` submodules (`mod.rs`, `schema.rs`, `executor.rs`, `resolvers.rs`) and keep `server.rs` under `1000` lines (extracting server startup/listener helpers if needed).
  - Split `crates/soko-client/src/cli.rs` (currently `707` lines) into `crates/soko-client/src/cli/` submodules so `soko` and `soko-reader` share read/formatting logic cleanly without duplicating code or exceeding `1000` lines.
- All Git commits stay local only (`gitPush: false`), adhere to the Git Email Privacy Gate, and omit AI tool attribution.

---

## 8. Verification Strategy

1. **Unit tests (`soko-s3-core`)**:
   - Lexer/parser edge cases (comments, block strings, aliases, fragments, directives, variables, unicode escapes, complexity limits) and `UInt64` literal/variable validation.
   - Adversarial `validate_read_only_document` bypass tests (comment-prefixed mutations, whitespace/newline obfuscation, multi-operation query+mutation with `operationName` pointing to query, subscriptions, strings containing `"mutation"`).
2. **Server integration tests (`soko-server`)**:
   - All Query operations (`buckets`, `bucket`, `objects`, `headObject`, `object` with `UTF8`/`BASE64`, `UInt64` `offset`/`length` slicing, selection-aware metadata-only reads) and Mutation operations (`createBucket`, `deleteBucket`, `putObject`, `deleteObject`) over both native and mounted adapter buckets.
   - **Structural vs runtime operation-wide budget tests**:
     - **Structural pre-execution test**: a 256-root-alias query fails **before resolution** with HTTP `400 VALIDATION_ERROR` under `MAX_GRAPHQL_ROOT_FIELDS = 32` (zero storage reads).
     - **Runtime raw-content budget test (`<= 32` root fields)**: two `3 MiB` `object` aliases (or fragment-spread aliases) against the default `4 MiB` `remaining_content_bytes` budget admit only the first read; the second alias fails pre-read with `PAYLOAD_TOO_LARGE` (zero second disk read).
     - **Escape-heavy UTF-8 pre-allocation cutoff + non-refundable raw charge test**: a `4 MiB` `U+0000` `UTF8` slice paired with a second alias permanently charges `4 MiB` of `remaining_content_bytes`, fails pre-allocation with `PAYLOAD_TOO_LARGE` without allocating a `24+ MiB` JSON string, and forces the second alias to fail pre-read with `PAYLOAD_TOO_LARGE` (zero second disk read because the raw charge is never refunded).
     - **Runtime list-item budget test (`<= 32` root fields)**: 3 aliases of `objects(maxKeys: 1000)` on a 1,000+ object bucket cut off with `PAYLOAD_TOO_LARGE` at `max_list_items = 2_000`.
     - **Permitted baseline tests**: a full-limit `4 MiB` `BASE64` single slice (including `4 MiB` of `U+0000` bytes) and ordinary metadata-only queries (not selecting `content`) succeed cleanly.
   - **Pre-publication S3/HTTP validation & round-trip tests**:
     - Reject invalid bucket names (`"Photos"`), dot-segment keys (`"a/../b"`), newline/CTL-bearing `contentType` or `userMeta` values, and oversized `contentType` (`> 256` bytes, e.g., `257` bytes and a `1 MiB` MIME parameter) with `BAD_USER_INPUT` and zero storage/SQLite mutation.
     - Valid GraphQL `putObject` with `contentType` at the exact `256`-byte boundary and valid `userMeta` (within `64` entries / `2,048` bytes) round-trips cleanly through S3 `HEAD` and `GET` via `soko-client` (both Hyper and plaintext `sendfile` paths) with identical headers, `ETag`, and payload bytes.
   - **Wide `UInt64` scalar & overflow tests**:
     - Variable-based `object` slice using `$offset: UInt64 = 2147483648` (`> i32::MAX`) round-trips exact `size`, `byteLength`, and slice bytes; checked `u64` overflow (`offset = u64::MAX, length = 1`) returns `RANGE_NOT_SATISFIABLE`; negative (`-1`), fractional (`1.5`), string (`"123"`), and `Int`-typed variables on `UInt64` arguments are rejected.
   - **Decoded vs HTTP body cap boundary tests**:
     - Escape-heavy 3 MiB UTF-8 payload (3 MiB of `\n`) sent with `encoding: UTF8` exceeds `max_http_body_bytes` and returns HTTP `413 PAYLOAD_TOO_LARGE` without publishing any object.
     - Same exact 3 MiB of `\n` sent with `encoding: BASE64` succeeds and persists all `3,145,728` newline bytes losslessly.
     - Decoded payload exceeding `graphql_max_object_bytes` (e.g., `graphql_max_object_bytes + 1` bytes via `BASE64` or `UTF8`) returns `PAYLOAD_TOO_LARGE` / `413` with zero mutation.
   - **Auth, provenance, and S3 non-collision tests**:
     - Static keys and `soko-auth` SQLite dynamic keys: anonymous public-read vs anonymous mutation rejection (`403`), read-only key (`read,list`) mutation rejection (`403`), bucket-scoped key out-of-scope query/mutation rejection (`FORBIDDEN`), anti-oracle authorization before `404`/`null`, and cross-bucket derivative provenance enforcement in `headObject`/`object`/`objects`.
     - S3 non-collision test: creating and operating on an S3 bucket literally named `graphql` alongside `POST /graphql`.
3. **Client SDK & CLI E2E tests (`soko-client` + `soko-server`)**:
   - Workspace binary target check (`cargo metadata --no-deps --format-version 1`) confirming workspace `bin` targets are strictly `["soko-server", "soko", "soko-reader"]` and that the legacy `soko-client` binary target is absent (while `soko-client` library crate remains present).
   - `soko` binary: full S3 + GraphQL read/write workflows (`gql buckets`, `gql create-bucket`, `gql put` with `--data`/`--file` and explicit `--encoding utf8|base64`, `gql head`, `gql get`, `gql ls`, `gql delete`, `gql delete-bucket`, `gql query`, `gql mutate` with `--variables`).
   - `soko-reader` binary: verifies all S3 read + GraphQL read + `gql query` workflows succeed, AND verifies exit code `2` with zero network traffic when attempting `put`, `rm`, `mb`, `rb`, `presign --method PUT`, `presign --method DELETE`, `gql create-bucket`, `gql delete-bucket`, `gql put`, `gql delete`, `gql mutate`, or `gql query` with raw mutation/subscription/multi-operation documents.
   - `soko-server` binary CLI tests (`serve`, `bucket`, `key`, `user`, `compact`, `gc`, `verify`, `--graphql-max-object-bytes` bounds validation).

---

## References

- [Architecture Design](./architecture.md)
- [CLI Command Design](./command.md)
- [soko-client Design](./design-soko-client.md)
- [Web GUI, SQLite Auth & Storage Adapters Design](./design-gui-auth-adapters.md)
- [Storage Engine Design](./design-storage-engine.md)
- [Design Notes & Research](./notes.md)
