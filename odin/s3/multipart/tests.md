# Bounded S3 uploads: tests

## Verified second revision

Neon approved all ten review findings. The coordinator ran `mise run test`
on macOS with the Odin dev-2026-12 toolchain. The suite passed in 114.86 s.
The focused tasks covered 99 S3 tests, 68 filesystem tests, 12 replay
tests, 87 Lean theorems, 21 fixed Quint traces and 100 sampled traces.
The signed loopback exercised file and reader uploads, embedded completion
errors, malformed ETags and a lost abort response. No live S3 service was used.
See the independent [review](review.md) and local `.raven/co-fullmp-r2.log`.

## Round 2 additions (one regression block per review finding)

All in `multipart_test.odin` unless noted. Mock additions: `single_mode`, `abort_err`, `client`, `sleep_hold_ms`; `import "core:thread"` and `core:c`.

| Finding | Test | What it pins |
| --- | --- | --- |
| H1 | `test_upload_allocation_fault_sweep` (strengthened) | Every allocation of a Single and a two-part reader upload is failed in turn. A failure after a Complete or Single request reached the wire is never `effect = None`; `Committed` requires `err = Allocation`, zero DELETE, `abort = Unneeded`, no `cleanup_failed`; a fault must have landed after a proven commit for both shapes (`committed_seen`). |
| H1 | `test_ctl_commit_local_keeps_the_commit_and_never_aborts` | `Commit_Local` from `Completing` (session disarmed) and `Single_Put`; rejected from every other phase; terminal afterwards; `ctl_safe`. |
| H2 | `test_eval_create_arms_session_when_part_target_does_not_fit` | Abort URI exactly at the limit: `Ok` + `Limit` with evidence kept; one byte more: `Lost`; normal base: `Ok`. |
| H2 | `test_create_with_oversized_part_target_cleans_up_the_session` | End to end with an endpoint path sized to the 8000-byte boundary: one Create, one DELETE of exactly 8000 bytes, `abort = Succeeded`, `effect = None`, no part, no Complete. |
| H3 | `test_run_once_rechecks_signing_and_capability` | Empty, read-only and delete/list-only capability sets give `Policy_Denied` (not dispatched, kind Local, clock untouched); anonymous gives `Invalid_Credentials`; write alone is enough for the abort DELETE. |
| H3 | `test_write_revoked_mid_upload_blocks_every_later_mutation` | Write revoked while part 1 is in transport: no part 2, no Complete, no DELETE; `Policy_Denied`, `abort = Failed`, `cleanup_failed`. |
| H3 | `test_write_only_client_cleans_up_its_session` | `Capabilities{.Write}` succeeds through an Abort. |
| M1 | `test_part_tag_requires_xml_safe_text`, `test_unsafe_part_tag_fails_at_the_part_stage` | U+FFFE/U+FFFF, invalid UTF-8, weak, empty, unquoted, missing and duplicate tags are rejected at stage Part; no Complete. |
| M2.1 | `test_cancel_is_polled_before_the_source_is_opened` | Cancelled before `sys_open` (a nonexistent path does not become `File_Io`). |
| M2.1 | `test_cancel_is_polled_before_the_large_buffers_exist` | Second poll after authorization: peak client memory under 1 MiB for an 8 MiB plan, zero requests, no leak. |
| M2.3 | `test_cancel_is_polled_between_the_probe_and_the_first_request` | No Create after the T+1 probe and no Single PUT after EOF once cancelled. |
| M2.2, M2.4 | `test_cancel_during_backoff_never_sends_another_request` | Create, Single, Complete and an inline Part: cancellation raised during the sleep sends nothing more; Complete leaves exactly one abort; effect stays `None` (definitive rejections). |
| M2.5 | `test_cancel_with_a_pending_complete_stops_only_after_a_definitive_rejection`, `test_ctl_cancel_and_complete_retry` | Cancellation + retryable Complete rejection stops and aborts; a proven commit still wins; idle and busy `Cancel` differ as modeled. |
| M2.4 | `test_sleeping_worker_stops_after_a_sibling_failure` | Two real worker threads: part 1 sleeps in its backoff while part 2 fails; no second PUT of part 1; overlap `peak >= 2`; no live worker at return. |
| M3 | `test_source_change_during_the_final_parts_is_seen_with_parallel_workers` | With two workers, an append or truncation made while the last part uploads is seen because the probe and handle check run after the drain. |
| M4 | `test_abort_with_lost_evidence_is_unknown`, `test_classify_maps_every_attempt_kind` | Framing, length, limit, allocation, socket and truncation failures of the DELETE are `Unknown`; the full classification table. |
| L1 | `test_plan_core_rejects_degenerate_limits` | Zero or inverted private limits are `Invalid_Input`, never a division by zero. |
| descriptors | `test_file_uploads_do_not_leak_descriptors` | Six file scenarios (success multipart/single, change, part failure, cancel after open, rejected plan) repeated 30 times; open descriptors do not grow. |
| scopes | `test_concurrent_clients_keep_their_own_scopes` | Two clients with different region/key/secret upload concurrently on two threads; each captured request verifies against its own secret by the independent verifier. |
| M5, L2 | `upload.qnt` | New runs `commit_local_run`, `commit_local_single_run`, `idle_cancel_create_run`, `idle_cancel_single_run`, `idle_cancel_complete_run`, `cancel_retryable_complete_run`, `cancel_commit_wins_run`, `serial_probe_run`; the thirteen original runs are textually unchanged. `step` is now an `any` of per-operation draws and a repeated no-change `cancel` is not a transition. Model configurations carry `workers`; `PROBE1` has the one slot production uses. |
| L2 | `replay/` | `commit_local` op, `workers` input, independent checks of retry budgets, `eof_seen`/`verified`, `session == Unknown <-> effect == Session_Unknown`, cleanup/commit exclusion, duplicate set elements and map keys rejected (exit 2); tests `test_commit_local_trace_replays`, `test_idle_cancel_trace_replays`, `test_duplicate_set_and_map_entries_are_malformed`, `test_worker_count_is_validated`, `test_independent_safety_checks_budgets_and_effects`. |
| L2 | `Upload.lean` | `size_fits_int`, `counts_fit_int`, `probe_split`, `probe_single_iff`, `probe_consumed`. |

## Commands (repository root, offline, foreground, one log per command)

```sh
export MISE_OFFLINE=1
mkdir -p .raven/s3-multipart
mise exec -- lean odin/s3/multipart/Upload.lean                      > .raven/s3-multipart/lean.log 2>&1
mise exec -- raven-quint check odin/s3/multipart/upload.qnt          > .raven/s3-multipart/quint-check.log 2>&1
mise exec -- quint test odin/s3/multipart/upload.qnt --backend typescript --match '.*_run$' \
  --out-itf '.raven/s3-multipart/{test}.itf.json'                     > .raven/s3-multipart/quint-test.log 2>&1
mise exec -- quint run odin/s3/multipart/upload.qnt --invariant=safe --seed=12345 --max-samples=1000 \
  --max-steps=80 --out-itf=.raven/s3-multipart/sample.itf.json        > .raven/s3-multipart/quint-run.log 2>&1
mise exec -- odin test odin/s3 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true \
  -out:.raven/s3-multipart/s3-tests                                   > .raven/s3-multipart/s3-tests.log 2>&1
mise exec -- odin test odin/s3/multipart/replay -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true \
  -out:.raven/s3-multipart/replay-tests                               > .raven/s3-multipart/replay-tests.log 2>&1
mise exec -- odin build odin/s3/multipart/replay -out:.raven/s3-multipart/replay > .raven/s3-multipart/replay-build.log 2>&1
.raven/s3-multipart/replay .raven/s3-multipart/*.itf.json             > .raven/s3-multipart/replay.log 2>&1
```

Also, with the coordinator's task definitions (not edited here): `mise run test:multipart` and `mise run test:storage`. Add `-o:speed` and `-vet -vet-packages:main` variants as the review did (`odin check odin/s3 -vet -no-entry-point`, `odin check odin/s3/multipart/replay -vet`).

The Odin test directory is `.raven/s3/multipart-files` (created by the tests). The coordinator additionally runs `mise run test` and the independent loopback check.

## What each artifact covers

| Artifact | Scope | Does not cover |
| --- | --- | --- |
| `Upload.lean` | `ceilDiv` (equals (n+d−1)/d, minimal upper bound), D and N feasibility through M×5 GiB, rejection above it, extent adjacency and exact total, positive final length, nonfinal length D, `W×D ≤ B ↔ D ≤ B/W`, u64/u32/int fit hypotheses, a list model of reader fill with a carried probe element (prefix preserved, at most M parts, excess detected without part M+1), boundary examples by `decide`. | State machine, SHA-256, XML, HTTP, OS, threads. |
| `upload.qnt` | Controller transitions: small capacities (3 parts, D=2, two slots, one retry), out-of-order acks, retry depletion, EOF/carry, source failure, cancellation, ambiguous create/complete, abort outcomes. `safe` is written over issued/acked/dead sets and does not call guards. Runs: `single_run`, `carry_run`, `reverse_run`, `cap_run`, `overflow_run`, `denied_run`, `changed_run`, `retry_run`, `exhausted_run`, `cancel_run`, `lost_create_run`, `lost_complete_run`, `abort_failed_run`. | Real I/O, byte contents, digests, signing. Bounded sampling only checks finite histories. |
| `replay/` | Applies decoded ITF inputs only (op and inputs) to the real `s3.Ctl` through `ctl_apply`, compares every observable after init and each step, recomputes safety twice (`ctl_safe` and an independent bitmask check), exits 1 on divergence (including a model action the controller rejects) and 2 on malformed input. | Network, files, threads. |
| `multipart_test.odin` | See the list below. | See "Not covered". |

## Odin tests in `multipart_test.odin`

* `test_plan_boundaries`: 0, T, T+1, 10,000×P and +1, 10,000×5 GiB and +1, max u64, per-request cap, W×D budget ±1, invalid concurrency (0, 65), part size below/above range, zero budget, reader threshold above part size, 1 GiB threshold with 8 MiB parts, unknown length.
* `test_plan_extents_partition`: extents exactly partition [0, S) for several sizes and part sizes; the extent after the last is rejected; max u64 offset check.
* `test_ctl_random_walks_stay_safe`: 12,000 seeded random event walks over three controller configurations; `ctl_safe` after every accepted event, and a state fingerprint proves a rejected event changes nothing.
* `test_ctl_scripted_paths`: authorization first, single slot, per-part retry budget, no part M+1, overflow to abort, terminal absorption.
* `test_preflight_rejections_send_nothing`: nil reader, empty key, invalid bucket, concurrency 0/65, reader threshold above part, header-injecting content type, write denied (a nonexistent path is not opened), anonymous client. Zero requests and zero reads.
* `test_reader_matrix`: private limits D=64, M=3; T ∈ {0, 32, 64}; lengths 0, 1, 31, 32, 33, 64, 65, 128, 192, 193. Checks Single vs multipart selection, Create at exactly T+1 consumed bytes, byte-for-byte reconstruction from the part bodies, independent SHA-256, exact-cap success, no fourth PUT, one abort and `.Limit` on excess, no read after EOF.
* `test_reader_short_reads_and_eof_with_data`: the same decisions with 7- and 13-byte reads and with EOF returned together with data.
* `test_reader_failures`: failure at byte 80 (abort once, no commit, stage Read) and zero progress without EOF.
* `test_cancellation`: cancel before any read (no request, no read) and after the session exists (one abort, no commit, `cancelled`).
* `test_part_retry_reuses_bytes_with_fresh_signature`: disconnect, then bare 503, then success; same body, new `x-amz-date`/signature, two backoff sleeps.
* `test_part_failures_are_not_blindly_retried`: 403 and TLS validation give one PUT, one abort, no commit.
* `test_lost_create_reports_session_unknown`: bare 503, key mismatch and truncation each give one request, `Session_Unknown`, no abort.
* `test_complete_evidence`: 200 `Error` then success (two attempts), always-retryable error with R=1 (two attempts, one abort), permanent 200 `Error`, bare 503, weak tag and empty 204 never succeed; effect `None` for the definitive rejection and `Commit_Unknown` for the others.
* `test_abort_outcomes`: abort rejected (404) gives `Failed` and `cleanup_failed`; lost abort gives `Unknown`; the primary stage stays Complete.
* `test_opaque_id_and_tag_escaping`: decoded id `a+/=%2F& ?#` appears as `a%2B%2F%3D%252F%26%20%3F%23` in every upload-id target; a part tag containing `&`, `<`, `>` and `'` is escaped once in the completion XML and parts are ordered.
* `test_valid_upload_id`: blank, control, DEL, invalid UTF-8 and over-long ids.
* `test_file_single_and_empty`: empty, 1-byte and 31-byte files give one PUT, actual size and digest, signed content type and the tolerant tag.
* `test_file_multipart_parallel_reverse_replies`: one, two and four slots over 3×64+5 bytes with part 1 held until part 2 arrives; ordered XML, digest, size, observed peak concurrency ≤ slots and ≥ 2 when parallel, no request in flight at return.
* `test_file_source_changes_never_commit`: truncation after part 1 and one appended byte after the last part: `source_changed`, no Complete, one abort.
* `test_bukko_epub_like_upload`: P+4097 bytes (two slots) and 2P+77 bytes (four slots), T=1024, P=5 MiB, content type `application/epub+zip`, bytes `i mod 253`, reversed replies; two or three parts, tag ending in the part count. Bytes are synthetic; `documents/cc/source.epub` is not read.
* `test_independent_signing_of_every_stage`: every captured Create, Part, Complete, Abort and Single request (including an empty body) is checked by rebuilding the canonical request and HMAC chain with `core:crypto` only: method, host with port, path, sorted query, signed headers, exact body SHA-256, token, scope; the clock crosses midnight; a second client with a different region, key and secret is verified against its own secret.

## Not covered by the written tests

These rows of the design's acceptance matrix have no test yet and must not be reported as passing: a file shrinking or growing within T before a Single PUT (needs a hook between the size check and the read, which the production path does not expose); the real `documents/cc/source.epub`; stalled workers and memory measurement (only transport peak concurrency is measured); injected close, signing, clock and `fstat` failures (an `fstat` failure now takes the same `local_fail(File_Io, Source_Io)` path as a failed probe read, but it is not forced by a test because the production path calls libc directly); allocation faults on the threaded file path (only the single-threaded reader path is swept; the sleeping-worker and concurrency tests cover threads, not their allocation failures); a cancellation hook that fires while a part is in flight on a worker thread (workers observe cancellation only through the controller, because only the coordinator calls the hook; the sleeping-worker test covers the sibling-failure wakeup); virtual-host addressing and the per-request cap end to end (the long-endpoint-path test uses path style); and the independent loopback fixture with split and truncated responses (assigned to the coordinator). A minimized regression trace under `odin/s3/multipart/replay` exists only once a divergence has been found, shrunk and fixed.
