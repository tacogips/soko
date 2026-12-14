# Independent Review of `odin/sigv4` (Round 3)

**Verdict: Approved (with Non-Blocking Follow-ups)**

Because the Round 3 implementation and test turns could not execute shell commands (approval gate), this review independently compiled, type-checked, proved, simulated, replayed, and verified the full `odin/sigv4` package, `odin/sigv4/replay`, downstream `odin/s3` compatibility, the Rust+Python offline parity corpus, Lean 4 proofs, and Quint model offline in the foreground.

- **Coordinator R2-1 / R2-2 fixes preserved:** `model/sigv4.qnt` keeps the saturating `calls` counter (`calls < MAX_CALLS`) and all three deterministic runs (`tokenIsolationTest`, `expiryTest`, `postSignFailureTest`) covering all five reachability witnesses; `proofs/Encoding.lean` keeps `requestPath`, `requestPath_root`, `requestPath_cons`, `dot_preserved`, and `parent_preserved` untouched; `presign.odin:134-136` and `sigv4_test.odin:875-891` (`presign_validates_final_authority`) are untouched; `differential_test.odin` keeps the token verifier check and `ascii_fields`.
- **R2-3 fully resolved and independently verified:**
  - **Real Raven ITF replay (`odin/sigv4/replay/`):** Decodes only the explicit `last: Action` input variable, never copies `Expected` fields into the harness, recomputes all 17 observables against real `sigv4.sign_impl` / `sigv4.presign_impl`, and maps abstract `ComputeFail` across `validated`, `canonical`, and `signed` to real allocation fault injection via the signing-key allocation marker (`>= 1004` bytes). `RAVEN_RUNNER=odin/sigv4/replay .raven/raven quint test odin/sigv4/model/sigv4.qnt inv_all 100 60 12345` passes (`Replayed 100 traces (sigv4) leaks=0 bad_frees=0`) covering 6,100 states (2,500 `Validate`, 305 `Canonicalize`, 47 `StripAuth`, 134 `Sign`, 63 `Finish`, 514 `ComputeFail` across `validated`=279 / `canonical`=166 / `signed`=69, 2,437 `Reset`). A negative tampered-trace check exits `1` (`STATE_MISMATCH`, zero leaks).
  - **Lean 4 proofs (`odin/sigv4/proofs/Sort.lean`):** Proves `sorted_perm_unique`, `sorted_perm_eq_isort`, `lexLe_{total,antisymm,trans}`, `pairLe_{total,antisymm,trans}`, `tuples_sorted`, `tuples_sorted_unique`, `omitSig_{mem,sublist,isort}`, and `canonTuples_{omit,keep,no_sig,perm}` with zero `sorry`/`admit` and standard axioms only (`74 declarations, 37 theorems`). `Encoding.lean` passes with `132 declarations, 77 theorems`.
  - **OOM sweep (`odin/sigv4/oom_sweep_test.odin`):** Exhaustively fails every allocation index for all four `Payload_Kind` modes (`.Body`, `.Exact_Digest`, `.Unsigned`, `.Streaming`) with and without `trace`, plus `presign_impl` with `trace`, confirming `.Allocation`, empty outputs, zero leaks/bad frees, and `needed[kind][1] == needed[kind][0] + 3` (proving `fill_trace` rollback runs).
- **Full verification suites pass:** `mise run test:signing` (`exit 0`, 49/49 Odin tests with `-vet` and memory tracking, both Lean axiom audits clean, Quint typecheck + 3/3 `quint test` + 1000×60 `inv_all` clean, 100×60 ITF replay clean) and `mise run parity:signing` (`exit 0`, 768/768 Rust+Python vectors match in both payload modes in debug and `-o:speed`; `otool -L` links only `Foundation` and `libSystem.B.dylib`). No API breakage (`odin check odin/s3 -no-entry-point -vet` clean).
- **Remaining non-blocking follow-ups:** Sync `implementation.md` and `tests.md` with verified Round 3 results and fix an invalid `-vet` command in `tests.md:29` (R3-1); complete the deferred R2-4 hardening items — STS scratch buffer zeroing and internal helper visibility (R3-2); optional replay/test polish including replacing hand-written adapters with `raven-quint codegen` output (R3-3).

---

## Independent Verification Evidence

All commands were run offline in the foreground from `/Users/taco/gits/tacogips/soko` (Odin `dev-2026-12`, Lean `4.36.0`, Quint `0.35.0`):

| Check | Command | Exit | Complete Log | Result |
| --- | --- | --- | --- | --- |
| Official signing suite | `mise run test:signing` | `0` | `/Users/taco/gits/tacogips/soko/.raven/sigv4/review-r3-test-signing.log` | 49/49 tests passed (`-vet`, memory tracking, 0 leaks/bad frees); `Encoding.lean` (132 decls, 77 theorems) & `Sort.lean` (74 decls, 37 theorems) `axiom audit ok`; `raven quint check` clean; `quint test` 3/3 passing; `inv_all` 1000×60 `[ok] No violation found` (min/max/avg len 61); `RAVEN_RUNNER=odin/sigv4/replay .raven/raven quint test ... inv_all 100 60 12345` → `Replayed 100 traces (sigv4) leaks=0 bad_frees=0` |
| Official parity suite | `mise run parity:signing` | `0` | `/Users/taco/gits/tacogips/soko/.raven/sigv4/review-r3-parity-signing.log` | `python tests/signing/check.py` (768 match); `odin run` & `-o:speed` (768 S3 headers match in both payload modes); `otool -L` links only `Foundation` + `libSystem.B.dylib` |
| Odin check (`sigv4`, `-vet`) | `mise exec -- odin check odin/sigv4 -no-entry-point -vet` | `0` | `/Users/taco/gits/tacogips/soko/.raven/sigv4/review-r3-check-vet.log` | Clean (no diagnostics) |
| Downstream `odin/s3` check | `mise exec -- odin check odin/s3 -no-entry-point -vet` | `0` | `/Users/taco/gits/tacogips/soko/.raven/sigv4/review-r3-s3-check-vet.log` | Clean (public API compatibility preserved) |
| Replay check (`-vet`, all pkgs) | `mise exec -- odin check odin/sigv4/replay -vet` | `1` | `/Users/taco/gits/tacogips/soko/.raven/sigv4/review-r3-replay-check-vet.log` | 0 errors in `odin/sigv4/replay`; 4 errors inside `vendor/raven/quint-odin` (`replay.odin`, `contract.odin`, `itf.odin`) — see R3-1 |
| Replay check (`-vet-packages:main`) | `mise exec -- odin check odin/sigv4/replay -vet-packages:main -vet` | `0` | `/Users/taco/gits/tacogips/soko/.raven/sigv4/review-r3-replay-check-vet-main.log` | Clean (no diagnostics in `odin/sigv4/replay`) |
| Replay build, `otool -L`, direct run | `mise exec -- odin build odin/sigv4/replay -vet-packages:main -vet -out:.raven/sigv4/review-r3-replay` + `otool -L` + replay 100 traces | `0` | `/Users/taco/gits/tacogips/soko/.raven/sigv4/review-r3-replay-build.log`, `/Users/taco/gits/tacogips/soko/.raven/sigv4/review-r3-replay-otool.log`, `/Users/taco/gits/tacogips/soko/.raven/sigv4/review-r3-replay-run.log` | Links only `Foundation` + `libSystem.B.dylib`; `Replayed 100 traces (sigv4) leaks=0 bad_frees=0` |
| Replay trace action coverage | Python inspection of `.raven/traces.9014568541/*.itf.json` (100 traces) | `0` | `/Users/taco/gits/tacogips/soko/.raven/sigv4/review-r3-trace-coverage.log` | All actions exercised: `Init`=100, `Validate`=2500 (96 distinct combos), `Canonicalize`=305, `StripAuth`=47, `Sign`=134, `Finish`=63, `ComputeFail`=514 (`validated`=279, `canonical`=166, `signed`=69), `Reset`=2437 |
| Replay negative tamper check | Mutated `phase` in state 1 of trace 0 (`.raven/sigv4/review-r3-tampered.itf.json`) + `.raven/sigv4/review-r3-replay` | `1` | `/Users/taco/gits/tacogips/soko/.raven/sigv4/review-r3-tamper-check.log` | Fails cleanly with `STATE_MISMATCH` (`field phase: expected returned actual rejected`), exit `1`, zero leaks |
| Odin test binary + `otool -L` | `mise exec -- odin test odin/sigv4 -vet -keep-executable -out:.raven/sigv4/review-r3-sigv4-test` + `otool -L` | `0` | `/Users/taco/gits/tacogips/soko/.raven/sigv4/review-r3-test-keep.log`, `/Users/taco/gits/tacogips/soko/.raven/sigv4/review-r3-otool.log` | 49/49 passed; links only `Foundation` + `libSystem.B.dylib` |
| Lean direct (`Encoding.lean`) | `mise exec -- lean odin/sigv4/proofs/Encoding.lean` | `0` | `/Users/taco/gits/tacogips/soko/.raven/sigv4/review-r3-lean-encoding.log` | Clean (no `sorry`/`admit`/`axiom`) |
| Lean direct (`Sort.lean`) | `mise exec -- lean odin/sigv4/proofs/Sort.lean` | `0` | `/Users/taco/gits/tacogips/soko/.raven/sigv4/review-r3-lean-sort.log` | Clean (no `sorry`/`admit`/`axiom`) |
| Quint typecheck & deterministic tests | `mise exec -- quint test odin/sigv4/model/sigv4.qnt` + `quint typecheck` | `0` | `/Users/taco/gits/tacogips/soko/.raven/sigv4/review-r3-quint-test.log`, `/Users/taco/gits/tacogips/soko/.raven/sigv4/review-r3-quint-typecheck.log` | 3/3 deterministic runs passing; typecheck clean |

---

## Round 2 Findings Disposition

| Round 2 Finding | Status | Evidence |
| --- | --- | --- |
| **R2-1 (Medium):** Witness reachability & `canon_has_signature` in presign mode | **Resolved** | Coordinator added saturating `calls` and 3 deterministic runs (`tokenIsolationTest`, `expiryTest`, `postSignFailureTest`) covering all 5 witnesses (`quint test` 3/3 pass); Round 3 guarded `canon_has_signature' = (in_prior_auth and op == "sign_headers")` at `model/sigv4.qnt:148`. |
| **R2-2 (Medium):** Doc sync & factual discrepancies | **Resolved (Round 2); Needs Round 3 Sync** | Coordinator synced Round 2 status and fixed Round 2 inaccuracies (`ascii_fields` header comment in `differential_test.odin:6`, `tests.md:100`). Round 3 docs now need syncing with the newly verified Round 3 runs (see R3-1). |
| **R2-3 (Medium):** OOM sweep, Lean proofs (`Encoding.lean` & `Sort.lean`), Raven ITF replay | **Resolved** | Coordinator added `requestPath` and dot-segment lemmas to `Encoding.lean:364-372`. Round 3 added `oom_sweep_test.odin`, `Sort.lean` uniqueness/comparator/`omit_signature` proofs (37 theorems), and `replay/` ITF driver with real allocation fault injection (`Replayed 100 traces (sigv4) leaks=0 bad_frees=0`). |
| **R2-4 (Low):** Visibility, explicit `Host` note, STS scratch zeroing | **Partially Resolved** | Explicit caller `Host` validation note added at `implementation.md:63-66`. Internal helper visibility and STS scratch zeroing remain open (see R3-2). |

---

## Remaining Actionable Findings (Non-Blocking)

### Medium

#### R3-1. Sync `odin/sigv4/implementation.md` and `odin/sigv4/tests.md` with verified Round 3 status and fix broken `-vet` command
- Both docs still mark Round 3 as uncompiled/unverified (`implementation.md:8-14`, `tests.md:13-17,76`) because the implement/test steps could not execute commands. Update both to record the passing Round 3 `mise run test:signing` and `mise run parity:signing` runs and `.raven/sigv4/review-r3-*.log` evidence.
- Fix six factual discrepancies introduced or left stale during Round 3:
  1. **`tests.md:29` command fails (`exit 1`):** `mise exec -- odin build odin/sigv4/replay -vet -out:.raven/sigv4/replay/sigv4-replay` fails because `-vet` also checks imported `vendor/raven/quint-odin` (`replay.odin`, `contract.odin`, `itf.odin`). Change to `mise exec -- odin build odin/sigv4/replay -vet-packages:main -vet -out:.raven/sigv4/replay/sigv4-replay` or document the integrated gate command `RAVEN_RUNNER=odin/sigv4/replay .raven/raven quint test odin/sigv4/model/sigv4.qnt inv_all 100 60 12345` (already wired in `mise.toml:144`).
  2. **`implementation.md:206-212` contradicts Round 3 `Sort.lean`:** The "Proofs" section still claims *"the order axioms for byte-lexicographic comparison are hypotheses, not proved"*, *"`omit_signature` filtering ... are outside the proofs"*, and *"`Sort.lean` ... does not prove the `(name, value)` comparator"*. All three are now proved in `Sort.lean` (37 theorems, axiom-clean).
  3. **Stale counts (`implementation.md:70,74`, `tests.md:5,9`):** Still report 47 native tests and 10 sorting theorems instead of **49 native tests** and **37 sorting theorems** (plus 100-trace ITF replay in `mise run test:signing`).
  4. **Incomplete Files table (`implementation.md:109-124`):** Does not list `differential_test.odin`, `oom_sweep_test.odin`, or `replay/{types,adapter,main}.odin`.
  5. **Stale witness budget reference (`tests.md:37`):** Refers to *"the budgets in `model/sigv4.qnt`"*, which the coordinator replaced with the three deterministic `run` tests executed by `quint test`.
  6. **Stale gate note (`tests.md:46`):** `mise.toml:140,144` already runs `.raven/raven lean prove odin/sigv4/proofs/Sort.lean` (which does not hardcode a theorem count) and `RAVEN_RUNNER=odin/sigv4/replay .raven/raven quint test ...`.

---

### Low

#### R3-2. Complete deferred R2-4 hardening (STS scratch zeroing and package-private helper visibility)
- **STS scratch buffer zeroing:** Pass `zero = true` to `buf_destroy` for scratch buffers that temporarily hold `creds.session_token`: `canonical` in `sign.odin:352`, and `query`, `canonical`, `out` in `presign.odin:121,179,218`.
- **Internal helper visibility:** Mark non-API helpers `@(private = "package")` (e.g., `fill_trace`, `clone_headers`, `first_error`, `put_pair`, `index_byte`, `put_digits`, `civil_from_days`, `Span`, `Pair`, `pair_less`, `merge_sort`, `string_less`, `remove_header`, `set_header`, `put_collapsed`, `canonical_request_into`, `string_to_sign_into`, `decode_into`, `encode_bytes`, `parse_uri`, `Uri_Parts`, `validate_*`, `u64_decimal`, `bytes_of`), and mark `fail_allocator_proc` (`differential_test.odin:1384`) `@(private)` to match `Fail_Allocator`.
  - Keep exported symbols imported by downstream `odin/s3` (`Buf`, `buf_*`, `encode_into`, `sha256`, `digest_hex`, `hex_lower`, `valid_field_value`, plus the public signing/presigning API) **and** by `odin/sigv4/replay` (`sign_impl`, `presign_impl`, `Trace`, `trace_destroy`, `MAX_PRESIGN_EXPIRES`; `find_header` and `eq_fold` are also currently imported by `replay/main.odin:328,356` and can either stay public or be replaced by small local helpers in `replay/main.odin`).
  - Move the explicit caller `Host` validation note (`implementation.md:63-66`) out of the "R2-4 not done" bullet into the main "Behaviour and deliberate deviations from Rust" section.

#### R3-3. Optional replay & OOM-test hardening
- **`raven-quint codegen` manifest (`odin/sigv4/replay/`):** `types.odin` and `adapter.odin` are hand-written (correctly matching `model/sigv4.qnt` today, verified on 100 traces). Adding a codegen manifest and generating them via `raven-quint codegen` enables `check-codegen` drift detection if `model/sigv4.qnt` evolves.
- **Validation-rejection cleanliness in replay (`odin/sigv4/replay/main.odin:484-488`):** When `run_call` returns `err != .None` in `do_validate`, explicitly assert `head.headers == nil && url == "" && h.trace.canonical_request == "" && h.trace.string_to_sign == "" && h.trace.signature == ""` (matching `run_fault` at lines 444-445) rather than relying on `result_text` returning `"none"` in `.Rejected`.
- **OOM sweep trace assertions (`odin/sigv4/oom_sweep_test.odin:78-79,145-148`):** Also check `got_trace.string_to_sign == ""` in `test_allocation_failure_sweep_payloads_and_trace` and `fa.failed`, `got_trace.string_to_sign == ""`, `got_trace.signature == ""` in `test_allocation_failure_presign_with_trace` (note `Tracking_Allocator` already verifies zero leaked allocations on every failing index).

---

## Summary of Strengths

- **End-to-end formal + empirical assurance:** Standalone Lean 4 proofs (`Encoding.lean` 77 theorems, `Sort.lean` 37 theorems, standard axioms only), Quint state-machine model (1000×60 `inv_all` clean, 3/3 deterministic witness tests passing), and real Raven ITF trace replay (100×60 traces, 6,100 states, all 8 actions and all 3 `ComputeFail` phases mapped to real allocation fault injection with `leaks=0 bad_frees=0`).
- **Exact parity & memory safety:** 49/49 native Odin tests (including exhaustive OOM sweeps across all 4 payload modes and trace rollback), 3/3 AWS golden fixtures, and 768/768 Rust+Python corpus vectors match byte for byte in debug and `-o:speed`; zero leaks, zero bad frees, zero external runtime dependencies (`Foundation` and `libSystem.B.dylib` only).
- **Sound replay methodology:** The replay driver strictly separates `Action` decoding from `Expected` decoding, recomputes token sensitivity by running an un-tokenized real call (`digest_class`), verifies canonical request contents against the real trace, and catches injected state mismatches (`STATE_MISMATCH`, exit `1`).
