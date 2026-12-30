# S3 client Signature Version 4

## Scope and ownership

These rules were reviewed against the local Rust contracts and are implemented. [implementation.md](implementation.md) describes the code, the proofs and the model, and [tests.md](tests.md) the tests.

| Contract reviewed | Responsibility |
| --- | --- |
| `$(raven home)/soko-baseline/crates/soko-s3-core/src/sigv4.rs` through `presign_url`, plus its AWS tests | This package owns byte encoding, canonical requests, SHA-256, key derivation, header signing and URL presigning. |
| Same crate, `src/types.rs` and `src/auth.rs::parse_valid_host_header` | Match the input domains of Timestamp, Credentials, HttpRequestHead, EndpointConfig, BucketName and ObjectKey. Validate at the boundary if passed raw strings. |
| `soko-client/src/client.rs`, `src/graphql.rs` and `tests/sdk_mock_transport.rs` under the baseline crates | Caller prepares the final body and request target, chooses credentials, authorizes operations and injects a fresh clock value on each attempt. Anonymous requests bypass signing. The client limits presigning to GET, HEAD, PUT and DELETE. The core accepts a valid method token. |
| `$(raven home)/bukko-storage/src/storage/s3_soko.rs::client_builder` | Storage supplies endpoint, region, addressing and optional credentials. Transport owns TLS, retries and sending the exact signed target and header values. |

Target Odin dev-2026-12 on macOS using Odin core and OS APIs only. No network dependency, credential discovery, clock reads, curl, Rust runtime, server verification, skew decisions or chunk framing. Streaming support here covers the initial signed head only.

Borrow inputs for one call. Accept ordered header pairs, never a map. Return an owned signed head or URL in the caller's allocator with one matching release operation. Copy all retained strings. Use fixed 32-byte digests, checked length arithmetic (including threefold escape expansion) and scoped scratch storage released on every return. On failure return a typed error and no partial output, leaving inputs intact. Keep secrets and derived keys private to the call. Never log credentials, signed headers or URLs. Tests use public dummy data only.

## Reviewed invariants

1. **Time and payload.** Convert injected signed 64-bit Unix seconds to UTC `YYYYMMDDThhmmssZ` once. Reject unrepresentable dates. The first eight bytes supply the scope and key date. Hash exactly the body bytes, including zero bytes, to lowercase SHA-256 hex. A supplied exact digest must contain 64 ASCII hex digits and retains its case. Explicit unsigned and streaming modes use `UNSIGNED-PAYLOAD` and `STREAMING-AWS4-HMAC-SHA256-PAYLOAD`. Streaming sets `x-amz-decoded-content-length` to the decimal u64 length. The payload line and content hash header agree.
2. **Paths.** Encode bytes, leaving ASCII letters, digits and `-._~` literal. Escape others as uppercase `%HH`. For a raw UTF-8 key also leave slash literal. For an existing URI default the empty path to `/`, split on literal slashes *before* decoding, decode each segment once, encode with slash escaped, then rejoin including every empty segment. Reject incomplete or nonhex escapes. Preserve dot segments, repeated and terminal slashes, and distinct Unicode sequences. Never resolve paths. A raw key `a%2Fb` becomes `a%252Fb`, while URI segment `a%2fb` becomes `a%2Fb`.
3. **Queries.** Split on `&`, skip empty fields, split at the first `=` and default missing values to empty. Decode and re-encode both sides as bytes with slash escaped. Plus is literal data. Sort encoded tuples lexicographically by name then value, preserving multiplicities. Join as `k=v` with `&`. Only presigning excludes the exact canonical name `X-Amz-Signature`. Canonicalization leaves the original request target intact.
4. **Injection boundary.** Before replacement or whitespace folding require nonempty HTTP token methods and header names. Reject CR, LF, NUL, DEL and other ASCII controls except horizontal tab in field values. Apply validation even to overwritten fields. Reject unsafe authority, access ID, region and STS inputs before interpolation, including controls in tokens and whitespace or scope delimiters in ID and region. Validate generated fields too. The secret is opaque key material. This deliberately tightens Rust's string-based head handling.
5. **Header signing.** Replace every case variant of date and payload hash with one `x-amz-date` and one `x-amz-content-sha256`. Likewise set `x-amz-security-token` when the optional token is present and decoded length for streaming. Otherwise Rust retains supplied fields, so callers build each attempt from a fresh unsigned head. Use supplied Host or derive it from URI authority including port. Fail if neither exists. Remove all old Authorization fields. Sign all remaining names in unique sorted ASCII lowercase order. For each name trim and collapse SP/HTAB runs in each value, then join duplicates in encounter order with commas. Emit `name:value\n` per name. The two byte rules are the package `fold`, proved on the shipped code; see [the design](../../docs/migration/soko-signed-headers.md). Preserve ordinary wire values.
6. **Presigning.** Require HTTP(S), valid DNS labels or bracketed IPv6 with optional decimal u16 port, no userinfo, query or fragment. Apply Rust bucket rules (3–63 bytes, lowercase DNS characters, alphanumeric ends, no adjacent dots, dot beside hyphen or IPv4 literal) and key rules (1–1024 UTF-8 bytes, XML 1.0 characters). Trim trailing slashes only from the endpoint base. Append `/bucket/key` to that base for path style or `/key` with `bucket.` prefixed to the authority for virtual hosting. Preserve port. Require u64 expiry in 1–604800 seconds inclusive. Sign only host with unsigned payload. Emit encoded query pairs in Rust order with prefix `X-Amz-` for Algorithm, Credential (ID/scope), Date, Expires (decimal), SignedHeaders (host), then optional Security-Token. Sort a separate copy for hashing. Append `&X-Amz-Signature=` and the digest last.

### Shared byte layout

Join method, canonical path, canonical query, canonical header block, semicolon-joined names and payload with LF. The block already ends in LF, giving one blank line before names. No final LF. Scope is `day/region/s3/aws4_request`. Join `AWS4-HMAC-SHA256`, timestamp, scope and lowercase hex SHA-256 of the canonical bytes with LF, again without final LF.

Starting with the bytes of `AWS4` concatenated with the secret, apply HMAC-SHA256 successively to day, region, `s3` and `aws4_request`, using each raw result as the next key. HMAC the string to sign and lowercase-hex the result. Header signing appends exactly one authorization value matching `AWS4-HMAC-SHA256 Credential={id}/{scope}, SignedHeaders={names}, Signature={signature}`.

## Independent offline fixtures

Use GET, HTTPS, virtual bucket `examplebucket` on `s3.amazonaws.com`, key `test.txt`, region `us-east-1`, instant `20130524T000000Z`, ID `AKIAIOSFODNN7EXAMPLE` and public example secret `wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY` (slash variant). The header example uses an empty body and `Range: bytes=0-9`. URL examples omit Range and expire in 86400 seconds.

| Case | SHA-256 of canonical request | Signature |
| --- | --- | --- |
| AWS S3 GET | `7344ae5b7ee6c3e7e6b0fe0640412a37625d1fbfff95c48bbb2dc43964946972` | `f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41` |
| AWS S3 presign | `3bfa292879f6447bbcda7001decf97f4a54dc650c8942174ae0a9121cf58ad04` | `aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404` |
| Derived presign with STS `a+/=` | `aa11a9265762777ad4a80ce1d1b9c83d0c26eda18c186938dd250ae11fc41575` | `b74688aa12efa9297f2e76f1b472d8c2d139329134257c80a49a44aabbbea070` |

Computed offline from hand-assembled canonical bytes with macOS LibreSSL 3.3.6 independently of signer code. The GET hash also matches the Rust AWS test. The tests pin the literals and compare intermediate bytes and full wire output. The Rust aws-c-auth UTF-8 and token vectors use scope service `service` and omit the content hash header. They are tested at helper level only, because public signing is fixed to S3.

## Formal acceptance

**Standalone Lean.** Over lists of bytes `proofs/Encoding.lean` proves that decoding encoded bytes returns the input for both slash modes, that output length is bounded by three times input length, and that segment canonicalization preserves slash boundaries and is idempotent on valid paths. `proofs/Sort.lean` proves that query tuple sorting produces a sorted permutation of the retained encoded pairs. The proofs use no axioms of their own and no external libraries. These statements cover the pure definitions; vectors and exhaustive single-byte tests compare them with Odin. Cryptography, allocation and the date library remain outside the proofs.

**Lean on the shipped code.** `fold/proofs` speaks about the extracted byte rules for header names and blanks. The loop over a value and the grouping of the headers are written in Lean and compared with the real canonical request by exhaustive tests.

**Quint.** `model/sigv4.qnt` models one call as init → validated → canonical → signed → returned with validation or computation failure leading to rejected. Reset clears all per-call state. Each post-state records op (initially init) and abstract inputs. Inputs are bounded by mode, validity, token presence, host source, expiry class and prior authorization. Only returned exposes a result, exactly one of head or URL. Rejection preserves the original head. A supplied token participates before signing, the signature never signs itself, and reset prevents state leaking to the next call. The runs reach both results and rejection, including token then no-token calls. `replay/` compares actual observations from inputs after each step. This models control flow with opaque digest values.

## Acceptance test matrix

| Area | Inputs and required observations |
| --- | --- |
| Golden bytes | All three fixtures above, exact canonical bytes, string to sign, authorization or URL. STS wire token follows SignedHeaders but sorts before it. Header STS replaces mixed-case prior tokens and appears once in signed names. |
| Path | `//./../%2f/%7e//` → `//./../%2F/~//`. Raw `/é/雪/` → `/%C3%A9/%E9%9B%AA/`. Distinguish composed and decomposed forms. Reject URI `%`, `%A`, `%GG`. |
| Query | `b&x=+&a=2&&a=1&a=1&x=/&=z&y=a=b` → `=z&a=1&a=1&a=2&b=&x=%2B&x=%2F&y=a%3Db`. Test malformed escapes and encoded signature names in both modes. |
| Headers | Mixed case duplicates with tabs and spaces yield one canonical line in input value order. Re-sign replaces old authorization. Test explicit Host, derived host with port and missing authority without Host. |
| Rejection | Inject CRLF, lone CR/LF, NUL, bad names and controls in caller fields, overwritten fields, method, authority, ID, region and token. Require no output, unchanged inputs and redacted errors. |
| Payload and time | Empty, binary and `abc` SHA-256 vectors, 63/64/65 digits, nonhex, unsigned and streaming lengths 0 and u64 max. Repeat identical inputs, cross UTC midnight and leap day, reject i64 extremes. |
| URLs | GET/HEAD/PUT/DELETE, both addressing modes, base `/api///`, port 9000, leading key slash, invalid bucket/key and endpoint. Accept 1 and 604800, reject 0, 604801 and u64 max. |
| Lifetime | Release inputs and scratch before inspecting owned results. Check cleanup on success and error, repeat calls with changed credentials, compare with a fresh call. |

Run `mise run test:signing` for the tests and `mise exec -- bin/raven verify odin/sigv4` for the proofs, the model and its replays.
