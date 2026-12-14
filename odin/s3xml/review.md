# s3xml Independent Review (Round 4)

## Verdict: APPROVED

All Round 1–3 blocking and hygiene findings are resolved on the current tree, and independent offline verification passes end-to-end in the foreground with zero failures, zero memory leaks, and zero bad frees.

- **Coordinator Round 4 fixes verified against the current tree:**
  - **Brace escaping (`R3-F1`):** `odin/s3xml/itf_replay_test.odin:31-47` escapes literal JSON braces (`{{` / `}}`) in `state_json` and `trace_json`. All 7 embedded ITF traces (`success`, `depth_limit`, `error_root`, `mismatch`, `late_decl`, `text_outside`, `node_limit`) parse cleanly and replay without divergence, and `replay_diverges(bad)` detects the injected mismatch.
  - **Tagged `#bigint` support including stack names (`R3-F2`):** `itf_number` (`itf_replay_test.odin:57-65`) decodes both bare `json.Integer` and strict single-key `{"#bigint": "<decimal>"}` objects via `strconv.parse_int`. It is wired into `get_int` (counters/args/rootKind), `replay_trace` `case "end":` (`pstack[len(pstack) - 1]`), and `replay_diverges`.
  - **Mandatory 100-trace ITF replay gate (`R3-F3`):** `mise.toml:164-172` (`tasks."test:s3xml"`) builds `.raven/raven`, audits `proofs/Verified.lean`, checks `parser.qnt`, generates 100 ITF traces (`--max-samples=1000 --max-steps=60 --seed=12345 --n-traces=100`), and runs `odin test odin/s3xml -vet -define:XML_ITF_COUNT=100`. Independent inspection of the 100 traces confirms 6,000 replayed steps, 6,100 `#bigint` counters, 1,194 `#bigint` stack elements, max stack depth 2, all 11 model operations, and both matching and mismatching `"end"` transitions on non-empty stacks. Independent negative testing with `-define:XML_ITF_COUNT=101` exits `1` on missing `trace_100.itf.json`, confirming missing generated traces fail the gate.
  - **Round 3 hygiene & documentation (`R3-F4`):** `regress_test.odin:126-133` covers `parse_complete_multipart` in `mixed_content_minimized`, lines `300-302` update the stale comment, `pagination_test.odin:54` asserts `r.prefix`, and `implementation.md` / `tests.md` point to `mise run test:s3xml` and `.raven/xml-real-itf.log` without the broken `--seed=42 --n-traces=20` command or stale Round-1 claims.
- **No regressions across prior rounds, downstream consumers, proofs, or runtime boundaries:**
  - `mise run test:s3xml` exits `0` (`42/42` tests, zero leaks/bad frees).
  - Downstream `odin/s3` passes `odin check -vet` and `52/52` tests (existing client APIs preserved).
  - `odin/s3xml/*.odin` imports only `core:*` packages, and `otool -L` on the compiled test binary links only `/usr/lib/libSystem.B.dylib` (no curl, no Rust runtime, no transport).

---

## Verification Evidence

All commands were executed from `/Users/taco/gits/tacogips/soko` in the foreground (offline):

| Check | Command | Exit | Complete Log | Result |
| --- | --- | --- | --- | --- |
| Integrated s3xml gate | `mise run test:s3xml` | `0` | `.raven/s3xml-r4-review-mise-test-s3xml.log` | Clean — Raven Lean `axiom audit ok` (96 decls, 35 theorems), Raven Quint check clean, Quint 1,000 samples / 100 ITF traces (`[ok] No violation found`), `odin test odin/s3xml -vet -define:XML_ITF_COUNT=100` `42/42` passed, zero memory issues |
| Odin check | `mise exec -- odin check odin/s3xml -no-entry-point` | `0` | `.raven/s3xml-r4-review-check.log` | Clean (no diagnostics) |
| Odin check (`-vet`) | `mise exec -- odin check odin/s3xml -no-entry-point -vet` | `0` | `.raven/s3xml-r4-review-vet.log` | Clean (no warnings) |
| Downstream API check | `mise exec -- odin check odin/s3 -no-entry-point -vet` | `0` | `.raven/s3xml-r4-review-s3-check.log` | Clean (client APIs preserved) |
| Downstream API tests | `mise exec -- odin test odin/s3 -vet -out:.raven/s3xml-r4-review-s3-test` | `0` | `.raven/s3xml-r4-review-s3-test.log` | `52/52` passed, zero memory issues |
| Odin test (default config) | `mise exec -- odin test odin/s3xml -vet -out:.raven/s3xml-r4-review-test-default` | `0` | `.raven/s3xml-r4-review-test-default.log` | `42/42` passed (embedded traces always replayed; `XML_ITF_COUNT` defaults to `0`), zero memory issues |
| Negative missing-ITF gate | `mise exec -- odin test odin/s3xml -define:XML_ITF_COUNT=101 -define:ODIN_TEST_NAMES=s3xml.itf_replay_quint_traces -out:.raven/s3xml-r4-review-test-missing-itf` | `1` | `.raven/s3xml-r4-review-test-missing-itf.log` | Expected failure on missing `trace_100.itf.json` (proves gate enforces required trace count) |
| Standalone Lean check | `mise exec -- lean odin/s3xml/proofs/Verified.lean` | `0` | `.raven/s3xml-r4-review-lean.log` | Clean (no errors/warnings) |
| Direct Lean axiom audit | `#print axioms` on all 15 named theorems via `mise exec -- lean --stdin` | `0` | `.raven/s3xml-r4-review-lean-axioms.log` | Only standard axioms (`propext`, `Classical.choice`, `Quot.sound`); no `sorryAx`, custom axioms, or FFI |
| Quint typecheck | `mise exec -- quint typecheck odin/s3xml/parser.qnt` | `0` | `.raven/s3xml-r4-review-quint-typecheck.log` | Clean |
| Quint 10k simulation | `mise exec -- quint run odin/s3xml/parser.qnt --invariant=safe --max-steps=100 --max-samples=10000 --seed=42` | `0` | `.raven/s3xml-r4-review-quint-run.log` | `[ok] No violation found` (10,000 samples, max 100 steps) |
| Generated ITF trace audit | Python inspection of `.raven/s3xml-itf/trace_0..99.itf.json` | `0` | `.raven/s3xml-r4-review-itf-stats.log` | 100 files, 6,000 steps, 6,100 `#bigint` counters, 1,194 `#bigint` stack elements, max depth 2, all 11 ops, both matching and mismatching `"end"` on non-empty stack |
| Imports & dynamic linking | `grep '^import '` + `odin build -build-mode:test` + `otool -L .raven/s3xml-r4-review-testbin` | `0` | `.raven/s3xml-r4-review-imports.log`, `.raven/s3xml-r4-review-otool.log` | Strictly `core:*` imports; links only `/usr/lib/libSystem.B.dylib` |

---

## Prior Findings Recheck (Rounds 1–3)

| ID | Summary | Round 4 Status | Verification |
| --- | --- | --- | --- |
| **R2-F1** | Double free in `parse_document` on failure | **RESOLVED** | `parser.odin:208-249` keeps `doc` local with `transferred := false` and frees once in `defer`; zero bad frees/leaks across OOM sweeps and all 42 tests. |
| **R2-F2** | Vacuous `parse_error` check + `parse_complete_multipart` mixed-content case | **RESOLVED** | `regress_test.odin:354-363` strictly asserts `.Service_Error` (baseline) / `.Local_Failure` (invalid prefixes) for `parse_error` and `InvalidResponse` for `parse_complete_multipart`; `regress_test.odin:126-133` covers `parse_complete_multipart` mixed content. |
| **R2-F3** | Lean `XmlDec` uniqueness; Quint ITF replay + `r.rk >= 0`; Bukko 3/3/1 + 8-entry fixture | **RESOLVED** | `Verified.lean` (`xmlDec_unique`, `esc_decode_unique`) verified; `machine_test.odin:99` checks `r.rk >= 0`; `pagination_test.odin` checks 3/3/1 (7) and 3/3/2 (8) pages with prefix assertion; 100 real Quint ITF traces replay cleanly. |
| **R2-F4** | Contradictory claims in docs | **RESOLVED** | `design.md`, `implementation.md`, and `tests.md` align on verified status, scope, and `mise run test:s3xml`. |
| **R3-F1** | Unescaped `{` / `}` in `fmt.tprintf` | **RESOLVED** | `itf_replay_test.odin:31-47` uses `{{` / `}}`; `itf_replay_embedded_traces` passes all 7 traces and divergence check. |
| **R3-F2** | Replayer rejected `#bigint` integers (counters & stack names) | **RESOLVED** | `itf_replay_test.odin:57-65, 215, 342` uses `itf_number` for counters, args, and stack names; all 100 real Quint traces pass. |
| **R3-F3** | Documented `quint run --out-itf` lacked `--max-samples` | **RESOLVED** | Removed broken command from `implementation.md` and `tests.md`; `mise.toml:170` uses `--max-samples=1000 --n-traces=100` and `mise run test:s3xml` exits `0`. |
| **R3-F4** | Minor test/doc hygiene (`parse_complete_multipart` mixed content, stale comments/claims, `r.prefix` check) | **RESOLVED** | All items addressed in `regress_test.odin`, `pagination_test.odin`, `implementation.md`, and `tests.md`. |

---

## Independent Audit Summary

1. **Functional parity (`soko-s3-core/src/xml.rs`, `xml_tree.rs`, `bukko-storage/src/storage/s3_soko.rs`):**
   - `parse_list_objects_v2` matches field requirements, optional vs empty distinction, `EncodingType=url` single-pass decoding (independent of element order, leaving `Name`/`LastModified`/`ETag` untouched), Japanese/UTF-8 names, XML entities/numeric refs/CDATA, namespace resolution (bare, default, prefixed, shadowed/restored), opaque tokens, and unchanged page pass-through without codec-side filtering or sorting.
   - `parse_list_buckets`, `parse_delete_objects`, `parse_copy_object`, `parse_create_multipart`, `parse_complete_multipart` (including Rust `InvalidResponse` compatibility mapping while preserving local `Limit`/`Allocation`), `parse_error`, and embedded `<Error>` on HTTP 200 all match the Rust client contracts.
   - `encode_delete_objects_request` and `encode_complete_multipart_request` match wire format, escaping (`& < > " '` + `&#13;`), XML 1.0 character validation, count caps (`1..1000`, `1..10000`), nonempty ETag check, and inclusive 16 MiB cap.
2. **Invariants & bounded parsing:**
   - Bounded non-recursive scanner (`MAX_DEPTH=64`, `MAX_NODES=65_536`, `MAX_BYTES=16 MiB`, `MAX_ATTRIBUTES=64`, `MAX_NS_BINDINGS=128`); rejects DTDs, entity declarations, XML 1.1, misplaced/duplicate declarations, bad PI grammar, `--` in comments, `]]>` in text, invalid UTF-8/XML 1.0 scalars, duplicate raw/expanded attributes, unbound prefixes, mixed container text (including childless containers), and numeric syntax/overflow.
3. **Proof & model correspondence:**
   - `proofs/Verified.lean` proves `guard_iff`, `fold_exact`/`parse_exact`, `u16`/`u32`/`u64` bounds, `ref_guard_dec`/`ref_guard_hex`, `esc_roundtrip`, `xmlDec_unique`, `esc_decode_unique`, `refs_prefix_free`, and `urlDec_length_le` over `Nat` models with zero `sorry`/custom axioms/FFI; scope limits are honestly stated.
   - `parser.qnt` matches `machine.odin` via both exhaustive length-5 differential testing (`machine_matches_reference_model_exhaustively`) and mandatory 100-trace ITF replay (`itf_replay_quint_traces`).
4. **Ownership & memory safety:**
   - Single-backing owned results with matching `destroy_*` / `destroy_outcome` APIs, no input aliasing, zero partial results on failure, and clean unwinding under tracking + fault-injecting allocators across all decoders and encoders.

---

## Non-Blocking Notes (Informational Only)

No blocking issues remain. Two minor comment/wording nits can be cleaned up opportunistically in any future edit:

1. **Stale comment wording on optional vs. gated ITF replay:** `odin/s3xml/itf_replay_test.odin:21-22` still says `Absent files are reported, not failed`, and `implementation.md:112` / `tests.md:18` still say `replayed when present`, whereas `itf_replay_quint_traces` now enforces `required := #config(XML_ITF_COUNT, 0)` (skipping when `0`, failing when `> 0` and a trace is missing, as accurately described in the top `## Verification` sections of `implementation.md` and `tests.md`).
2. **`replay_diverges` guard:** `odin/s3xml/itf_replay_test.odin:340-343` indexes `pstack[len(pstack) - 1]` without a `len(pstack) > 0` check; safe today because the private helper is only invoked on the literal `bad` trace (`stack = [0]`), and would be cleaner if shared with `replay_trace`.
