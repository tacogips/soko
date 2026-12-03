# Audit Plan 2: `soko-s3-core` Protocol, SigV4, Routing, Range, Conditional & XML Hardening

**Plan ID**: `audit-plan-2-s3-core-hardening`
**Wave**: 2 (Depends on `audit-plan-0-deps-foundation`; runs in parallel with `audit-plan-3-storage-hardening`)
**Status**: In Progress
**Design Reference**: `design-docs/specs/design-soko-client.md#layer-1-soko-s3-core-sans-io`, `design-docs/specs/architecture.md#layer-breakdown`, `design-docs/specs/design-storage-engine.md#http-boundary-range--conditional-evaluation`
**Created**: 2026-12-03
**Last Updated**: 2026-12-03

---

## Intent and Repository Context

Fix all audited Sans I/O protocol, SigV4, routing, RFC 9110 `Range` & conditional parsing, strict XML 1.0 codec, and client range-coalescing gaps in `crates/soko-s3-core/` while keeping `#![forbid(unsafe_code)]`, zero async runtime dependencies, and full compatibility with Plan 0's locked `quick-xml >= 0.41` dependency. Pin clean public helper signatures consumed by Plans 4 (`soko-server`) and 5 (`soko-client`) in Wave 3.

### Non-Goals
- Do **not** modify `Cargo.toml`, `Cargo.lock`, or `crates/soko-s3-core/Cargo.toml` (all manifests are read-only after Plan 0).
- Do **not** touch `crates/soko-storage/`, `crates/soko-server/` (except the narrow coordinated `ListObjectsV2Result` caller update in `crates/soko-server/src/ops_bucket.rs` authorized by Amendment 2026-12-03 round 1), `crates/soko-client/`, `verification/*.lean`, or `design-docs/`.
- Do **not** add any async runtime dependency or `unsafe` code.

---

## Ownership & Worker Hygiene

- **Exclusive `writePaths`**:
  - `crates/soko-s3-core/src/auth.rs`
  - `crates/soko-s3-core/src/conditional.rs`
  - `crates/soko-s3-core/src/protocol.rs`
  - `crates/soko-s3-core/src/range.rs`
  - `crates/soko-s3-core/src/range_plan.rs`
  - `crates/soko-s3-core/src/sigv4.rs`
  - `crates/soko-s3-core/src/types.rs`
  - `crates/soko-s3-core/src/xml.rs`
  - `crates/soko-s3-core/src/xml_tree.rs`
  - `crates/soko-s3-core/tests/sigv4_and_xml.rs`
  - `crates/soko-s3-core/tests/xml_parser_invariants.rs`
  - `crates/soko-s3-core/tests/audit_regressions.rs`
  - `crates/soko-server/src/ops_bucket.rs`
  - `impl-plans/active/audit-plan-2-s3-core-hardening.md`
- **`sharedPaths`**: `[]`
- **`artifactRoots`**: `[]`
- Re-read each owned file before editing; run Cargo with `--locked` and external `CARGO_TARGET_DIR`/`CARGO_BUILD_BUILD_DIR`/`RUSTC_WRAPPER=`; keep every `.rs` file strictly `< 1000` lines; update only this plan's progress log.

---

## Target Files and Exact Contracts

### 1. Domain Types & HTTP-Date Parsing (`crates/soko-s3-core/src/types.rs`)
- Imitate `BucketName::new` and `Timestamp::parse_http_date` in `crates/soko-s3-core/src/types.rs`.
- `BucketName::new`: enforce S3 DNS label boundaries by rejecting `"-."` and `".-"` inside bucket names (in addition to existing `3..=63`, lowercase alphanumeric/`-`/`.`, no `..`, no leading/trailing `-`/`.`, no IPv4 literal).
- `Timestamp::parse_http_date`: support all three RFC 9110 §5.6.7 HTTP-date formats:
  1. IMF-fixdate (`Sun, 06 Nov 1994 08:49:37 GMT`),
  2. obsolete RFC 850 (`Sunday, 06-Nov-94 08:49:37 GMT`, mapping 2-digit years per RFC 9110 §5.6.7 / POSIX pivot window),
  3. ANSI C's `asctime()` (`Sun Nov  6 08:49:37 1994` / `Sun Nov 16 08:49:37 1994`).
- `EndpointConfig` (`types.rs:199` currently defines public fields with no constructor): add `pub fn validate(&self) -> Result<(), CoreError>` (and optional `EndpointConfig::new`) enforcing `http`/`https` scheme case-insensitively, rejecting userinfo (`@` in authority -> `CoreError::InvalidValue`), and validating DNS/IPv4/bracketed IPv6 host + optional port cleanly; call `endpoint.validate()` from `S3Protocol::build_head` (`protocol.rs`) and `sigv4::presign_url` (`sigv4.rs`).

### 2. AWS Signature V4 & Streaming Verifier (`crates/soko-s3-core/src/sigv4.rs`)
- Imitate `canonical_query`, `presign_url`, `verify_request`, and `StreamingSigV4Verifier::feed` in `crates/soko-s3-core/src/sigv4.rs`.
- `canonical_query`: ignore empty query strings (`?`) and empty `&` segments cleanly rather than emitting `"="`.
- `presign_url` & `verify_request` (query-auth path):
  - Canonical Request `HashedPayload` for presigned URLs is **always** `"UNSIGNED-PAYLOAD"` per AWS S3 SigV4 — even when an `x-amz-content-sha256` header is also present on the request (which still participates in `SignedHeaders` if signed and is verified independently against the body by the server).
  - Reject duplicate `X-Amz-Algorithm` / query-auth parameters (`X-Amz-Credential`, `X-Amz-Date`, `X-Amz-Expires`, `X-Amz-SignedHeaders`, `X-Amz-Signature`, `X-Amz-Security-Token`) AND reject mixed query-auth + `Authorization` header auth with `403 AuthorizationQueryParametersError`.
  - Validate `X-Amz-Expires` as a strictly unsigned ASCII decimal integer (no leading `+`, whitespace, or sign) in `1..=604800` on both signer (`presign_url`) and verifier (`verify_request`).
- `StreamingSigV4Verifier`: define `pub const MAX_STREAMING_CHUNK_BYTES: usize = 16 * 1024 * 1024;` and enforce that any declared chunk size `> MAX_STREAMING_CHUNK_BYTES` is rejected immediately with `400 InvalidRequest` before buffering chunk payload bytes.

### 3. Routing, IPv6-Safe Host Validation & Strict Subresource Dispatch (`crates/soko-s3-core/src/auth.rs`)
- Imitate `resolve_route` and `bad_route` in `crates/soko-s3-core/src/auth.rs:137-321`.
- Export a reusable RFC 9112 §3.2 / RFC 3986 host-authority validator (consumed by Plan 4 in `soko-server`):
```rust
/// Validates a single HTTP Host / :authority value (DNS, IPv4, or bracketed IPv6,
/// with optional valid u16 port) and returns the lowercased host without port.
pub fn parse_valid_host_header(raw: &str) -> Result<String, S3Error>
```
  - Reject empty value, embedded whitespace/CR/LF/userinfo/path, unclosed `[` or malformed IPv6 literal, trailing `:` with empty port, leading `+` on port, or non-`u16` port.
  - Strip optional `:port` cleanly for both DNS/IPv4 (`example.com:9000` -> `example.com`) and bracketed IPv6 (`[::1]:9000` -> `[::1]`).
- `resolve_route`:
  - Permit an absent `Host` header (preserving HTTP/1.0 and existing `crates/soko-s3-core/tests/protocol_invariants.rs:146,400`; mandatory HTTP/1.1 `Host` is enforced by `soko-server` in Plan 4), while rejecting **any** duplicate `Host` header (including two identical same-value `Host` headers) and validating `Host` via `parse_valid_host_header` whenever a `Host` header or URI authority is present.
  - Never percent-decode virtual-host bucket labels extracted from `Host`.
  - Reject `.` and `..` path segments **after** percent-decoding on BOTH request paths AND `x-amz-copy-source` (stripping at most one leading `/` from `x-amz-copy-source` before splitting `<bucket>/<key>`).
  - Strictly reject unsupported or conflicting S3 query subresources and duplicate control query parameters (`400 InvalidRequest` or `501 NotImplemented`), never falling through to `DeleteBucket`, `CreateBucket`, `PutObject`, `DeleteObject`, `UploadPart`, or `ListObjectsV2`:
    - Unsupported subresources: `?acl`, `?policy`, `?lifecycle`, `?cors`, `?tagging`, `?versioning`, `?location`, `?list-type=1` (any `list-type != 2`).
    - Conflicting multipart/copy params: `PUT` with `?partNumber` without `uploadId`; `POST` with both `uploads` and `uploadId`; `PUT` combining `uploadId` + `x-amz-copy-source` (`UploadPartCopy` -> `501 NotImplemented`).
    - Duplicate control query parameters (`list-type`, `prefix`, `delimiter`, `max-keys`, `continuation-token`, `start-after`, `uploadId`, `partNumber`, `uploads`, `delete`).
  - Parse `max-keys` and `partNumber` strictly as unsigned ASCII decimal integers (no leading `+`), clamping `max-keys` to `<= 1000`.

### 4. RFC 9110 `Range` Overflow Alignment (`crates/soko-s3-core/src/range.rs`)
- Imitate `parse_range_header` in `crates/soko-s3-core/src/range.rs:32-69`.
- Align `u64` decimal overflow with RFC 9110 §14.1.2 and `verification/ByteRange.lean`:
  - `bytes=<first>-<last>` where `<first>` parses as `u64` and all-digit `<last>` overflows `u64` -> clamp `<last>` to `u64::MAX` (`RangeHeaderParse::Valid(RangeSpec::Closed { first, last: u64::MAX })`).
  - `bytes=-<suffix>` where all-digit `<suffix>` overflows `u64` -> clamp `<suffix>` to `u64::MAX` (`RangeHeaderParse::Valid(RangeSpec::Suffix { count: u64::MAX })`).
  - `bytes=<first>-` or `bytes=<first>-<last>` where all-digit `<first>` overflows `u64` -> keep `RangeHeaderParse::UnsatisfiableSyntax` (`416`), preserving `crates/soko-s3-core/tests/protocol_invariants.rs:29`.

### 5. RFC 9110 Conditional Header Parsers (`crates/soko-s3-core/src/conditional.rs`)
- Add pure, reusable RFC 9110 parsers (consumed by Plan 4 in `soko-server/src/ops_object.rs`):
```rust
pub fn parse_etag_list(raw: &str) -> Result<ETagListCondition, CoreError>
pub fn parse_if_range(raw: &str) -> Result<IfRangeHeader, CoreError>
```
- `parse_etag_list`: handles `*` (wildcard), comma-separated strong and weak (`W/"..."`) ETags preserving commas inside double-quoted opaque tags, and rejects malformed/unterminated quotes or trailing garbage.
- `parse_if_range`: parses either a single entity-tag (`ETag::parse`, strong or weak) or any of the three RFC 9110 §5.6.7 HTTP-date formats via `Timestamp::parse_http_date`.

### 6. Protocol Headers, Range Coalescing & Chunk Validation (`crates/soko-s3-core/src/protocol.rs`, `crates/soko-s3-core/src/range_plan.rs`)
- `protocol.rs` (`S3Protocol::parse_get_head`): reject duplicate `content-length`, `etag`, or `last-modified` headers cleanly (instead of silently taking the first value).
- `range_plan.rs`:
  - Implement `Default` for `CoalesceConfig`: `gap_bytes: 64 * 1024`, `max_merged_span_bytes: 8 * 1024 * 1024`, `max_overfetch_bytes: 256 * 1024`.
  - In `plan_coalesced_ranges`: when `last <= span.last` (the interval is fully contained inside the current merged span), **always** merge into the existing span (adds `0` span growth and `0` overfetch, even if `span` already equals `max_merged_span_bytes`).
  - In `validate_range_chunk`: trim HTTP OWS (`' '` / `'\t'`) and match the `"bytes "` unit case-insensitively (`bytes`, `BYTES`, `Bytes`) in `Content-Range` while preserving strict `206`, exact `first-last/total`, strong `ETag`, and duplicate-header rejection.

### 7. Strict XML 1.0 Codecs (`crates/soko-s3-core/src/xml_tree.rs`, `crates/soko-s3-core/src/xml.rs`)
- `xml_tree.rs`:
  - Enforce `const MAX_XML_NODES: usize = 65_536;` alongside `MAX_XML_DEPTH = 64`.
  - Validate outside-root whitespace strictly against XML 1.0 §2.3 `S` (`' '`, `'\t'`, `'\r'`, `'\n'`), rejecting non-ASCII Unicode whitespace outside root.
  - Reject duplicate scalar child elements and nested child elements inside leaf text fields (provide a strict leaf helper e.g. `Node::leaf_value` checking `children.is_empty()` and unique count `== 1`).
- `xml.rs` & `crates/soko-s3-core/tests/xml_parser_invariants.rs`:
  - Enforce `DeleteObjects` `1..=1000` keys and `CompleteMultipartUpload` `1..=10000` non-empty parts.
  - Update `crates/soko-s3-core/tests/xml_parser_invariants.rs:70` (`at_limit` depth-64 fixture) to include a valid `<Object><Key>k</Key></Object>` entry inside `<Delete>` so it continues testing `MAX_XML_DEPTH = 64` while satisfying the `1..=1000` key count contract.
  - `ListObjectsV2Result`, `encode_list_objects_v2_xml`, and `parse_list_objects_v2_xml` (updated per Amendment 2026-12-03 round 1): expose `pub start_after: Option<String>` and `pub continuation_token: Option<String>` on `ListObjectsV2Result`; emit `<StartAfter>` / `<ContinuationToken>` in `encode_list_objects_v2_xml` when `Some`; support optional `<Prefix>`, multiple sibling `<Prefix>` elements under `<CommonPrefixes>`, and `<EncodingType>url</EncodingType>` URL-decoding of `<Key>`, `<Prefix>`, `<StartAfter>`, `<ContinuationToken>`, `<NextContinuationToken>`, and `<CommonPrefixes><Prefix>` (note S3 `url` encoding treats `+` as space per AWS S3 `encoding-type=url` alongside percent-decoding); update the two existing struct literals in `crates/soko-s3-core/tests/sigv4_and_xml.rs` (lines 359, 441) and the single server caller in `crates/soko-server/src/ops_bucket.rs` (line 64, passing `start_after: options.start_after.clone()` and `continuation_token: options.continuation_token.clone()`).
  - Add helper to detect S3's embedded `<Error>` XML body inside an HTTP `200` `CompleteMultipartUpload` response:
```rust
/// Parses CompleteMultipartUpload XML on HTTP 200, returning Err(S3Error) if the body is an embedded <Error>.
pub fn parse_complete_multipart_result_or_error_xml(input: &str) -> Result<CompleteMultipartResult, S3Error>
```

---

## Key Pitfalls & Constraints

- **Backwards Compatibility of Existing Symbols**: Keep existing public signatures (`authorize_server`, `resolve_route`, `parse_range_header`, `resolve_range`, `eval_conditional`, `eval_if_range`, `plan_range_chunks`, `plan_coalesced_ranges`, `validate_range_chunk`, `parse_complete_multipart_result_xml`) compatible for Plans 4 and 5; add new helpers additively.
- **Line-Count Discipline**: Put all new regression tests in `crates/soko-s3-core/tests/audit_regressions.rs` (do not push `sigv4_and_xml.rs` [737 lines] or `sigv4.rs` [726 lines] near 1000 lines).

---

## Required Test Cases (`crates/soko-s3-core/tests/audit_regressions.rs`)

- `BucketName::new("a-.b")` and `BucketName::new("a.-b")` -> `Err(CoreError::InvalidValue)`.
- `Timestamp::parse_http_date` on IMF-fixdate, RFC 850, and `asctime()` -> all parse to exact Unix seconds; invalid dates fail.
- `EndpointConfig` with `http://user:pass@127.0.0.1:9000` -> rejected; `http://[::1]:9000` -> accepted.
- Presigned URL with extra `x-amz-content-sha256` header -> canonical request still hashes `"UNSIGNED-PAYLOAD"`; duplicate `X-Amz-Algorithm`, mixed query+header auth, or `X-Amz-Expires=+60` -> `403 AuthorizationQueryParametersError`.
- Empty query `?` and empty `&` segments (`/?a=1&&b=2`) -> canonicalizes without `"="`.
- `StreamingSigV4Verifier` declared chunk size `> 16 MiB` -> immediate `400 InvalidRequest`.
- `parse_valid_host_header` on `[::1]:9000`, `example.com:80`, empty, bad port `example:99999`, `example:+80`, trailing `example:` -> valid stripped host or `400`.
- `resolve_route` with duplicate identical `Host`, percent-encoded `%2e%2e` path or `x-amz-copy-source`, unsupported subresources (`?acl`, `?policy`, `?list-type=1`), `PUT ?partNumber=1` without `uploadId`, `POST ?uploads&uploadId=x`, `UploadPartCopy` (`uploadId` + `x-amz-copy-source`), duplicate control params, `max-keys=+5` -> rejected (`400`/`501`).
- `parse_range_header`: `bytes=0-99999999999999999999999999` -> `Valid(Closed { first: 0, last: u64::MAX })` resolving to `206` on non-empty and `416` on empty; `bytes=-99999999999999999999999999` -> `Valid(Suffix { count: u64::MAX })`; `bytes=99999999999999999999999999-` -> `UnsatisfiableSyntax`.
- `parse_etag_list` (quoted comma `"a,b"`, weak `W/"v"`, `*`, malformed) and `parse_if_range` (strong/weak ETag, IMF/RFC850/asctime dates).
- `S3Protocol::parse_get_head` with duplicate `content-length` / `etag` / `last-modified` -> rejected.
- `plan_coalesced_ranges` with a contained interval inside a span already at `max_merged_span_bytes` -> merges into existing span with `0` extra fetches.
- `validate_range_chunk` with `Content-Range: BYTES 0-3/8` + OWS -> accepted; duplicate `Content-Range` or wrong status `200` -> rejected.
- XML parser: `> 65_536` nodes -> rejected; non-ASCII whitespace outside root -> rejected; nested element in leaf -> rejected; `DeleteObjects` `0` or `1001` keys -> rejected; `CompleteMultipartUpload` `0` parts -> rejected; `ListObjectsV2` missing `<Prefix>`, multiple `<Prefix>` in `<CommonPrefixes>`, `<EncodingType>url</EncodingType>` decoding -> parsed accurately; `parse_complete_multipart_result_or_error_xml` on HTTP `200` `<Error>` body -> returns `Err(S3Error)`.

---

## Verification Commands

```bash
CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-audit-plan-2 CARGO_BUILD_BUILD_DIR=/tmp/soko-audit-plan-2 RUSTC_WRAPPER= NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run --locked -p soko-s3-core
CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-audit-plan-2 CARGO_BUILD_BUILD_DIR=/tmp/soko-audit-plan-2 RUSTC_WRAPPER= cargo clippy --locked -p soko-s3-core --all-targets -- -D warnings
CARGO_TERM_QUIET=true mise exec -- rustfmt --edition 2024 --check crates/soko-s3-core/src/*.rs crates/soko-s3-core/tests/sigv4_and_xml.rs crates/soko-s3-core/tests/xml_parser_invariants.rs crates/soko-s3-core/tests/audit_regressions.rs crates/soko-server/src/ops_bucket.rs
test "$(wc -l < crates/soko-s3-core/tests/sigv4_and_xml.rs)" -lt 1000
```

---

## Completion Criteria

- [x] All `soko-s3-core` fixes implemented with zero `unsafe` and zero async dependencies (including `ListObjectsV2Result::{start_after, continuation_token}` and coordinated caller updates in `sigv4_and_xml.rs` and `ops_bucket.rs`)
- [x] All regression cases added in `crates/soko-s3-core/tests/audit_regressions.rs`
- [x] `cargo nextest run --locked -p soko-s3-core` passes (`0` failed, `0` skipped)
- [x] `cargo clippy --locked -p soko-s3-core --all-targets -- -D warnings` exits `0`
- [x] Owned files pass `rustfmt --edition 2024 --check` and stay strictly `< 1000` lines

---

## Amendment 2026-12-03 (blocked-wave-scope-or-contract, round 1)

- **Blocker Resolved**: `ListObjectsV2Result` in `crates/soko-s3-core/src/xml.rs` had no `start_after` or `continuation_token` fields, forcing `parse_list_objects_v2_xml` to discard validated/decoded `<StartAfter>` and `<ContinuationToken>` values because the two existing struct-literal callers (`crates/soko-s3-core/tests/sigv4_and_xml.rs` and `crates/soko-server/src/ops_bucket.rs`) were outside this plan's original `writePaths`.
- **Decision & Contract**:
  1. Authorize exact extra repository paths in this plan's `writePaths`:
     - `crates/soko-s3-core/tests/sigv4_and_xml.rs` (currently 737 lines; owned by no other plan)
     - `crates/soko-server/src/ops_bucket.rs` (currently 120 lines; owned by no other plan across Waves 2–4, including Plan 4)
  2. Extend `soko_s3_core::xml::ListObjectsV2Result` (`crates/soko-s3-core/src/xml.rs:172`) with:
```rust
pub struct ListObjectsV2Result {
    pub name: String,
    pub prefix: String,
    pub start_after: Option<String>,
    pub continuation_token: Option<String>,
    pub max_keys: u32,
    pub is_truncated: bool,
    pub next_continuation_token: Option<String>,
    pub contents: Vec<ObjectItem>,
    pub common_prefixes: Vec<String>,
}
```
  3. Update `encode_list_objects_v2_xml` (`crates/soko-s3-core/src/xml.rs:255`) to emit `<StartAfter>` when `result.start_after` is `Some` and `<ContinuationToken>` when `result.continuation_token` is `Some` (omitting either element when `None`, validated through `checked_xml`).
  4. Update `parse_list_objects_v2_xml` (`crates/soko-s3-core/src/xml.rs:323`) to populate `start_after` and `continuation_token` with the validated and URL-decoded (`EncodingType=url`) `Option<String>` values instead of discarding them.
  5. Update the two struct literals in `crates/soko-s3-core/tests/sigv4_and_xml.rs` (lines 359 and 441) and the single struct literal in `crates/soko-server/src/ops_bucket.rs` (lines 31 and 64, cloning `options.start_after` and `options.continuation_token` before moving `options` into `spawn_blocking` and assigning them on `ListObjectsV2Result`). Do not add new tests to `sigv4_and_xml.rs` and do not make unrelated edits to `ops_bucket.rs`.
  6. Add regression assertions in `crates/soko-s3-core/tests/audit_regressions.rs` verifying that `parse_list_objects_v2_xml` with `<EncodingType>url</EncodingType>` returns decoded `start_after` and `continuation_token` on `ListObjectsV2Result`, and that `encode_list_objects_v2_xml` round-trips `Some(...)` and omits `None`.
- **Same-Wave Safety & Verification Scope**: Workspace-wide `rg ListObjectsV2Result crates/` confirms no other struct literals exist in any crate. Neither added path overlaps with Wave 2 sibling `audit-plan-3-storage-hardening` or Wave 3/4 plans (`audit-plan-4`, `audit-plan-5`, `audit-plan-6`). Per-plan compilation/tests remain scoped to `-p soko-s3-core` during Wave 2 (while sibling Plan 3 edits `soko-storage`), with `rustfmt --edition 2024 --check` covering both added files; full `soko-server` build/test verification runs at reconciliation/integration review and Wave 3 Plan 4.

## Progress Log

### Session: 2026-12-03
- **Status**: Planned (ready for Wave 2 execution after Plan 0).

### Session: 2026-12-03 — implementation
- Implemented protocol, signature, routing, range, conditional, endpoint, and XML hardening; regression and verification outcomes are recorded in plan-local evidence.
- Completion criteria remain pending final-source verification and review.

- Final-source verification: nextest 49 passed, 0 failed, 0 skipped; clippy and rustfmt exited 0. Logs: `tmp/full-spec-impl-lean-audit-20261203-1/audit-plan-2-s3-core-hardening/verification/*-final-2.log`.
- Open ownership issue: `ListObjectsV2Result` has no fields for decoded `StartAfter` and `ContinuationToken`; exposing them requires migrating struct literals in `crates/soko-server/src/ops_bucket.rs` and `crates/soko-s3-core/tests/sigv4_and_xml.rs`, outside this plan’s write scope. Values are currently validated then discarded.

### Session: 2026-12-03 — amended scope implementation
- Resolved the earlier ownership issue using the authorized caller paths: listing fields are exposed, encoded, decoded, and covered by regression assertions.
- Current shared-tree verification: 49 tests passed, none failed or skipped; clippy, rustfmt, and owned-file line limits passed. Logs: `tmp/full-spec-impl-lean-audit-20261203-1/audit-plan-2-s3-core-hardening/verification/*-redispatch-1.log`.
- Formal review and server integration verification remain downstream.

### Session: 2026-12-03 — test integrity repairs
- TEST-INTEGRITY-PLAN2-001: depth-65 start and empty-element fixtures contain a valid object and assert the XML parser error; depth-64 remains accepted.
- TEST-INTEGRITY-PLAN2-002: added containment coverage for a span exceeding the configured maximum, preserving existing checks.
- Shared-tree nextest passed 49 tests with 0 failures and 0 skipped; clippy, rustfmt, and line-count checks exited 0. Logs: `tmp/full-spec-impl-lean-audit-20261203-1/audit-plan-2-s3-core-hardening/verification/*-integrity-repair-1.log`. Independent review remains pending.
