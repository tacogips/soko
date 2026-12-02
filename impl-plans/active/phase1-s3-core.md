# Phase 1 `soko-s3-core` (Sans I/O Protocol Core) Implementation Plan

**Plan ID**: `phase1-s3-core`
**Status**: Ready
**Design Reference**: `design-docs/specs/architecture.md#layer-breakdown`, `design-docs/specs/design-soko-client.md#layer-1-soko-s3-core-sans-io`, `design-docs/specs/design-storage-engine.md#http-boundary-range--conditional-evaluation`
**Created**: 2026-12-02
**Last Updated**: 2026-12-02

---

## Design Document Reference

**Sources**: `design-docs/specs/architecture.md`, `design-docs/specs/design-soko-client.md`, `design-docs/specs/design-storage-engine.md`, `verification/ByteRange.lean`, `verification/Conditional.lean`, `verification/AuthCapability.lean`, `verification/ClientRangePlan.lean`

### Intent & Context
Implement the runtime-agnostic, zero-I/O, `#![forbid(unsafe_code)]` protocol crate `soko-s3-core` shared by both `soko-server` and `soko-client`. Pin all public types and decision functions so Wave 3 (`phase1-server` and `phase1-client`) can compile and test in parallel against a single authoritative protocol contract.

### Scope
**Included**:
- Validated domain types (`BucketName`, `ObjectKey`, `ETag`, `Timestamp`, `Credentials`, `EndpointConfig`, `Capabilities`, `BucketScope`, `S3Op`, `KeyEntry`), runtime-neutral HTTP head types, error types, `RetryClass`.
- RFC 9110 single-range `Range` parser & resolver (`ByteRange.lean`).
- RFC 9110 conditional evaluator (`Conditional.lean`) + `If-Range` (`DESIGN-004`).
- Coarse capability auth (`AuthCapability.lean`) + path-style/virtual-host routing + S3 op dispatch matrix.
- AWS SigV4 header signing/verification (`±900s` skew), presigned URL generation/verification (`X-Amz-Expires` `1..=604800s`, `DESIGN-003`), streaming SigV4 chunk signature verifier, bodyless vs body-carrying `UNSIGNED-PAYLOAD` policy.
- S3 XML codecs (including embedded HTTP `200 <Error>` on `CompleteMultipartUpload`) and bodyless `HEAD` error classifier (`DESIGN-005`).
- Client range tiling, bounded range coalescing, and strict `206` chunk validation (`ClientRangePlan.lean`).
- Unit & `proptest` tests verifying Lean boundary obligations and official AWS SigV4 test vectors.

**Excluded (Non-Goals)**:
- Any async runtime, socket I/O, disk I/O, or streaming body ownership.
- Multi-range `multipart/byteranges` (ignored -> `200` full object in Phase 1).
- AWS IAM policy evaluation or per-object ACLs.

---

## Modules & Pinned Contracts

Keep every `.rs` file under 1000 lines; follow `.claude/skills/rust-coding-standards/SKILL.md` (newtypes, `#[must_use]`, `#[non_exhaustive]`, no `.unwrap()`/`.expect()` in production).

### 1. `crates/soko-s3-core/src/types.rs`
```rust
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct BucketName(String); // 3..=63 chars, [a-z0-9.-], start/end alnum, no "..", not IPv4

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct ObjectKey(String); // non-empty UTF-8, <= 1024 bytes

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ETag { pub weak: bool, pub opaque_tag: String } // formats as W/"..." or "..."

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub struct Timestamp(pub i64); // Unix seconds; formats/parses ISO8601 basic YYYYMMDDTHHMMSSZ & RFC 9110 IMF-fixdate

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Credentials { pub access_key_id: String, pub secret_access_key: String, pub session_token: Option<String> }

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AddressingMode { PathStyle, VirtualHost }

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EndpointConfig { pub endpoint_url: String, pub region: String, pub addressing: AddressingMode }

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Capabilities { pub can_read: bool, pub can_write: bool, pub can_delete: bool, pub can_list: bool, pub can_admin: bool }

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BucketScope { All, AllowList(Vec<String>) }

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KeyEntry { pub access_key_id: String, pub secret_access_key: String, pub caps: Capabilities, pub scope: BucketScope }

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum S3Op { GetObject, HeadObject, HeadBucket, PutObject, CopyObject, MultipartUpload, DeleteObject, ListObjects, ListBuckets, CreateBucket, DeleteBucket }

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HttpRequestHead { pub method: http::Method, pub uri: String, pub headers: Vec<(String, String)> }

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HttpResponseHead { pub status: u16, pub headers: Vec<(String, String)> }

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RetryClass { Retryable, NonRetryable, PreconditionChanged }
```
- Also define `CoreError` (`thiserror::Error`), `S3Error { status: u16, code: String, message: String, resource: Option<String>, request_id: Option<String> }`, `classify_retry(status: u16, code: Option<&str>) -> RetryClass`, and `ETag::parse` / `ETag::strong_eq` / `ETag::weak_eq` / `ETag::from_md5_hex` / `ETag::from_multipart_parts`.

### 2. `crates/soko-s3-core/src/range.rs` (matches `verification/ByteRange.lean`)
```rust
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RangeSpec { Closed { first: u64, last: u64 }, FromStart { first: u64 }, Suffix { count: u64 } }

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ResolvedRange { pub first: u64, pub last: u64 } // length() -> u64 = last - first + 1 (checked)

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RangeHeaderParse { Valid(RangeSpec), IgnoreMultiRange, IgnoreMalformedOrUnit, UnsatisfiableSyntax }

pub fn parse_range_header(header_val: &str) -> RangeHeaderParse;
pub fn resolve_range(spec: RangeSpec, object_size: u64) -> Option<ResolvedRange>;
pub fn format_content_range(resolved: ResolvedRange, total_size: u64) -> String;
pub fn format_unsatisfiable_range(total_size: u64) -> String;
```
- Distinguish malformed syntax / non-`bytes` unit / multi-range (return `200` full object) from valid `bytes=` syntax with overflowing integer or unsatisfiable bounds (return `416` with `Content-Range: bytes */<size>`). Use checked `u64` math everywhere.

### 3. `crates/soko-s3-core/src/conditional.rs` (matches `verification/Conditional.lean` + `DESIGN-004`)
```rust
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ETagListCondition { Wildcard, Tags(Vec<ETag>) }

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConditionalMethod { Get, Head, Put, Delete }

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConditionalOutcome { Proceed, NotModified304, PreconditionFailed412 }

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IfRangeHeader { ETag(ETag), HttpDate(Timestamp) }

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IfRangeOutcome { ApplyRange, FullObject200 }

pub fn eval_conditional(method: ConditionalMethod, current_etag: Option<&ETag>, last_modified: Option<Timestamp>, if_match: Option<&ETagListCondition>, if_unmodified_since: Option<Timestamp>, if_none_match: Option<&ETagListCondition>, if_modified_since: Option<Timestamp>) -> ConditionalOutcome;
pub fn eval_if_range(header: &IfRangeHeader, current_etag: &ETag, last_modified: Timestamp, date_is_strong: bool) -> IfRangeOutcome;
```
- **DESIGN-004 invariant**: `IfRangeHeader::HttpDate` returns `ApplyRange` ONLY when `date_is_strong == true && header_date == last_modified`. Because Phase 1 `ObjectMeta.last_modified` has 1-second resolution with concurrent overwrites, callers pass `date_is_strong = false`, yielding `IfRangeOutcome::FullObject200`. `IfRangeHeader::ETag` uses strong ETag comparison (`!a.weak && !b.weak && a.opaque_tag == b.opaque_tag`).

### 4. `crates/soko-s3-core/src/auth.rs` (matches `verification/AuthCapability.lean` + routing)
```rust
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AuthDecision { Allow, Deny403 }

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ResolvedRoute {
    ListBuckets,
    HeadBucket { bucket: BucketName },
    CreateBucket { bucket: BucketName },
    DeleteBucket { bucket: BucketName },
    ListObjectsV2 { bucket: BucketName, prefix: Option<String>, delimiter: Option<String>, max_keys: u32, continuation_token: Option<String>, start_after: Option<String> },
    DeleteObjects { bucket: BucketName },
    GetObject { bucket: BucketName, key: ObjectKey },
    HeadObject { bucket: BucketName, key: ObjectKey },
    PutObject { bucket: BucketName, key: ObjectKey },
    CopyObject { dst_bucket: BucketName, dst_key: ObjectKey, src_bucket: BucketName, src_key: ObjectKey, metadata_directive: MetadataDirective },
    DeleteObject { bucket: BucketName, key: ObjectKey },
    CreateMultipartUpload { bucket: BucketName, key: ObjectKey },
    UploadPart { bucket: BucketName, key: ObjectKey, upload_id: String, part_number: u16 },
    CompleteMultipartUpload { bucket: BucketName, key: ObjectKey, upload_id: String },
    AbortMultipartUpload { bucket: BucketName, key: ObjectKey, upload_id: String },
}

pub fn authorize_server(public_read: bool, sig_valid: bool, key: Option<&KeyEntry>, bucket: &str, op: S3Op) -> AuthDecision;
pub fn authorize_copy(src_public_read: bool, sig_valid: bool, key: Option<&KeyEntry>, src_bucket: &str, dst_bucket: &str) -> AuthDecision;
pub fn check_client_guardrail(client_caps: Capabilities, op: S3Op) -> bool;
pub fn resolve_route(head: &HttpRequestHead, virtual_host_domains: &[String]) -> Result<ResolvedRoute, S3Error>;
```
- Route as virtual-host ONLY when `Host` (minus `:port`) ends with `.<domain>` for a configured domain; otherwise path-style. Reject raw path traversal segments (`.`/`..`) that would cause SigV4/routing normalization mismatch.
- `ListBuckets`: requires valid SigV4 + `caps.can_list` (no target bucket in URI; server filters results by `BucketScope`). `DeleteObjects` maps to `S3Op::DeleteObject` (`caps.can_delete`).

### 5. `crates/soko-s3-core/src/sigv4.rs` (client + server SigV4, presigned URLs, `DESIGN-003`)
```rust
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PayloadHashMode { ExactSha256(String), UnsignedPayload, StreamingAws4HmacSha256 { content_len: u64 } }

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VerifiedAuth { pub access_key_id: String, pub payload_mode: PayloadHashMode, pub is_presigned: bool, pub seed_signature: String, pub signing_date: String, pub region: String }

pub fn sign_request(head: &mut HttpRequestHead, creds: &Credentials, region: &str, payload_mode: &PayloadHashMode, now: Timestamp) -> Result<(), CoreError>;
pub fn presign_url(endpoint: &EndpointConfig, creds: &Credentials, method: http::Method, bucket: &BucketName, key: &ObjectKey, expires_secs: u64, now: Timestamp) -> Result<String, CoreError>;
pub fn verify_request<'a, F>(head: &HttpRequestHead, expected_region: &str, now: Timestamp, allow_unsigned_body: bool, is_tls: bool, has_body_op: bool, key_lookup: F) -> Result<VerifiedAuth, S3Error>
where F: Fn(&str) -> Option<&'a KeyEntry>;
pub struct StreamingSigV4Verifier { /* chunk signature chain verifier for STREAMING-AWS4-HMAC-SHA256-PAYLOAD */ }
impl StreamingSigV4Verifier {
    pub fn new(secret_access_key: &str, signing_date: &str, region: &str, seed_signature: &str, expected_decoded_len: u64) -> Self;
    pub fn feed(&mut self, wire_chunk: &[u8]) -> Result<Vec<u8>, S3Error>;
    pub fn finish(self) -> Result<(), S3Error>; // verifies final 0-byte chunk signature and exact expected_decoded_len
}
```
- **DESIGN-003 invariants**:
  - Header-auth: require `|now.0 - x_amz_date.0| <= 900` (`±15 min`); reject outside with `403 RequestTimeTooSkewed`.
  - Presigned query-auth: require `1 <= X-Amz-Expires <= 604_800` on BOTH `presign_url` (`CoreError`) and `verify_request` (`403 AuthorizationQueryParametersError`); reject future-dated `t_signed > now + 900` (`403 RequestTimeTooSkewed`) and expired `now > t_signed + expires` (`403 AccessDenied`); accept valid URLs across `[t_signed - 900, t_signed + expires]`.
- Constant-time HMAC comparison via `subtle::ConstantTimeEq`.
- Exact RFC 3986 S3 URI encoding (`/` unencoded, all other non-unreserved bytes uppercase percent-encoded).
- Bodyless requests (`GET`/`HEAD`/`DELETE` without body, including presigned `GET`/`HEAD`): accept `UNSIGNED-PAYLOAD` and empty SHA-256 unconditionally; body-carrying requests require `ExactSha256` or `StreamingAws4HmacSha256` unless `is_tls || allow_unsigned_body`.

### 6. `crates/soko-s3-core/src/xml.rs` (XML codecs + `DESIGN-005` bodyless `HEAD` errors)
- XML serializers & parsers (strict XML escaping, no format-string injection):
  - `encode_error_xml`, `parse_error_xml`
  - `parse_head_error(head: &HttpResponseHead, bucket: Option<&str>, key: Option<&str>) -> S3Error` (**DESIGN-005**: classifies `HEAD` errors strictly from HTTP status + headers `x-amz-request-id`, never reading/expecting XML body)
  - `encode_list_buckets_xml`, `parse_list_buckets_xml`
  - `encode_list_objects_v2_xml`, `parse_list_objects_v2_xml`
  - `encode_delete_objects_request_xml`, `parse_delete_objects_request_xml`, `encode_delete_objects_result_xml`, `parse_delete_objects_result_xml`
  - `encode_copy_object_result_xml`, `parse_copy_object_result_xml`
  - `encode_create_multipart_xml`, `parse_create_multipart_xml`
  - `encode_complete_multipart_request_xml`, `parse_complete_multipart_request_xml`
  - `encode_complete_multipart_result_xml`, `parse_complete_multipart_result_xml` (checks for embedded `<Error>` even when HTTP status is `200`!)

### 7. `crates/soko-s3-core/src/range_plan.rs` (matches `verification/ClientRangePlan.lean`)
```rust
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Chunk { pub first: u64, pub last: u64 } // length() -> u64

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChunkExpectation { pub first: u64, pub last: u64, pub total_size: u64, pub etag: ETag }

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CoalesceConfig { pub gap_bytes: u64, pub max_merged_span_bytes: u64, pub max_overfetch_bytes: u64 }

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SliceMapping { pub span_index: Option<usize>, pub offset_in_span: usize, pub len: usize } // None span_index for len == 0

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CoalescedReadPlan { pub spans: Vec<Chunk>, pub mappings: Vec<SliceMapping> } // preserves exact caller order including overlaps/duplicates

pub fn plan_range_chunks(start: u64, stop: u64, chunk_size: u64) -> Vec<Chunk>;
pub fn plan_coalesced_ranges(requests: &[(u64, u64)], object_size: u64, cfg: CoalesceConfig) -> Result<CoalescedReadPlan, CoreError>;
pub fn validate_range_chunk(head: &HttpResponseHead, expected: &ChunkExpectation, received_len: u64) -> Result<(), S3Error>;
```
- `plan_coalesced_ranges` takes `(offset, len)` pairs (matching `design-soko-client.md:99`): rejects `offset.checked_add(len)` overflow or `offset + len > object_size` with `CoreError`; handles `len == 0` with `SliceMapping { span_index: None, offset_in_span: 0, len: 0 }` without emitting a fetch span; merges non-empty intervals into `spans` respecting `gap_bytes`, `max_merged_span_bytes`, and `max_overfetch_bytes`.
- `validate_range_chunk` requires status `206` (rejects unexpected `200`), exact `Content-Range: bytes first-last/total`, strong matching `ETag`, and `received_len == expected.length()`.

### 8. `crates/soko-s3-core/src/lib.rs`
- `#![forbid(unsafe_code)]`, re-exports all modules and a thin `S3Protocol` facade (`build_get_head`, `parse_get_head`, `build_head_head`, `parse_head_response`, `build_presigned_url`, `validate_range_chunk`, etc.).

---

## Pitfalls & What Not To Do

- Do NOT use `==` for HMAC signature comparison; ALWAYS use `subtle::ConstantTimeEq`.
- Do NOT apply header-auth `±15 min` skew to presigned URLs (breaks valid 1-hour URLs at `T+1800` — `DESIGN-003`).
- Do NOT treat `If-Range: <http-date>` as a match on timestamp equality alone (`DESIGN-004`).
- Do NOT expect XML bodies when parsing `HEAD` error responses (`DESIGN-005`).
- Do NOT use unchecked `u64` addition in range parsing/coalescing (`offset + len` overflow must return error/`416`).
- Do NOT touch `Cargo.toml`, `Cargo.lock`, or any file outside `crates/soko-s3-core/`.

---

## Test Cases & Verification

### Required Tests
- `crates/soko-s3-core/tests/protocol_invariants.rs`:
  - `proptest` for `resolve_range` bounds, positive length, clamping, empty/OOB/inverted/zero-suffix -> `None` (`416`), malformed/multi-range -> `200`, overflow `u64::MAX` -> `416`.
  - `eval_conditional` covering strong `If-Match` rejecting weak ETags, weak `If-None-Match` (`304` on GET/HEAD, `412` on PUT/DELETE), `*` on missing/existing, `If-None-Match` overriding `If-Modified-Since`.
  - `eval_if_range`: strong ETag match -> `ApplyRange`; weak ETag -> `FullObject200`; HTTP-date with `date_is_strong=false` (same-second overwrite case) -> `FullObject200`.
  - `authorize_server` / `authorize_copy` / `check_client_guardrail` matching every theorem in `AuthCapability.lean`, plus `resolve_route` path-style vs vhost and traversal rejection.
  - `proptest` for `plan_range_chunks` exact disjoint tiling + `plan_coalesced_ranges` preserving overlaps/duplicates/caller order + `validate_range_chunk` rejecting `200`, mismatched `Content-Range`, wrong `ETag`, wrong length.
- `crates/soko-s3-core/tests/sigv4_and_xml.rs`:
  - Official AWS SigV4 canonical request, string-to-sign, and signature test vectors (GET with query params, special UTF-8 path chars, session token).
  - Fixed-clock `DESIGN-003` tests: presigned `X-Amz-Expires=3600` accepted at `T+1800`; `X-Amz-Expires=60` rejected at `T+61`; `expires=0` and `expires=604801` rejected on signer and verifier; `t_signed > now + 900` rejected; header-auth rejected at `±901s` and accepted at `±900s`.
  - Streaming SigV4 chunk signature verification (valid multi-chunk stream + tampered chunk failure).
  - All XML codec round-trips, `CompleteMultipartUpload` HTTP `200 <Error>` detection, and `DESIGN-005` `parse_head_error` on bodyless `404`/`403`/`412`/`304`.

### Verification Commands
All Cargo/`mise` commands for this plan MUST set:
`CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-s3-core" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-s3-core/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-s3-core"`

1. `CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-s3-core" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-s3-core/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-s3-core" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p soko-s3-core` -> exits `0`, all unit and property tests pass.
2. `CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-s3-core" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-s3-core/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-s3-core" mise exec -- cargo clippy -p soko-s3-core --all-targets -- -D warnings` -> exits `0` with zero warnings.
3. `CARGO_TERM_QUIET=true CARGO_TARGET_DIR="$PWD/target/plans/phase1-s3-core" CARGO_BUILD_BUILD_DIR="$PWD/target/plans/phase1-s3-core/build" SCCACHE_DIR="$PWD/.mise/cache/sccache-plans/phase1-s3-core" mise exec -- cargo fmt -p soko-s3-core -- --check` -> exits `0`.

## Amendment 2026-12-02 (blocked-wave-scope-or-contract, round 1)

- **Blocker addressed**: Authorized isolated generated build and sccache output locations for Wave 2 parallel execution without clashing with sibling `phase1-storage` or `target/riela-runs`.
- **Decision**: Authorized per-plan `artifactRoots` (and matching `writePaths`) at `target/plans/phase1-s3-core` and `.mise/cache/sccache-plans/phase1-s3-core`, and pinned `CARGO_TARGET_DIR`, `CARGO_BUILD_BUILD_DIR`, and `SCCACHE_DIR` on all verification commands.

---

## Module Status

| Module | File Path | Status | Tests |
|--------|-----------|--------|-------|
| Domain & HTTP types | `crates/soko-s3-core/src/types.rs` | NOT_STARTED | `protocol_invariants.rs` |
| Range parser/resolver | `crates/soko-s3-core/src/range.rs` | NOT_STARTED | `protocol_invariants.rs` |
| Conditionals & If-Range | `crates/soko-s3-core/src/conditional.rs` | NOT_STARTED | `protocol_invariants.rs` |
| Auth & routing | `crates/soko-s3-core/src/auth.rs` | NOT_STARTED | `protocol_invariants.rs` |
| SigV4 & presign | `crates/soko-s3-core/src/sigv4.rs` | NOT_STARTED | `sigv4_and_xml.rs` |
| XML & HEAD errors | `crates/soko-s3-core/src/xml.rs` | NOT_STARTED | `sigv4_and_xml.rs` |
| Client range planning | `crates/soko-s3-core/src/range_plan.rs` | NOT_STARTED | `protocol_invariants.rs` |
| Crate facade | `crates/soko-s3-core/src/lib.rs` | NOT_STARTED | `protocol_invariants.rs`, `sigv4_and_xml.rs` |

---

## Completion Criteria
- [ ] All 8 modules implemented under 1000 lines each with `#![forbid(unsafe_code)]`.
- [ ] Zero async runtime dependencies in `crates/soko-s3-core`.
- [ ] All Lean boundary invariants and `DESIGN-003`, `DESIGN-004`, `DESIGN-005` contracts tested and passing.
- [ ] `cargo nextest run -p soko-s3-core` and `cargo clippy -p soko-s3-core --all-targets -- -D warnings` pass.
- [ ] Progress log updated.

---

## Progress Log

### Session: 2026-12-02
**Tasks Completed**: Plan created
**Tasks In Progress**: None
**Blockers**: None
**Notes**: Ready for Wave 2 parallel execution alongside `phase1-storage`.

## Related Plans
- **Depends On**: `impl-plans/active/phase1-workspace-foundation.md`
- **Next**: `impl-plans/active/phase1-server.md`, `impl-plans/active/phase1-client.md`
