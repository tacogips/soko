# Bounded S3 Uploads: Independent Review

**Verdict: REQUEST CHANGES**

All planned offline verification checks compiled, proved, model-checked, replayed, and passed under memory tracking (0 leaks, 0 bad frees, 0 `-vet` warnings, 78/78 `odin/s3` tests, 7/7 replay tests, 14/14 ITF traces replayed, 77 kernel-audited Lean theorems with standard axioms only). However, independent inspection against `odin/s3/multipart/design.md` and the Rust contracts in `.raven/soko-baseline` and `.raven/bukko-storage` found **3 high-severity invariant violations** and **5 medium-severity defects** in production code and model/test coverage that must be fixed before acceptance.

---

## Verification Evidence

All commands were executed offline (`MISE_OFFLINE=1`) from `/Users/taco/gits/tacogips/soko` in foreground sessions with complete logs under `.raven/s3-multipart/`:

| Check | Command | Complete Log Path | Exit | Result |
| --- | --- | --- | --- | --- |
| Lean proofs | `mise exec -- lean odin/s3/multipart/Upload.lean` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/lean.log` | 0 | Elaborated cleanly (0 errors/warnings). |
| Lean kernel axiom audit | `mise exec -- sh -c 'PATH="/Users/taco/.local/share/mise/installs/github-leanprover-lean4/4.36.0/bin:$PATH" python3 lean-odin/audit_axioms.py axioms odin/s3/multipart/Upload.lean'` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/lean-axioms.log` | 0 | 96 declarations, 77 theorems; only `propext`, `Classical.choice`, `Quot.sound`. |
| Quint typecheck | `mise exec -- raven-quint check odin/s3/multipart/upload.qnt` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/quint-check.log` | 0 | Passed cleanly. |
| Quint `*_run` scenarios | `mise exec -- quint test odin/s3/multipart/upload.qnt --backend typescript --match '.*_run$' --out-itf '.raven/s3-multipart/{test}.itf.json'` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/quint-test.log` | 0 | 13/13 `*_run` tests passed, 13 ITF traces written. |
| Quint simulation (`safe`) | `mise exec -- quint run odin/s3/multipart/upload.qnt --invariant=safe --seed=12345 --max-samples=1000 --max-steps=80 --out-itf=.raven/s3-multipart/sample.itf.json` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/quint-run.log` | 0 | 0 violations (344.6 s; trace length min=2, avg=3.20, max=40; see Finding M5). |
| Odin `s3` tests (default) | `mise exec -- odin test odin/s3 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/s3-multipart/s3-tests` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/s3-tests.log` | 0 | 78/78 tests passed, 0 memory issues. |
| Odin `s3` tests (`-o:speed`) | `mise exec -- odin test odin/s3 -o:speed -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/s3-multipart/s3-tests-speed` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/s3-tests-speed.log` | 0 | 78/78 tests passed, 0 memory issues. |
| Odin `s3` `-vet` check | `mise exec -- odin check odin/s3 -vet -no-entry-point` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/s3-vet.log` | 0 | Clean. |
| Replay driver tests | `mise exec -- odin test odin/s3/multipart/replay -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/s3-multipart/replay-tests` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/replay-tests.log` | 0 | 7/7 tests passed, 0 memory issues. |
| Replay driver `-vet` check | `mise exec -- odin check odin/s3/multipart/replay -vet` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/replay-vet.log` | 0 | Clean. |
| Replay driver build | `mise exec -- odin build odin/s3/multipart/replay -out:.raven/s3-multipart/replay` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/replay-build.log` | 0 | Built cleanly. |
| ITF replay (all traces) | `.raven/s3-multipart/replay .raven/s3-multipart/*.itf.json` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/replay.log` | 0 | 14/14 traces replayed cleanly (all 13 `*_run` traces + 40-state `sample.itf.json`). |

*Not run in this step (coordinator-owned):* `mise run test` and the independent offline loopback fixture (`tests/signing/multipart.py` / `tests/multipart/main.odin`).

---

## Actionable Findings

### High Severity (Blocking)

#### H1. Confirmed commit followed by local ETag allocation failure reports `Commit_Unknown` and triggers `AbortMultipartUpload` (Invariant 5)
* **Where:** `odin/s3/multipart_wire.odin:209-213` (`eval_complete`), `odin/s3/multipart_wire.odin:217-227` (`eval_single`), `odin/s3/multipart_plan.odin:534-580` (`Complete_Result`, `Single_Result`), `odin/s3/multipart/upload.qnt:231-247`.
* **Contract violated:** `design.md` Invariant 5: *"A confirmed commit disarms abort immediately, even if local output ownership later fails. Report Committed with that local error. Never claim rollback."*
* **What happens:** After HTTP 200 proves a commit (`CompleteMultipartUploadResult` with a valid strong ETag, or 200 Single PUT with a parseable ETag), `clone_bytes(transmute([]u8)e.tag, c.allocator)` can return `.Allocation`. Both `eval_complete` and `eval_single` return `Xfer_Result.Lost` in that branch. For `Complete`, `ctl_apply` sets `effect = .Commit_Unknown` and enters `Aborting`, causing `finish` to issue `DELETE ?uploadId=...` on an already-committed upload. For `Single`, `ctl_apply` sets `effect = .Commit_Unknown` instead of `.Committed`. `test_upload_allocation_fault_sweep` did not catch this because lines 1494–1497 permit `DELETE <= 1` and only assert `POST == 0` when `fl.effect == .None`.
* **Fix:** Add a distinct controller outcome (or post-commit local-failure path in `Ctl`, `upload.qnt`, and `replay/`) where a confirmed commit disarms the session (`session = .Disarmed`, `effect = .Committed`, `abort = .Unneeded`, `phase = .Failed`, `cause = .Local`, zero `Put_Result`, `err = .Allocation`) without ever entering `.Aborting`. Extend `test_upload_allocation_fault_sweep` to assert `fl.effect == .Committed` and `DELETE == 0` whenever a 200 Complete succeeded before the allocation fault.

#### H2. `eval_create` returns `.Local` (no remote effect, no abort) after HTTP 200 Create when the longest part URI exceeds `MAX_TARGET_BYTES` (Invariants 4 & 5)
* **Where:** `odin/s3/multipart_wire.odin:177-182` (`eval_create`).
* **Contract violated:** `design.md` Invariant 4 (*"Arm cleanup as soon as a trustworthy ID is obtained... If Create might have succeeded without a trustworthy ID, report Session_Unknown"*) and Invariant 5 (*"A known pre-dispatch local failure has no remote effect"*).
* **What happens:** By line 178, `CreateMultipartUpload` has already returned HTTP 200 with a valid `UploadId`, and `ev.abort_uri` has already been built within `MAX_TARGET_BYTES` (lines 171–176). When `len(base) + len("?partNumber=10000&uploadId=") + len(enc) > MAX_TARGET_BYTES`, `eval_create` destroys `ev` and returns `.Local, .Limit`. The controller transitions to `.Failed` with `session = .None` and `effect = .None`, leaking the live remote session without issuing `AbortMultipartUpload` and falsely reporting no remote effect.
* **Fix:** Because `ev.abort_uri` is valid, keep `ev`, arm the session (`Create_Result .Ok`), and immediately fail locally (`local_fail(m, .Limit, .Create, 0, .Limit)`) so the controller cleans up via `Aborting`. (Only if `abort_uri` itself cannot be built should `eval_create` return `.Lost` / `Session_Unknown`; never `.Local` after a 200 Create.)

#### H3. `run_once` does not recheck write capability or signed mode on every exchange (Invariant 1)
* **Where:** `odin/s3/client.odin:619-671` (`run_once`).
* **Contract violated:** `design.md` Invariant 1: *"Recheck write on every exchange including abort... Reject anonymous mode for these new calls."*
* **What happens:** `upload_impl` checks `cl.auth == .Signed` and `capability_for(.Put_Object) in cl.caps` once at preflight (`multipart.odin:906-907`), but `run_once` never checks `capability_for(s.op) in c.caps` or `c.auth == .Signed` before signing and dispatching. Furthermore, `run_once` is publicly exported (not `@(private = "package")`), so any caller can invoke it without authorization checks.
* **Fix:** Mark `Attempt_Info`, `run_once`, and `client_sleep` `@(private = "package")`, and recheck `c.auth != .Signed` (returning `.Invalid_Credentials`, `info.kind = .Local`, `info.dispatched = false`) and `capability_for(s.op) not_in c.caps` (returning `.Policy_Denied`, `info.kind = .Local`, `info.dispatched = false`) at the top of `run_once` before touching the clock or signer. Also verify `len(cl.secret) > 0` in `upload_impl` preflight.

---

### Medium Severity

#### M1. `part_tag` omits XML 1.0 character safety validation (Invariant 4)
* **Where:** `odin/s3/multipart_wire.odin:87-95` (`part_tag`).
* **Contract violated:** `design.md` Invariant 4 table: UploadPart requires *"strong, quoted, nonempty and XML-safe after outer OWS removal"*.
* **What happens:** `part_tag` checks `parse_etag(v)` and `utf8.valid_string(v)`, which admits non-XML-1.0 Unicode scalars `U+FFFE` and `U+FFFF`. Those tags are accepted at `.Part` and later rejected by `s3xml.valid_xml_text` during `build_complete_xml`, misreporting `.Limit` at `.Complete` instead of `.Invalid_Response` at `.Part`.
* **Fix:** Replace `!utf8.valid_string(v)` with `!s3xml.valid_xml_text(transmute([]u8)v)` in `part_tag` (and add a unit test).

#### M2. Cancellation polling gaps before file open, after retry backoff, on worker retry wakeups, and on Complete retries (Invariant 5)
* **Where:** `odin/s3/multipart.odin:935-950` (`upload_impl`), `529-538` (`do_single`), `580-590` (`do_create`), `633-642` (`do_complete`), `370-375` (`run_part`), `694-716` (`flow_probe`); `odin/s3/multipart_plan.odin:541-548`; `odin/s3/multipart/upload.qnt:234-236`.
* **Contract violated:** `design.md` Invariant 5: *"Poll cancellation before source access, between reads, before dispatch, around backoff, while draining and before Complete."*
* **What happens:**
  1. `upload_file` calls `sys_open`, `sys_fstat`, and allocates all slot buffers before `poll_cancel` is ever called.
  2. `do_create` and `do_single` poll cancellation before `sleep_retry`, but not after `sleep_retry` before resending; cancellation raised during sleep still dispatches another request.
  3. `flow_probe` does not poll cancellation between the 1-byte probe and `do_single` / `do_create`.
  4. `run_part` does not check `failed_now(m)` after `client_sleep` before sending another part retry PUT, so a worker sleeping when another part fails or the upload is cancelled still issues an extra HTTP PUT after failure.
  5. `do_complete` / `ctl_apply` / `upload.qnt` retry `CompleteMultipartUpload` after a *definitive* retryable service rejection (e.g., 200 `<Error><Code>InternalError</Code></Error>`) even when `cancelled` is already true. An in-flight commit must be allowed to resolve and win if proven, but starting a *new* Complete retry after a definitive rejection while cancelled violates *"around backoff ... and before Complete"*.
* **Fix:** Poll cancellation before `sys_open` (and before large buffer allocation), before `do_single`/`do_create`, after `sleep_retry` in `do_create`/`do_single`/`do_complete`, and check `failed_now(m)` after `client_sleep` in `run_part`. In `ctl_apply` and `upload.qnt`, treat `Complete_Result .Retryable` with `c.cancelled` the same as `Create_Result`/`Single_Result` (transition to `.Cancelled` -> `.Aborting`, since the prior Complete definitively failed).

#### M3. `flow_file_multipart` probes before draining workers and misclassifies `fstat` I/O errors as `source_changed` (Invariant 3)
* **Where:** `odin/s3/multipart.odin:834-852` (`flow_file_multipart`).
* **Contract violated:** `design.md` Invariant 3: *"drain workers and probe one extra byte before completion. Recheck handle length for shrinkage after buffering."*
* **What happens:**
  1. `flow_file_multipart` performs the 1-byte growth probe and `sys_fstat` recheck immediately after dispatching the last part rather than after `wait_idle(m)`, missing source mutations that occur while the final parts are still uploading.
  2. If `sys_fstat(m.fd, &st) != 0` at line 845, line 847 sends `Ctl_Event{op = .Source_Check, flag = false}`, which sets `ctl.cause = .Source_Changed`. `finish` then reports `f.source_changed = true` alongside `f.err = .File_Io`, falsely blaming a source mutation for an OS I/O error.
* **Fix:** Call `wait_idle(m)` (and bail out if `failed_now(m)` or `poll_cancel(m)`) before probing and `fstat`ing. When `sys_fstat != 0`, use `local_fail(m, .File_Io, .Read, 0, .Source_Io)` instead of `Source_Check{flag = false}`.

#### M4. Post-dispatch framing/limit failures on Abort are reported as `Abort.Failed` instead of `Abort.Unknown` (Invariant 4 & 5)
* **Where:** `odin/s3/multipart_wire.odin:107-109` (`classify`).
* **Contract violated:** `design.md` Invariant 5: *"Record Failed for local failure or explicit rejection and Unknown for lost cleanup evidence."*
* **What happens:** After `info.dispatched == true`, if the Abort response fails with `http.Error.Invalid_Framing`, `.Length_Mismatch`, `.Limit`, or `.Allocation` (`info.kind == .Local`), `classify` hits `if kind == .Part || kind == .Abort { return .Rejected }`, which `Abort_Result` maps to `Upload_Abort.Failed` instead of `Upload_Abort.Unknown` even though the DELETE was dispatched and the response evidence was lost/corrupted.
* **Fix:** In `classify` `case .Trust, .Local:`, return `.Lost` for `.Abort` (keeping `.Rejected` for `.Part`), since pre-dispatch failures and `.Trust` were already returned as `.Local` at lines 101–103.

#### M5. Quint random sampling is slow and shallow due to 7-way flat `nondet` and infinite `cancel` stuttering
* **Where:** `odin/s3/multipart/upload.qnt:220-223` (`tCancel`), `341-350` (`step`); `odin/s3/multipart_plan.odin:513-522`.
* **Observation:** `quint run --invariant=safe --seed=12345 --max-samples=1000 --max-steps=80` took **344.6 seconds** (3 traces/s) with an average trace length of **3.20**. In `sample.itf.json` (the 40-state max trace), states 6 through 38 (33 consecutive steps) are repeated no-op `cancel` transitions while `phase == "aborting"` and `cancelled` is already `true`. Because `step` draws uniformly from a flat 7-way cross-product (`17 × 4 × 3 × 2 × 2 × 5 × 7 = 28,560` combinations) where almost all tuples are disabled, random sampling rarely reaches deep multi-part / completion / retry states.
* **Fix:** Guard `tCancel` (and `Ctl_Op.Cancel` if mirrored) or the `step` branch with `not(st.cancelled)` (or structure `step` using `any { ... }` per action drawing only the parameters relevant to that action) so simulation runs in seconds and achieves deep state-space coverage.

---

### Low Severity & Cleanup

#### L1. Excess public exports and dead code in `odin/s3`
* **Where:** `odin/s3/client.odin:607,619,674` (`Attempt_Info`, `run_once`, `client_sleep`), `odin/s3/multipart_plan.odin:96,103,124` (`Plan_Limits`, `PROD_LIMITS`, `plan_core`), `odin/s3/multipart_wire.odin:15-248`.
* **Issue:** `design.md` specifies a frozen public surface, package-private integration in `client.odin`, and keeping reduced limits private (`upload_file_limits` and `upload_reader_limits` are properly `@(private = "package")`). Currently `Attempt_Info`, `run_once`, `client_sleep`, `Plan_Limits`, `PROD_LIMITS`, `plan_core`, and all wire helpers are publicly exported. Also:
  * `plan_core` does not guard against `lim.max_parts == 0` or `lim.min_part == 0` (division by zero if called directly outside `plan_upload`).
  * `Outcome` (`multipart_wire.odin:28-32`) is unused dead code.
  * `as_header_pairs` (`multipart_wire.odin:34-36`) duplicates `as_pairs` (`client.odin:222`).
* **Fix:** Mark non-frozen internal helpers `@(private = "package")` (keeping only the symbols required by `odin/s3/multipart/replay` exported), remove `Outcome` and `as_header_pairs`, and guard `lim.max_parts == 0 || lim.min_part == 0` in `plan_core`.

#### L2. Minor Lean & replay correspondence gaps
* **`Upload.lean`:** All 77 theorems are sound and kernel-verified without `sorry`/admits/custom axioms. Two minor scope gaps vs `design.md`:
  1. `chunks` (`Upload.lean:211-294`) models stream slicing (`take D` / `drop D`) rather than explicitly modeling the threshold `T ≤ D` probe + 1-byte carry state transition in `flow_probe`.
  2. `Upload.lean` proves `u64` and `u32` fit obligations (`extent_fits_u64`, `slots_fit_u64`, `count_fits_u32`) but omits an explicit `int` (`i64`, `2^63 - 1`) fit theorem (`plan_core` checks `max(int)` at runtime).
* **`upload.qnt` vs production:** `PROBE` allows `W = 2` slots in Quint while production uses `workers = 1` (superset, previously noted).
* **`replay/main.odin`:** `independent_safe` (`435-471`) omits independent checks of `part_tries`, `req_retries`, `attempts`, `eof_seen`/`verified`, and `session == .Unknown <-> effect == .Session_Unknown` (those are still checked by `s3.ctl_safe`, which `compare` also invokes). `rd_set` and `rd_tries` do not reject duplicate JSON set elements or duplicate map keys.

---

## Frozen Declarations, Functional Parity & Ownership Summary

* **Frozen public API (`design.md:23-64`):** Every constant, callback type, struct, enum, and procedure signature (`MIN_MULTIPART_PART_SIZE`, `MAX_MULTIPART_PART_SIZE`, `MAX_MULTIPART_PARTS`, `Upload_Read`, `Upload_Cancel`, `Upload_Reader`, `Upload_Options`, `Upload_Mode`, `Upload_Plan`, `Upload_Stage`, `Upload_Effect`, `Upload_Abort`, `Upload_Failure`, `default_upload_options`, `plan_upload`, `upload_file`, `upload_reader`) matches `design.md` exactly. Existing `Client`, `Error`, `Put_Result`, `put_result_destroy`, and existing single-transfer APIs are preserved unchanged.
* **Rust parity (`.raven/soko-baseline/crates/soko-client/src/upload.rs`, `soko-s3-core/src/xml.rs`, `.raven/bukko-storage/src/storage/s3_soko.rs`):** Initial-handle sizing, single-handle sequential reading and in-order SHA-256 hashing, growth/shrink detection, 1-byte threshold probe and carry preservation for readers, serial reader uploads with EOF check at the part cap (no part `M+1`), parallel file part uploads, ordered XML completion with single-layer escaping, 200 `<Error>` retry/rejection classification, and `Put_Result` digest/size/ETag reporting match the Rust contract and documented deliberate tightenings — subject to fixing H1–H3 and M1–M4 above.
* **Ownership, memory safety & concurrency (Invariant 6):** Audited all allocation/free pairs, file descriptor ownership (`close_src` is idempotent, `defer mp_destroy` covers every exit), worker lifecycle (`stop_workers` joins and destroys all started threads before return), and mutex locking around `m.ctl`, `m.slots`, `m.tags`, and `m.rec`. No data races, leaks, or double-frees were found; verified by `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` and `test_upload_allocation_fault_sweep`.

---

## Acceptance Matrix Test Gaps

Compared against `design.md`'s Offline Acceptance Matrix, the following scenarios still lack test coverage in `odin/s3/multipart_test.odin`:

1. **Preflight:** Write-only client (`Capabilities{.Write}`, no `.Delete`) succeeding through an `AbortMultipartUpload` cleanup path; `run_once` rejecting revoked/missing write capability.
2. **File:** Source shrinking or growing *within* `T` before Single PUT (verifying actual bytes/digest), and growing *beyond* `T` before Single PUT (`source_changed`, no PUT).
3. **Addressing & transport:** Virtual-host addressing mode and endpoints with a non-empty base path in the independent signing test; concurrent interleaving of two clients with distinct scopes.
4. **Part & Complete wire evidence:** Missing, duplicate, weak, and non-XML-safe (`U+FFFE`/`U+FFFF`) UploadPart ETag headers; oversized completion XML and aggregate tag-cap overflow; Complete responses with leading whitespace, wrong XML root, malformed XML (synthetic `InvalidResponse`), duplicate `<ETag>`, unquoted `<ETag>`, and mismatched `<Bucket>`/`<Key>` echoes; Create returning an oversized encoded upload ID (H2); post-200 Complete/Single OOM asserting `effect == .Committed` and zero aborts (H1).
5. **Retry & ambiguity:** 3xx redirect no-retry; lost Single PUT (`Commit_Unknown`); mixed HTTP 503 + 200 `<Error>` sharing one retry budget on Complete.
6. **Cancellation & fault injection:** Cancellation during fill, during backoff sleep (Create/Single/Part/Complete), during active parallel sends, and during pending Complete (verifying late proven commit wins while definitive rejection + cancel stops); injected file close, signing, and clock failures; allocation fault sweep on the threaded file path; file-descriptor leak checks.
7. **Coordinator-owned:** Full `mise run test` suite and independent offline loopback fixture (`tests/signing/multipart.py`) including split/truncated responses.

---

# Round 2 disposition

**Status: all findings addressed in source; nothing from round 2 has been executed.** In this session every `mise`, `odin`, `lean`, `quint` or `python` command required an approval that was not granted, so there is no compile, proof, model-check or test log for the round 2 edits. Each "Fixed" below means "the source change and its regression test are written and were checked by reading". The round 1 evidence table above applies to the round 1 sources only. Scope: `odin/s3/multipart_plan.odin`, `multipart_wire.odin`, `multipart.odin`, `client.odin` (the three bridge declarations only), `multipart_test.odin`, and `odin/s3/multipart/{design,implementation,tests,review}.md`, `Upload.lean`, `upload.qnt`, `replay/`. Not touched: `mise.toml`, `tests/multipart`, `tests/signing/multipart.py`, servers, dependencies.

## High

| ID | Disposition | Change | Regression test |
| --- | --- | --- | --- |
| H1 | Fixed | New controller event `Commit_Local` (model op `commit_local`, replay op). `eval_complete`/`eval_single` return `Ok` with a nonzero `err` when the commit is proven but the tag copy fails; `do_complete`/`do_single` call `commit_local`, which overwrites any earlier failure record and moves the controller straight to `Failed` with session `Disarmed`, effect `Committed`, cause `Local`, abort `Unneeded`. The abort path is unreachable afterwards. `ctl_safe`, `safe` and the replay's independent check allow `Committed` with a failure only in that shape. A fault *before* the response is parsed (allocation inside the XML parser) is still `Commit_Unknown` with an abort attempt, which is the honest answer: the client genuinely cannot tell. | The allocation sweep now asserts, for every failed run: a Complete or Single PUT on the wire is never `effect = None`; `Committed` implies `err = Allocation`, zero DELETE, `abort = Unneeded`, no `cleanup_failed`; and a fault that lands after a proven commit must occur (`committed_seen`) for both the Single and the two-part shape. Also `test_ctl_commit_local_keeps_the_commit_and_never_aborts`, Quint `commit_local_run`/`commit_local_single_run`, replay `test_commit_local_trace_replays`. |
| H2 | Fixed | `eval_create` keeps the evidence and returns `Ok` + `Limit` when only the longest part target does not fit (the abort URI already exists); `do_create` arms the session, then `local_fail(.Limit)` so the controller aborts. If the abort URI itself does not fit it is `Lost` (`Session_Unknown`), never `Local`. `do_create` now returns false when the controller failed. | `test_eval_create_arms_session_when_part_target_does_not_fit` (exact boundary ±1), `test_create_with_oversized_part_target_cleans_up_the_session` (end to end: one DELETE of exactly 8000 bytes, `abort = Succeeded`, `effect = None`, no part, no Complete). |
| H3 | Fixed | `run_once` rejects an unsigned client, empty access key/secret (`Invalid_Credentials`) and a missing operation capability (`Policy_Denied`) before the clock, signer or transport, reporting `dispatched = false`, kind `Local`. `Attempt_Info`, `run_once`, `client_sleep` are package private. `upload_impl` also requires a non-empty secret. `do_abort` additionally verifies, under the lock, an armed session, a validated cleanup URI and the `Aborting` phase, else it records a failed (not attempted) cleanup. Delete capability is still never required. | `test_run_once_rechecks_signing_and_capability`, `test_write_revoked_mid_upload_blocks_every_later_mutation` (no part 2, no Complete, no DELETE after revocation; `abort = Failed`), `test_write_only_client_cleans_up_its_session`. |

## Medium

| ID | Disposition | Change | Regression test |
| --- | --- | --- | --- |
| M1 | Fixed | `part_tag` uses `s3xml.valid_xml_text`, so U+FFFE/U+FFFF and every non-XML-1.0 scalar fail at stage Part with `Invalid_Response` instead of a late `Limit` at Complete. | `test_part_tag_requires_xml_safe_text`, `test_unsafe_part_tag_fails_at_the_part_stage`. |
| M2 | Fixed (five parts) | (1) Poll before `sys_open` (direct cancelled failure, stage Validate) and again after authorization before any buffer. (2) `poll_cancel(idle = true)` after each sleep in Create, Single and Complete; the controller's idle `Cancel` fails the request before the next attempt. (3) Poll between the probe/close and `do_single`/`do_create`. (4) `run_part` checks `failed_now` after its sleep and polls the hook itself when inline, so no extra PUT follows a sibling failure or cancellation. (5) `Complete_Result Retryable` while cancelled now fails `Cancelled` (Aborting); a proven commit still wins. Model and replay updated (`tCancel(idle)`, `tCompleteResult`). | `test_cancel_is_polled_before_the_source_is_opened`, `..._before_the_large_buffers_exist` (peak memory < 1 MiB for an 8 MiB plan), `..._between_the_probe_and_the_first_request`, `test_cancel_during_backoff_never_sends_another_request` (Create, Single, Complete, inline Part), `test_cancel_with_a_pending_complete_stops_only_after_a_definitive_rejection`, `test_sleeping_worker_stops_after_a_sibling_failure` (real threads, overlap kept), `test_ctl_cancel_and_complete_retry`, Quint `idle_cancel_*_run`, `cancel_retryable_complete_run`, `cancel_commit_wins_run`, replay `test_idle_cancel_trace_replays`. |
| M3 | Fixed (a); partly tested (b) | (a) `flow_file_multipart` runs `wait_idle`, then the failure/cancellation check, before the growth probe and handle-length check. (b) An `fstat` failure is `local_fail(.File_Io, Source_Io)`; `Source_Check{flag = false}` is only used for a real length mismatch or growth. | `test_source_change_during_the_final_parts_is_seen_with_parallel_workers` (append and truncate while the last part uploads, two workers). **Gap:** (b) has no forcing test: the production path calls libc `fstat` directly, so an `fstat`-only failure cannot be injected without a new hook, which was not added to avoid widening the production surface. The branch is the same `local_fail(.File_Io, ..., .Source_Io)` call as a failed probe read, and the controller side is covered by the `local_fail source_io` Quint transitions. |
| M4 | Fixed | `classify` maps a dispatched `Local`-kind failure of every non-part request, abort included, to `Lost`; parts keep `Rejected`; pre-dispatch and trust failures stay `Local`. | `test_abort_with_lost_evidence_is_unknown` (framing, length, limit, allocation, socket, truncation), `test_classify_maps_every_attempt_kind`. |
| M5 | Fixed, unmeasured | `step` is an `any` of per-operation actions drawing only the inputs each operation reads (no 28,560-tuple flat draw); a `cancel` that changes nothing is no longer a transition, removing the 33-step stutter. The speed-up and depth were **not measured** (cannot run Quint here); expect a large reduction from 344.6 s. | Run `quint run ... --invariant=safe --seed=12345 --max-samples=1000 --max-steps=80` and compare against round 1 (344.6 s, average length 3.20). |

## Low

| ID | Disposition | Change |
| --- | --- | --- |
| L1 | Fixed | Package-private: `Plan_Limits`, `PROD_LIMITS`, `plan_core`, `part_extent`, `MAX_UPLOAD_CONCURRENCY`, `READ_SLICE_BYTES`, every wire helper/type/constant, `Attempt_Info`, `run_once`, `client_sleep`. Still exported because `odin/s3/multipart/replay` is a separate package: `ceil_div`, the controller types and procedures. `Outcome` and `as_header_pairs` removed (`as_pairs` is used). `plan_core` rejects `min_part == 0`, `max_part < min_part`, `max_parts == 0`, `max_workers < 1` (`test_plan_core_rejects_degenerate_limits`). |
| L2 Lean | Fixed | `size_fits_int`, `counts_fit_int` (signed 64-bit `int`), plus `probe_split`, `probe_single_iff`, `probe_consumed` modeling the threshold probe (Single iff nothing remains after T; exactly T+1 consumed at Create). Elementary proofs only (`omega`, `List.take_append_drop`, `List.length_*`); not machine-checked this round. |
| L2 Quint | Fixed | Per-configuration `workers`; `PROBE1` models the single slot production uses and `serial_probe_run` exercises it. `PROBE` (two slots) is retained so the thirteen fixed runs are unchanged. |
| L2 replay | Fixed | Independent checks of `part_tries`, `req_retries`, `attempts`, `eof_seen`/`verified`, `session Unknown <-> effect Session_Unknown`, abort/commit exclusion and the post-commit failure shape; duplicate set elements and duplicate map keys exit 2; `workers` validated (1..2). Tests listed in `tests.md`. |

## Acceptance-matrix gaps (list above)

* Covered now: write-only client through Abort and revoked write (gap 1); concurrent interleaving of two clients with distinct scopes (gap 3, partly); part-tag XML safety, oversized encoded id (H2), post-200 OOM commit (gap 4, partly); cancellation during backoff of every request kind, during a worker's backoff, and with a pending Complete (gap 6, partly); descriptor leak checks (gap 6).
* Still open: source shrinking or growing *within* T before a Single PUT (needs a production hook between size and read); virtual-host addressing and a non-empty base path in the independent signing test (the H2 test uses a long path-style base path but is not a signature check); missing/duplicate-tag Complete matrix rows (wrong root, leading whitespace, duplicate `<ETag>`, unquoted `<ETag>`, mismatched echoes), oversized completion XML and aggregate tag cap; 3xx no-retry; lost Single PUT (`Commit_Unknown`); mixed 503 + 200 `Error` sharing one budget; injected close, signing and clock failures; allocation sweep on the threaded path; and the coordinator's `mise run test`, `test:multipart`, `test:storage` and loopback fixture.
* Frozen declarations: unchanged. `Upload_*`, `MIN/MAX_*`, `default_upload_options`, `plan_upload`, `upload_file`, `upload_reader`, `Client`, `Error`, `Put_Result` and `put_result_destroy` match `design.md` and round 1.

## Verdict for round 2

Not yet acceptable as verified: the source and tests answer every finding, but compile, Lean, Quint and Odin test results are required before the verdict can change from REQUEST CHANGES. The commands are in `implementation.md` ("Unverified in round 2").

---

# Round 2 Independent Review & Verification

**Verdict: APPROVE**

Every Round 1 blocking and non-blocking finding (**H1–H3**, **M1–M5**, **L1–L2**) has been independently audited against the Round 2 sources and verified end-to-end offline (`MISE_OFFLINE=1`). All 15 foreground checks — Lean elaboration and kernel axiom audit, Quint typecheck, all 21 `*_run` scenarios (with the 13 original runs unchanged), 1,000- and 10,000-sample Quint invariant runs, `odin/s3` `-vet` and unit tests (default and `-o:speed`, 99/99 tests, 0 leaks, 0 bad frees), `odin/s3/multipart/replay` `-vet`, unit tests (12/12), and ITF replay (22/22 traces), plus `mise run test:multipart` (including 100 random Quint traces replayed against the real `s3.Ctl`) and `mise run test:storage` (including `tests/signing/multipart.py` loopback verification in default and `-o:speed` builds) — exited **0** with complete logs under `.raven/s3-multipart/r2/`. No new blocking or medium-severity defects were found.

---

## Round 2 Verification Evidence

All commands were executed offline (`MISE_OFFLINE=1`) from `/Users/taco/gits/tacogips/soko` with complete logs recorded after process exit:

| Check | Command | Complete Log Path | Exit | Result |
| --- | --- | --- | --- | --- |
| Odin `s3` `-vet` check | `mise exec -- odin check odin/s3 -vet -no-entry-point` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/r2/s3-vet.log` | 0 | Clean (0 errors/warnings). |
| Replay driver `-vet` check | `mise exec -- odin check odin/s3/multipart/replay -vet` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/r2/replay-vet.log` | 0 | Clean (0 errors/warnings). |
| Lean proofs | `mise exec -- lean odin/s3/multipart/Upload.lean` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/r2/lean.log` | 0 | Elaborated cleanly (0 errors/warnings). |
| Lean kernel axiom audit | `mise exec -- sh -c 'PATH="/Users/taco/.local/share/mise/installs/github-leanprover-lean4/4.36.0/bin:$PATH" python3 lean-odin/audit_axioms.py axioms odin/s3/multipart/Upload.lean'` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/r2/lean-axioms.log` | 0 | 106 declarations, 87 theorems; only `propext`, `Classical.choice`, `Quot.sound`. |
| Quint typecheck | `mise exec -- raven-quint check odin/s3/multipart/upload.qnt` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/r2/quint-check.log` | 0 | Passed cleanly. |
| Quint `*_run` scenarios | `mise exec -- quint test odin/s3/multipart/upload.qnt --backend typescript --match '.*_run$' --out-itf '.raven/s3-multipart/r2/{test}.itf.json'` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/r2/quint-test.log` | 0 | 21/21 `*_run` tests passed (103 ms); 21 ITF traces written. |
| Quint simulation (`safe`, 1k) | `mise exec -- quint run odin/s3/multipart/upload.qnt --invariant=safe --seed=12345 --max-samples=1000 --max-steps=80 --out-itf=.raven/s3-multipart/r2/sample.itf.json` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/r2/quint-run.log` | 0 | 0 violations in **250 ms** (4,000 traces/s; min=2, avg=2.73, max=9) — **1,378× faster** than Round 1's 344.6 s. |
| Quint simulation (`safe`, 10k) | `mise exec -- quint run odin/s3/multipart/upload.qnt --invariant=safe --seed=12345 --max-samples=10000 --max-steps=80` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/r2/quint-run-10k.log` | 0 | 0 violations in 3.74 s (2,673 traces/s; min=2, avg=2.74, max=14; reached multi-part + retry + verified + disarmed paths). |
| Odin `s3` tests (default) | `mise exec -- odin test odin/s3 -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/s3-multipart/r2/s3-tests` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/r2/s3-tests.log` | 0 | 99/99 tests passed in 163.6 ms; 0 leaks, 0 bad frees. |
| Odin `s3` tests (`-o:speed`) | `mise exec -- odin test odin/s3 -o:speed -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/s3-multipart/r2/s3-tests-speed` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/r2/s3-tests-speed.log` | 0 | 99/99 tests passed in 121.9 ms; 0 leaks, 0 bad frees. |
| Replay driver tests | `mise exec -- odin test odin/s3/multipart/replay -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/s3-multipart/r2/replay-tests` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/r2/replay-tests.log` | 0 | 12/12 tests passed in 2.4 ms; 0 leaks, 0 bad frees. |
| Replay driver build | `mise exec -- odin build odin/s3/multipart/replay -vet -out:.raven/s3-multipart/r2/replay` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/r2/replay-build.log` | 0 | Built cleanly. |
| ITF replay (all traces) | `.raven/s3-multipart/r2/replay .raven/s3-multipart/r2/*.itf.json` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/r2/replay.log` | 0 | 22/22 traces replayed cleanly (all 21 `*_run` traces + `sample.itf.json`). |
| Multipart suite task | `mise run test:multipart` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/r2/test-multipart.log` | 0 | Passed in 24.66 s (Lean axiom audit, 12/12 replay tests, Quint check, 21/21 `*_run` replays, 100 random Quint traces replayed against `s3.Ctl`). |
| Storage & loopback task | `mise run test:storage` | `/Users/taco/gits/tacogips/soko/.raven/s3-multipart/r2/test-storage.log` | 0 | Passed in 28.68 s (`objectfs` 68/68, `s3` 99/99, `storage-check` + `s3-smoke` loopback, and `tests/signing/multipart.py` in default and `-o:speed` builds: `file`, `reader`, `reject`, `bad-tag`, `lost-abort`). |

*Not run in this step (coordinator-owned):* `mise run test` (its `build:cli` dependency writes `cli/raven-boot` outside `.raven`; coordinator owns full-repo suite integration).

---

## Independent Disposition Verification (Round 1 Findings)

| ID | Verified Status | Independent Audit Notes |
| --- | --- | --- |
| **H1** | **Resolved & Verified** | Audited `eval_complete` (`multipart_wire.odin:207-230`), `eval_single` (`235-245`), `commit_local` (`multipart.odin:189-194`), `do_complete` (`678-683`), `do_single` (`557-561`), `Ctl_Op.Commit_Local` (`multipart_plan.odin:618-629`), `ctl_safe` (`696-704`), `tCommitLocal` (`upload.qnt:242-251`), and `independent_safe` (`replay/main.odin:500-506`). Confirmed commits with local tag-copy OOM immediately disarm the session, overwrite `m.rec`, set `effect = .Committed`, `cause = .Local`, `abort = .Unneeded`, `phase = .Failed`, and never enter `.Aborting`. Post-`eval_*` success paths perform zero allocations (`finish:1118-1132`). Verified by `test_upload_allocation_fault_sweep` (`committed_seen` on both Single and 2-part shapes, `deletes == 0`), `test_ctl_commit_local_keeps_the_commit_and_never_aborts`, Quint `commit_local_run`/`commit_local_single_run`, and replay `test_commit_local_trace_replays`. |
| **H2** | **Resolved & Verified** | Audited `eval_create` (`multipart_wire.odin:156-195`) and `do_create` (`multipart.odin:611-637`). Once `ev.abort_uri` fits within `MAX_TARGET_BYTES` (8,000 bytes) but the longest part URI does not, `eval_create` returns `ev, .Ok, .Limit`; `do_create` arms the session via `Create_Result .Ok` and immediately triggers `local_fail(m, .Limit, .Create, 0, .Limit)`, transitioning through `.Aborting` to issue exactly one signed `DELETE ?uploadId=...`. If `abort_uri` itself does not fit, `eval_create` returns `.Lost` (`Session_Unknown`), never `.Local`. Verified by `test_eval_create_arms_session_when_part_target_does_not_fit` (exact boundary ±1) and `test_create_with_oversized_part_target_cleans_up_the_session`. |
| **H3** | **Resolved & Verified** | Audited `client.odin:607-691` (`Attempt_Info`, `run_once`, `client_sleep` are `@(private = "package")`). `run_once` checks `c.auth != .Signed \|\| len(c.access_key) == 0 \|\| len(c.secret) == 0` (`.Invalid_Credentials`) and `capability_for(s.op) not_in c.caps` (`.Policy_Denied`) before `now_unix`, `build_fields`, or `do_transport`, leaving `dispatched = false`, `kind = .Local`. `upload_impl:977` also rejects empty `cl.secret`. `do_abort:712-719` verifies under `m.mu` that `m.have_ev && len(m.ev.abort_uri) > 0 && m.ctl.phase == .Aborting && m.ctl.session == .Armed` before dispatching, and uses `.Put_Object` (`.Write`, never `.Delete`). Verified by `test_run_once_rechecks_signing_and_capability`, `test_write_revoked_mid_upload_blocks_every_later_mutation`, and `test_write_only_client_cleans_up_its_session`. |
| **M1** | **Resolved & Verified** | Audited `part_tag` (`multipart_wire.odin:85-93`) against `s3xml.valid_xml_text` (`odin/s3xml/chars.odin:57-69`), which strictly enforces UTF-8 and XML 1.0 `Char` scalars (rejecting `U+FFFE`, `U+FFFF`, surrogates, and control chars), matching `encode_complete_multipart_request`. Verified by `test_part_tag_requires_xml_safe_text`, `test_unsafe_part_tag_fails_at_the_part_stage`, and loopback `bad-tag` in `tests/signing/multipart.py`. |
| **M2** | **Resolved & Verified** | Audited all five polling points: pre-open (`upload_impl:1006-1008`), post-authorize / pre-buffer (`upload_impl:1044`), post-probe (`flow_probe:780`), post-backoff with `idle = true` (`do_single:572`, `do_create:633`, `do_complete:695`), worker post-sleep (`run_part:398-402`), and `Complete_Result .Retryable` while `cancelled` (`multipart_plan.odin:561-563`, `upload.qnt:262`). Confirmed proven commit still wins over pending cancellation (`cancel_commit_wins_run` and `test_cancel_with_a_pending_complete_stops_only_after_a_definitive_rejection`). Verified by all 7 M2 Odin tests, 5 new Quint runs, and `test_idle_cancel_trace_replays`. |
| **M3** | **Resolved & Verified** | Audited `flow_file_multipart:905-924`: `wait_idle(m)` and `if failed_now(m) \|\| poll_cancel(m)` precede the 1-byte growth probe and `sys_fstat`. Confirmed `sys_fstat != 0` calls `local_fail(m, .File_Io, .Read, 0, .Source_Io)` (which `ctl_apply(.Local_Fail)` accepts in `.Parts` even after `eof_seen = true`, transitioning cleanly to `.Aborting` without setting `source_changed`). Verified for both append and truncate under 2 parallel workers by `test_source_change_during_the_final_parts_is_seen_with_parallel_workers`. (Lack of a direct libc `fstat` failure injector is an acceptable, documented non-blocking gap.) |
| **M4** | **Resolved & Verified** | Audited `classify` (`multipart_wire.odin:101-129`) against `classify_http` (`client.odin:416-438`): all dispatched `.Local`-kind failures (`.Invalid_Framing`, `.Unsupported_Framing`, `.Length_Mismatch`, `.Limit`, `.Allocation`) map to `.Lost` for non-part requests including `.Abort`, producing `Upload_Abort.Unknown` + `cleanup_failed = true`. Verified by `test_abort_with_lost_evidence_is_unknown`, `test_classify_maps_every_attempt_kind`, and loopback `lost-abort` (truncated HTTP response) in `tests/signing/multipart.py`. |
| **M5** | **Resolved & Verified** | Audited `upload.qnt:232-238, 375-442`: per-operation `any` branches eliminate the 28,560-tuple flat cross-product, and `tCancel` rejects no-op repeated cancels. Measured **250 ms** (4,000 traces/s) for 1,000 samples (down from 344.6 s — **1,378× speedup**) and **3.74 s** for 10,000 samples reaching deep multi-part/retry/verified/abort paths. |
| **L1** | **Resolved & Verified** | Independently enumerated all non-private declarations in `multipart_plan.odin`, `multipart_wire.odin`, `multipart.odin`, and the bridge in `client.odin`. `multipart_wire.odin` exports zero public symbols; `multipart.odin` exports only `upload_file` and `upload_reader`; `multipart_plan.odin` exports only the frozen API plus `ceil_div` and `Ctl*` required by `odin/s3/multipart/replay`. `Outcome` and `as_header_pairs` are removed. `plan_core:135-137` guards degenerate limits (`test_plan_core_rejects_degenerate_limits`). |
| **L2** | **Resolved & Verified** | `Upload.lean` adds `size_fits_int`, `counts_fit_int`, `probe_split`, `probe_single_iff`, `probe_consumed` (87 kernel-audited theorems, standard axioms only). `upload.qnt` adds per-configuration `workers` and `PROBE1` + `serial_probe_run` while preserving all 13 fixed runs verbatim. `replay/main.odin` validates `workers` (`1..2`), rejects duplicate `#set` elements and `#map` keys (exit 2), and independently checks retry budgets, `eof_seen`/`verified`, `session == .Unknown <-> effect == .Session_Unknown`, and commit/cleanup exclusion (12/12 replay tests passing). |

---

## Independent Correspondence, Concurrency & Ownership Audit

* **Frozen declarations & existing APIs:** Exact match against `design.md:23-64`. All existing `odin/s3` and `odin/objectfs` tests, `tests/storage`, and `odin/s3/smoke` pass unchanged.
* **Parallel overlap & single-buffer unknown-length reader:** Preserved and independently verified — `test_file_multipart_parallel_reverse_replies`, `test_sleeping_worker_stops_after_a_sibling_failure` (`peak >= 2`), and `tests/signing/multipart.py` (`Barrier(2)` on parts 1 & 2 for files, serial 1-buffer `max_buffer_bytes = part_size` for `reader`) all pass.
* **Model / controller / replay correspondence:** Guard-for-guard and effect-for-effect match between `upload.qnt` and `ctl_apply` (`multipart_plan.odin`). The only intentional model restriction (`tCancel` disallowing no-op repeated cancels while `ctl_apply` is idempotent) is documented and strict-subset sound; all 21 `*_run` traces and 100 random simulation traces replay with zero divergences.
* **Concurrency & memory safety:** Audited locking discipline around `m.ctl`, `m.slots`, `m.tags`, `m.rec`, immutable `m.base`/`m.ev` handoff before `start_workers`, `wait_idle` before `do_complete`, `stop_workers` before `do_abort`/`mp_destroy`, and descriptor closure across all 6 file scenarios (`test_file_uploads_do_not_leak_descriptors`). Zero memory leaks or bad frees across all 99 `odin/s3` tests and 12 replay tests.

---

## Non-Blocking Notes

1. **Stale documentation banners:** `odin/s3/multipart/implementation.md` (lines 3, 79–99) and `odin/s3/multipart/tests.md` (lines 3, 11) still reflect the pre-execution state from the sandboxed `implement`/`test` steps (and `tests.md:11` retains a Round 1 note about Complete cancellation). This review did not edit those files to honor the review-only write scope; the coordinator may optionally refresh them before final merge.
2. **Residual non-blocking test gaps:** As documented in `tests.md` ("Not covered") and the Round 2 disposition above, a few low-risk acceptance-matrix rows remain unforced by unit tests (direct libc `fstat` failure injection, allocation sweep on the threaded file path, file shrink/grow within `T` before Single PUT, virtual-host addressing in the independent signing test). None indicates a defect in production code.
3. **Coordinator-owned final gate:** Run full `mise run test` at integration time.
