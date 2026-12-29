# sigv4 test report

## Verification

Run `mise run test:signing` for the 62 native tests, the 2 of `fold` and the
controls of the replay, and `mise exec -- bin/raven verify odin/sigv4` for the
Lean audit (77 encoding, 37 sorting and 59 header text theorems), the Quint
model and its replays. The model
has 4 right runs and 9 wrong ones, 1,000 simulations of up to 60 steps and a
complete TLC search; generated traces and 4 checked-in ones are replayed on the
real calls. `mise run parity:signing`
also passed for 768 synthetic cases in debug and speed builds.

Added in Round 3:

- `oom_sweep_test.odin`: `test_allocation_failure_sweep_payloads_and_trace`
  (all four payload kinds, trace on and off, every failing index) and
  `test_allocation_failure_presign_with_trace`.
- `replay/`: ITF replay driver (see `implementation.md`). `replay_test.odin`
  replays the checked-in traces and each beginning of them, and has 7 wrong
  executors, 7 changed values and 8 damaged traces as controls.
- `proofs/Sort.lean`: uniqueness, comparator and `omit_signature` theorems.
- `test_diff_civil_from_days_as_before` (added later): the wrapper around
  `odin/calendar` against the former formulas on 10,000 seeded days.

Added with `fold` and the streaming hash (`docs/migration/soko-signed-headers.md`):

- `header_text_test.odin`: `put_collapsed` on all 55,987 texts of up to 6 bytes
  of space, tab, `a`, `,`, 0xC2 and 0xA0, once and twice, and with room for
  every number of bytes; one rule for the case of names on all pairs of bytes;
  all 781 lists of up to 4 headers against a writer made from the Lean
  definitions, and with each pair of neighbours exchanged.
- `hash_test.odin`: published digests in pieces, every cut in two up to 200
  bytes and in three up to 70, copies, second use, and the stop without `init`.
- `fold/fold_test.odin`: `lower` on all bytes and the 16 steps of `blank_byte`.

## Commands to run

Run from the repository root:

```
mkdir -p .raven/sigv4
mise exec -- odin test odin/sigv4 -vet -out:.raven/sigv4/sigv4-test
mise run test:signing
mise run parity:signing
```

## Added in round 2

- Verifiers: `verify_signed_head` checks the Credential scope and that every
  signed name is on the wire; `verify_presigned` checks Algorithm, Credential,
  SignedHeaders and Security-Token values and the exact parameter set.
- Tamper cases (presign): Algorithm, region, access key id, date, SignedHeaders,
  token value, token name, host, signature, injected token. Tamper cases (head):
  access key id, date, region, service, SignedHeaders, Signature, removed token,
  unexpected token.
- Lifetime: `test_sign_result_survives_input_release` and
  `test_presign_result_survives_input_release` scrub and free all inputs before
  inspecting results.
- `test_presign_endpoint_edge_cases` (`%GG` base path, `?` endpoints, `ftp`,
  uppercase scheme) and `test_sign_collapses_only_ascii_whitespace` (U+00A0).
  The reference now uses ASCII-only `ascii_fields` instead of `strings.fields`.
- Allocation-failure injection for `.Streaming`, `.Exact_Digest` and
  `trace != nil` was open after round 2; round 3 adds it in
  `oom_sweep_test.odin` (written, not yet run).

## Added in `differential_test.odin`

The reference code is written in a different style from the package. It
uses string builders, split/join, insertion sort, an ASCII-only field splitter,
`core:time` for dates, `core:encoding/hex` and a hand-built RFC 2104 HMAC.
It shares only the SHA-256 primitive, which the RFC and FIPS vectors in
`sigv4_test.odin` pin. All randomness is a fixed-seed LCG, so runs repeat.

| Area | Tests |
| --- | --- |
| Differential | `test_diff_sha256_block_boundaries`: lengths 0..260 against split-update hashing. |
| | `test_diff_hmac_key_and_message_lengths`: key sizes 0..200 across the 64-byte block boundary, against hand-built HMAC. |
| | `test_diff_timestamp_against_core_time`: 3000 random instants from 1906 to 2255, plus leap-day and year-end neighbours. The upper bound is the `time.Time` nanosecond range. |
| | `test_diff_exhaustive_short_paths_and_queries`: all 7381 strings of up to 4 symbols over `% 2 f g / = & + \xc3`. Validity and output are compared for path, query and query-with-signature-omission. |
| | `test_diff_encode_whole_byte_range`: all 256 bytes in both slash modes. |
| | `test_diff_sign_request_random_heads`: 400 random heads with mixed-case duplicate headers, padding, all four payload modes, optional STS token, explicit or derived Host. It compares canonical request, string to sign, signature and Authorization with the reference. |
| | `test_diff_presign_random`: 400 random endpoints with base paths, both addressing modes, ports, Unicode keys, tokens and expiries. It compares the canonical request and the full URL. |
| Integration | `test_integration_sign_then_verify_and_tamper` and `..._presign_...`: a test-only verifier recomputes the signature from the wire output alone. It fails on wrong secret, region, method, path, query, or any mutated header or URL field. There is no verifier in the package. |
| Metamorphic | `test_header_order_does_not_change_signature`; `test_sign_is_deterministic_and_leaves_inputs_intact` (identical across allocators, results don't alias inputs, inputs unchanged). |
| Boundary | `test_boundary_bucket_and_key_limits` (3/63/64-byte buckets, 1024/1025-byte keys, multibyte, invalid UTF-8, overlong NUL, 1024-byte threefold expansion), `test_boundary_large_inputs` (1 MiB body, 600 duplicate headers, 64 KiB value, 20 000 path segments), `test_boundary_expiry_and_time_extremes`, `test_boundary_error_strings_do_not_echo_inputs`. |
| Allocation | `test_allocation_failure_sign_request` and `..._presign_url` fail the Nth allocation for every N until success. Each failure must return `.Allocation`, no output and zero live allocations, with no bad frees. `test_rejections_leave_no_live_allocations` covers validation errors. |

The final virtual host is checked in `presign_validates_final_authority`. An unused variable was removed from `sort_test.odin`.

## Limitations

- **No loopback tests.** The package has no transport, so there is nothing to
  send over a socket. Integration is sign-then-verify in process.
- **Dependence on the package's SHA-256.** `sha256` is shared between the
  reference and the package. It is vetted only by the pinned vectors.
- **Time range.** The `core:time` differential stops at about year 2255.
  Years beyond that are covered only by the fixed vectors in
  `test_timestamp`.
- **Fixtures.** The three AWS fixtures are pinned literals; the round-1
  reviewer recomputed all three independently with Python `hashlib`/`hmac`.
- **Model scope.** The control-flow model abstracts cryptographic values.
