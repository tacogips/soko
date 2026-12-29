# odin/sigv4 implementation notes

Implements the reviewed [design.md](design.md): a port of the client signing half
of `soko-s3-core/src/sigv4.rs` (header signing with STS token, presigned URLs,
canonical path and query, SHA-256 payload, injected timestamp). Odin core only;
no network, clock, credential discovery, curl, Rust runtime or server verifier.

## Verification and replay

Run `mise run test:signing` for the 62 native tests, the 2 of `fold` and the
controls of the replay, and `mise exec -- bin/raven verify odin/sigv4` for the
Lean audit (77 encoding, 37 sorting and 59 header text theorems), the Quint
model and its replays. The model
has 4 right runs and 9 wrong ones, 1,000 simulations of up to 60 steps and a
complete TLC search; generated traces and 4 checked-in ones are replayed on the
real calls. `mise run parity:signing`
also passed for 768 synthetic cases in debug and speed builds.

- **Quint ITF replay** (`replay/`, package `main`; `types.odin`, `adapter.odin`,
  `main.odin`). `model/sigv4.qnt` gained `type Action` and `var last: Action`
  (`Init`, `Validate({o, valid, tok, host, exp, prior, pay, hid})`,
  `Canonicalize`, `StripAuth`, `ComputeFail`, `Sign`, `Finish`, `Reset`). The
  driver decodes only `last` as input. Everything else is recomputed from the
  real package and compared with the trace; no expected field is copied into
  the harness. `canonicalize` now sets `canon_has_signature` to
  `in_prior_auth and op == "sign_headers"` because a presigned URL has no
  caller head. `raven verify odin/sigv4` generates the traces.
  - The decoders in `adapter.odin` follow the generated shape but are
    **hand-written**, because `raven-quint codegen` could not be run. There is
    no manifest and no fingerprint. Replace them with generated files once
    codegen can run.
  - The real call is atomic, so it runs once at `Validate` (counting allocator,
    trace on) and later steps reveal its stages: canonical bytes
    (`x-amz-security-token`, `authorization`, `x-amz-signature`), the digest
    (the signature must differ when the token is removed), the result (header
    list or URL) and whether it carries the token. A validation error is
    `rejected`. Before `StripAuth` the prior Authorization is read from the
    real caller head, which is an abstraction.
  - `ComputeFail` is mapped to real allocation fault injection. The signing-key
    derivation is the only allocation of at least 1004 bytes (the secret is
    1000 bytes), which marks the boundary before the signature. `validated`
    fails the first allocation, `canonical` the last one before key
    derivation, `signed` the first one after it. The call must return
    `.Allocation`, no output, an empty trace and no live allocation. If the
    marker is not found exactly once, replay fails instead of guessing.
    The three points are representative, not exhaustive; the sweep below
    covers every index.
- **Allocation sweep** (`oom_sweep_test.odin`): fails the Nth allocation for every
  N for `.Body`, `.Exact_Digest`, `.Unsigned` and `.Streaming`, with and without
  a trace, and for presign with a trace. Requires `.Allocation`, an empty
  output and trace, zero live allocations and no bad frees, and that the trace
  adds exactly three allocations. `fail_allocator_proc` in
  `differential_test.odin` lost its file-private attribute so the sweep can use it.
- **Lean** (`proofs/Sort.lean`): `sorted_perm_unique` (antisymmetric
  total order, two sorted permutations are equal), `lexLe` total, transitive and
  antisymmetric, `pairLe` (name then value, as `pair_less`) total, transitive
  and antisymmetric, `tuples_sorted_unique`, and the `omit_signature` filter:
  `omitSig_mem`, `omitSig_isort` (filter and sort commute),
  `canonTuples_no_sig` and `canonTuples_perm`. Still not proved: the Odin
  `merge_sort` itself (it is checked exhaustively on small inputs, and by
  uniqueness any sorted permutation equals `isort`); UTF-8, hex-case, SHA-256
  and the date conversion.
- **R2-4 not done**: internal helper visibility, STS scratch zeroing and an
  explicit `Host` note are unchanged. Changing visibility could break
  `odin/s3`, and there was no shell to check it. An explicitly supplied
  caller `Host` is validated by `valid_field_value` (as in Rust
  `sign_request`), not `valid_authority`; derived authorities are validated
  with `valid_authority`.

## Files (all new, all under `odin/sigv4/`)

| File | Contents |
| --- | --- |
| `replay/{adapter,main,types}.odin` | ITF decoding and replay against the signing API. |
| `differential_test.odin`, `oom_sweep_test.odin` | Differential checks and allocation fault injection. |
| `types.odin` | Public types (`Header`, `Credentials`, `Payload`, `Request`, `Signed_Head`, `Endpoint`, `Trace`), constants, typed `Error`, `error_string`. |
| `buffer.odin` | `Buf`: growable bytes with a sticky error and `MAX_BUFFER` (1 GiB) checked growth; optional zero-on-free. |
| `hash.odin` | `Sha256` with `sha256_init`, `sha256_update` and `sha256_final` for a text in pieces, and `sha256` for a whole one. |
| `fold/` | Pure byte rules `lower` and `blank_byte`, their extraction and proofs. |
| `crypto.odin` | `hmac_sha256` (core `crypto/hmac`), lowercase hex, `derive_signing_key` (wipes intermediates). |
| `encoding.odin` | Percent encode/decode, `encoded_len`, `canonical_path_into`, `canonical_query_into`, bottom-up `merge_sort`. |
| `timefmt.odin` | `civil_from_days` over `odin/calendar` (no `core:time`), `format_timestamp`, `u64_decimal`. |
| `validate.odin` | Token/value/scope validation, authority (DNS, IPv4, bracketed IPv6, u16 port), URI split, bucket and object-key rules. |
| `sign.odin` | `sign_request` / `sign_impl`, `canonical_request_into`, `signed_head_destroy`. |
| `presign.odin` | `presign_url` / `presign_impl`, `presigned_url_destroy`. |
| `sigv4_test.odin`, `sort_test.odin` | Tests (below). |
| `header_text_test.odin`, `hash_test.odin` | The header text on every short value and list; the hash in pieces. |
| `proofs/Encoding.lean`, `proofs/Sort.lean` | Standalone Lean 4 proofs. |
| `model/sigv4.qnt` | Quint call-lifecycle model. |

No edits outside `odin/sigv4/`. `mise.toml` is untouched. No generated file was
written outside `.raven`.

## Public API

```odin
sign_request :: proc(req: Request, creds: Credentials, region: string,
    payload: Payload, unix_seconds: i64, allocator := context.allocator)
    -> (head: Signed_Head, err: Error)
signed_head_destroy :: proc(h: ^Signed_Head)

presign_url :: proc(endpoint: Endpoint, creds: Credentials, method, bucket, key: string,
    expires_secs: u64, unix_seconds: i64, allocator := context.allocator)
    -> (url: string, err: Error)
presigned_url_destroy :: proc(url: string, allocator := context.allocator)

sha256_init   :: proc(h: ^Sha256)
sha256_update :: proc(h: ^Sha256, data: []byte)
sha256_final  :: proc(h: ^Sha256) -> Digest
```

A `Sha256` allocates nothing, cannot fail and may be copied. `update` or `final`
without `init`, or after `final`, is a mistake of the program and stops it.

Payload constructors: `payload_body`, `payload_exact_digest`, `payload_unsigned`,
`payload_streaming`. Inputs are borrowed for the call only; results are owned
copies in the caller's allocator. On error the result is the zero value, nothing
was allocated for the caller, and inputs are untouched. `Error` values carry no
input data, so they are safe to log. The signer never logs. Scratch buffers use the
same allocator and are freed with `defer` on every return; secret key material
(`AWS4`+secret, HMAC state, derived keys) is wiped.

## Behaviour and deliberate deviations from Rust

Matches Rust (checked against the pinned fixtures): canonical request layout,
string to sign, key derivation, header replacement set, output header order
(caller fields, then `x-amz-date`, `x-amz-content-sha256`, token,
decoded-length, derived `host`, then `authorization`), query-parameter order and
percent-encoding in presigned URLs, bucket and key rules, expiry range, payload
digest case retention.

Tightened (all per design invariant 4/6, all fail closed):

- Method and header names must be HTTP tokens; values may not contain ASCII
  controls other than tab, or DEL. Applied to every caller field, including ones
  that will be overwritten.
- Access key id and region must be nonempty printable ASCII without whitespace,
  `/`, `,` or `=`. An empty session token is rejected (Rust would sign it).
- Request targets must be absolute `scheme://authority...` or origin-form `/...`;
  spaces, controls, non-ASCII bytes and fragments are rejected, as is userinfo
  in the authority. Rust's `http::Uri` accepts a wider set.
- Dates outside years 0000–9999 are `Invalid_Time`.
- Scheme is lowercased in presigned URLs (Rust's `http::Uri` also normalizes it).

Not ported: `verify_request`, the streaming chunk verifier, and clock skew.
Streaming covers only the signed initial head.

## Tests (`sigv4_test.odin`, `sort_test.odin`)

Golden: the three pinned fixtures from design.md (AWS GET with Range, AWS presign,
presign with STS `a+/=`), asserting canonical bytes, string to sign, signature,
Authorization, full URL, and wire header order. AWS-c-auth UTF-8 and token vectors
at helper level (service `service`). RFC 4231 HMAC vectors (incl. a >64-byte key),
SHA-256 vectors. Encoding: exhaustive single-byte round trip in both slash modes
with the 3x bound; path, raw-key Unicode and query vectors from the design;
malformed escapes in both query modes. Headers: mixed-case replacement of date,
hash, token and Authorization, folding of tabs/spaces and duplicates, explicit and
derived Host (with port), missing Host. Payload: body with zero bytes, digest case,
63/64/65 and nonhex digests, streaming lengths 0 and `max(u64)`, repeatability,
extreme instants, leap day and midnight crossing. Rejection: CR/LF/NUL/DEL/control
in values (also in overwritten fields), bad names, methods, URIs, authorities,
access ids, regions, tokens; each asserts no output and unchanged input. Presign:
both addressing modes, all four methods, `/api///` base, port, leading-slash key,
bucket/key/endpoint/expiry rejections, expiry 1 and 604800. Lifetime: the
`odin test` tracking allocator reports any leak, so every success and error path
in the tests also checks cleanup.

## Proofs

`proofs/Encoding.lean` (pure definitions mirroring `encoding.odin`):
`roundtrip` (decode ∘ encode = id, both slash modes, for byte inputs),
`encode_length_le` (≤ 3 × input), `decodeRaw_lt` (decoded bytes stay bytes),
`split_canon` (slash boundaries, segment count and empty segments preserved;
dot segments never resolved), `canonPath_idem` (idempotent when every segment is
valid, i.e. the cases Odin does not reject). `proofs/Sort.lean`: insertion-sort
reference is a permutation (`isort_perm`) and sorted (`isort_sorted`) for any
transitive total `le`.

The Lean model proves byte-lexicographic order, uniqueness of sorted
permutations, signature removal, preservation of dot and parent segments
and conversion of the empty request path to root. The Odin merge sort
is tested against the reference on small inputs. Its implementation,
memory management, SHA-256 and HMAC remain outside the proof. The date
conversion is proved on the shipped code in `odin/calendar/proofs/Dates.lean`;
the text of a timestamp is tested. Both Lean files passed Raven's standard axiom audit.

`fold/proofs` is about the shipped `lower` and `blank_byte`. `Words.lean`:
`collapse_exact` (the result is the words of the value with one space between
them), `collapse_twice`, and no blank at the ends, no two side by side, no tab.
`Block.lean`: `order_free` and `swap` (headers with different names may change
places) and `text_fixes` (equal header texts have equal names and equal joined
values). The loop of `put_collapsed`, the grouping by name, the commas and the
sorted names are written in Lean from `sign.odin`; `header_text_test.odin`
compares them with the code.

## Quint

`model/sigv4.qnt` models init → validated → canonical → signed → returned, with
rejection from validation or computation failure (including after signing) and
reset clearing all per-call state; a prior Authorization on the caller head is
present in the canonical bytes until `strip_auth` removes it, and signing requires
that it be gone; `op` starts as `"init"` and every post-state records the abstract inputs.
Invariants: result only when returned and exactly one of head/URL; rejection is
empty; the caller head is never changed; the token participates before signing;
the signature never signs itself; no token leaks across calls; reset is clean.
The deterministic runs check header and URL results, rejection,
removal of prior authorization, a token in a presigned URL and token isolation
across calls. Each invariant is broken by one of the 9 wrong runs. No action of the
model writes the head of the caller, so `inv_head_preserved` says little there: the
evidence is the runner, which compares the real head with a copy.
