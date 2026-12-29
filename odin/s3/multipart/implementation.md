# Bounded S3 uploads: implementation

## Verified second revision

Neon approved all ten review findings. The coordinator ran `mise run test`
on macOS with the Odin dev-2026-12 toolchain. The suite passed in 114.86 s.
The focused tasks covered 99 S3 tests, 68 filesystem tests, 12 replay
tests, 87 Lean theorems, 21 fixed Quint traces and 100 sampled traces.
The signed loopback exercised file and reader uploads, embedded completion
errors, malformed ETags and a lost abort response. No live S3 service was used.
See the independent [review](review.md) and local `.raven/co-fullmp-r2.log`.

## Files

| File | Role |
| --- | --- |
| `odin/s3/multipart_plan.odin` | Frozen public declarations, `plan_upload`, `part_extent`, and the pure controller (`Ctl`, `ctl_init`, `ctl_apply`, `ctl_safe`). No I/O, no allocation after `ctl_init`. |
| `odin/s3/multipart_wire.odin` | Fixed query forms, opaque upload id validation and one-time encoding, ETag and completion evidence, classification of one attempt into the controller's `Xfer_Result`, completion XML assembly. |
| `odin/s3/multipart.odin` (`#+build darwin`) | `upload_file`, `upload_reader`, source reading and hashing, slots, bounded worker threads, final result and failure assembly. |
| `odin/s3/multipart_requests.odin` | The create, part, completion, abort and single PUT requests, their repeats and the events for the controller. |
| `odin/s3/upload_bytes.odin` | `upload_bytes`: the same machine fed from the caller's memory. |
| `odin/s3/layout/`, `odin/s3/parts/` | The proved arithmetic of the plan and of the parts. |
| `odin/s3/client.odin` (edit) | Added `Attempt_Info`, `run_once` (one signed attempt, replay disabled, transport entry reported separately from the attempt count) and `client_sleep`, all `@(private = "package")`. `run_once` rechecks signed mode, credentials and the operation's capability before the clock, signer or transport (round 2). No existing declaration or behavior changed. |
| `odin/s3/multipart_test.odin` | Core tests. |
| `odin/s3/multipart/Upload.lean` | A model of the reader fill, with proofs about a second copy of the arithmetic. |
| `odin/s3/multipart/upload.qnt` | Quint model of the controller. |
| `odin/s3/multipart/replay/` | Replay driver that applies ITF traces to the real `Ctl`. `decode.odin` reads them strictly with `quint-odin`; `raven verify` generates them. |

No change to `mise.toml`, dependencies, servers, CLI or other packages.

## Public API

Declared exactly as frozen in `design.md`: `MIN_MULTIPART_PART_SIZE`, `MAX_MULTIPART_PART_SIZE`, `MAX_MULTIPART_PARTS`, `Upload_Read`, `Upload_Cancel`, `Upload_Reader`, `Upload_Options`, `Upload_Mode`, `Upload_Plan`, `Upload_Stage`, `Upload_Effect`, `Upload_Abort`, `Upload_Failure`, `default_upload_options`, `plan_upload`, `upload_file`, `upload_reader`. Round 2 made every other helper package private: `Plan_Limits`, `PROD_LIMITS`, `plan_core`, `part_extent`, `MAX_UPLOAD_CONCURRENCY`, `READ_SLICE_BYTES`, every wire helper (`valid_upload_id`, `wire_uri`, `part_tag`, `classify`, `eval_*`, `build_complete_xml`, `Req_Kind`, the evidence types and size constants), `Attempt_Info`, `run_once` and `client_sleep`. The only additional exported names are those the replay driver imports from another package: `ceil_div`, the controller types (`Ctl`, `Ctl_Config`, `Ctl_Event`, `Ctl_Op`, `Ctl_Phase`, `Ctl_Session`, `Ctl_Cause`, `Ctl_Part`, `Xfer_Result`) and `ctl_init`, `ctl_apply`, `ctl_destroy`, `ctl_safe`, `ctl_cleanup_failed`, `ctl_terminal`. The dead `Outcome` type and the duplicate `as_header_pairs` were removed. `upload_file_limits` and `upload_reader_limits` are `@(private = "package")` and exist only so tests can shrink the protocol limits (parts of 64 bytes, at most 3 parts) without exposing reduced limits to callers.

## Plan (invariant 2)

`plan_core` validates static options first, even for an empty input (part size 5 MiB..5 GiB, concurrency 1..64, buffer budget > 0, threshold ≤ 5 GiB, reader threshold ≤ part size, positive client cap). Then:

* nil size selects `Probe` (one slot of P bytes, requires P ≤ min(B, cap)).
* known S ≤ T selects `Single` (one slot of T bytes, requires T ≤ min(B, cap)).
* known S > T selects `Multipart` with D = max(P, ceil(S/M)), N = ceil(S/D), rejecting D above the part maximum or the cap and N outside 1..M, W = min(concurrency, N), requiring D ≤ B/W. All arithmetic is checked u64 with division before multiplication (`ceil_div` never forms n+d−1). `part_extent` checks the offset before subtracting.

The mirrored Lean definitions are in `Upload.lean`.

## Controller (invariants 3 and 5)

`ctl_apply(ctl, event) -> bool` is the only way state changes. A rejected event returns false and leaves the state untouched; every event after `Succeeded` or `Failed` is rejected. Events: `Authorize`, `Probe`, `Begin_Create`, `Create_Result`, `Dispatch`, `End_Input`, `Source_Check`, `Overflow`, `Part_Ack`, `Part_Retry`, `Part_Fail`, `Local_Fail`, `Cancel`, `Begin_Complete`, `Complete_Result`, `Single_Result`, `Abort_Result`, `Commit_Local` (round 2). `Cancel` carries `flag = true` when the cancellation is observed while idle (retry backoff). Exchange results are one of `Ok`, `Retryable`, `Rejected`, `Lost`, `Local`.

Key rules enforced in guards:

* Dispatch needs an armed session, the next part number, a free slot, no failure or cancellation, no prior EOF, and a payload length that matches the plan (known size) or is a full part (a short part requires EOF). Part M+1 cannot be issued.
* `Overflow` (M full parts and more input) fails with `.Limit`; `End_Input` is rejected while a carried byte is pending.
* `Begin_Complete` needs EOF, source verification (files), every part acknowledged contiguously, no live slot, no failure or cancellation, and happens once.
* Retries are counted per logical request: `Part_Retry` per part, `req_retries` for create, single and complete. The budget is the client `retries` value; there is no second counter.
* The first failure fixes the primary cause and effect. Failure leaves through `Draining` (live parts), `Aborting` (armed session) or `Failed`. `Create_Result Lost` sets session `Unknown` and effect `Session_Unknown`; `Complete_Result Lost` and `Single_Result Lost` set `Commit_Unknown`; a confirmed commit sets `Committed`, disarms the session and makes later abort impossible.
* `Cancel` during an in-flight create, single PUT or complete only records the flag; the exchange resolves first, and a proven commit wins. A definitive retryable rejection of Create, Single **or Complete** while cancelled fails with `Cancelled` instead of retrying. `Cancel` with `flag = true` (observed after a backoff sleep, with nothing pending) fails the request immediately; for Complete this goes through `Aborting`.
* `Commit_Local` (from `Completing` or `Single_Put` only): a proven commit whose local result could not be retained. It disarms the session, sets `failed`, cause `Local`, effect `Committed`, phase `Failed`, abort `Unneeded` and can never be followed by an abort. `ctl_safe` allows `Committed` together with `failed` only in exactly that terminal shape.

`ctl_safe` is written from the invariants (counters agree with the per-part states, contiguity, slot and retry bounds, authorization before activity, session ownership, terminal states hold no armed session or live slot, completion evidence, abort only after failure and at most once, `Committed` never together with abort). It does not call the guards.

## Driver (invariants 1, 3, 4, 5, 6)

1. **Preflight, before any source access:** non-nil client, signed mode (anonymous is rejected with `.Invalid_Credentials`), write capability (`.Policy_Denied`), non-nil reader callback, static options, content type (trimmed, blank selects `application/octet-stream`, header-unsafe values rejected, omitted when absent), bucket and key via `build_target`.
2. **Source and plan:** a file is opened once with `O_RDONLY|O_CLOEXEC`, must be a regular file and is sized by `fstat` on that handle; it is never reopened by path. Then `plan_core`, `ctl_init`, `Authorize`. All slot buffers, the tag array and the controller are allocated before Create so a later allocation failure cannot discard an armed session.
3. **Single path (file within T, or reader that ends at T):** fill up to T, probe one byte. EOF selects one PUT of the actual bytes (digest computed from exactly the bytes sent). A known file with a byte beyond T is a detected source change. The file is closed (failure is fatal) before the PUT.
4. **Reader path:** serial, one slot of D bytes. T+1 bytes are consumed before Create (the extra byte is carried), the carry is placed in the slot when T < D or becomes the first byte of part 2 when T = D, EOF attached to a carry belongs to the next part, no empty part is sent, and at part M the driver probes one byte (a byte is an overflow, EOF ends the input). Reads are at most 64 KiB and never past the remaining slot space; the reader is never called after EOF.
5. **File multipart path:** Create first, then each extent is filled exactly (premature EOF is `source_changed`), hashed once in source order, and handed to a worker. With one worker the coordinator sends the part inline; with more, W joined threads run under one mutex-protected pool. After the last extent the driver probes one extra byte and rechecks the handle length (`Source_Check`), waits for all parts, closes the file once, then commits.
6. **Parts:** a worker owns its attempt-local `Gate`, `Request_Spec` and response, uses the immutable slot bytes and one body digest for every attempt, asks the controller before each retry (`Part_Retry`), and publishes only a copied ETag plus a sanitized outcome. Only transport failures and retryable statuses/codes are retried; TLS validation, 403, redirects and malformed evidence are not.
7. **Create/Complete/Single:** driven by `run_once`; retried only after a fully received, service-coded retryable rejection (including a well-formed 200 `Error` on Complete). A bare 5xx, disconnect, timeout, framing error or unparseable success after dispatch is `Lost` and is not replayed. A failure before the transport entry (clock, signing, header, allocation) is `Local` and has no remote effect.
8. **Evidence:** Create must be 200 with matching Bucket and Key and one usable id (printable, non-blank UTF-8, ≤ 1024 bytes). The id is copied and percent-encoded once; both the decoded id and the abort/complete URI are built before the session is armed. A part needs 200 and exactly one strong, quoted, non-empty ETag; the full quoted value is passed to `encode_complete_multipart_request`, which performs the single XML escaping, and ascending order is guaranteed by the controller. Complete needs 200 and a `CompleteMultipartUploadResult` with one strong quoted tag and matching non-empty bucket/key echoes; a 200 `Error` is a service failure, the codec's synthetic `InvalidResponse` is `Lost`.
9. **Settling:** commit only when the controller says Parts/EOF/verified, wait until no part is live, join all workers, then, if the controller is `Aborting`, make one signed DELETE of the session (cancellation ignored, no retry, never after a commit, never Complete afterwards). The result is built from the controller: success returns size, SHA-256 of the accepted bytes and the unquoted final tag; failure returns the first primary cause with the abort and effect fields. Abort details never replace the primary error.

## Concurrency and lifetime

Only the coordinator calls the reader and cancellation callbacks. All `Ctl` mutations happen under one mutex (workers take it only to request a retry or publish their result). Workers and the transport, clock and sleep hooks must be thread-safe for W > 1, as must the client allocator. Cancellation is polled before reads, between reads, while waiting for slots or completion (5 ms timed wait when a cancel hook is set), and before Complete; blocking callbacks must return. No thread outlives the call: `stop_workers` runs on every path before the abort, and `mp_destroy` releases buffers, tags, evidence, target and controller exactly once.

## Round 2 changes (each finding of `review.md`)

* **H1 post-commit local failure.** `eval_complete` and `eval_single` report `Ok` with a nonzero `err` when the commit is proven but the tag copy fails. `do_complete` and `do_single` then call `commit_local`, which overwrites the failure record (`Allocation`, stage Complete or Put) and applies `Commit_Local`. No abort is ever issued; the failure reports `effect = Committed`, `abort = Unneeded`, `cleanup_failed = false`, a zero result and the local error.
* **H2 oversized part target after Create.** `eval_create` keeps the evidence and returns `Ok` with `err = Limit`. `do_create` arms the session through `Create_Result Ok`, then `local_fail(.Limit)`; the controller leaves through `Aborting`, so the live session is deleted and the failure is `Limit` at stage Create with `abort = Succeeded` and `effect = None`. `Local` after a 200 Create no longer exists. `do_create` returns false once the controller has failed.
* **H3 gate every mutation.** `run_once` returns `Invalid_Credentials` (not signed, empty key or secret) or `Policy_Denied` (operation capability missing) before the clock, signer or transport, with `dispatched = false` and kind `Local`; this covers parts, Complete and the abort. `upload_impl` also requires a non-empty secret. `do_abort` checks under the lock that the controller is `Aborting` with an armed session and a validated cleanup URI; otherwise it records a `Local` abort result (`abort = Failed`) without sending a mutation.
* **M1** `part_tag` uses `s3xml.valid_xml_text`.
* **M2 cancellation.** `upload_impl` polls the hook before opening the source (a direct cancelled failure at stage Validate) and again after authorization before any buffer is allocated. `flow_probe` polls after the probe/close and before `do_single`/`do_create`. `do_create`, `do_single` and `do_complete` poll with `idle = true` after each retry sleep; `do_complete` also polls before a retry is authorized, like the others. `run_part` checks `failed_now` after its sleep (and polls the hook itself when it runs inline on the coordinator), so a sleeping worker never sends another PUT after a sibling failure or cancellation. The controller rule for Complete is described above.
* **M3** `flow_file_multipart` calls `wait_idle`, then checks `failed_now`/cancellation, before the growth probe and the handle length check; an `fstat` failure is `local_fail(.File_Io, Source_Io)` and no longer `source_changed`.
* **M4** `classify` returns `Lost` for a dispatched `Local`-kind failure of any non-part request, so a lost abort response is `Abort = Unknown`; parts keep `Rejected`.
* **M5** `upload.qnt`: `step` is an `any` over per-operation draws with only the inputs each operation reads; a `cancel` that changes nothing is not a model transition.
* **L1** Visibility and dead code as listed under "Public API"; `plan_core` rejects `min_part == 0`, `max_part < min_part`, `max_parts == 0` and `max_workers < 1`.
* **L2** Lean gains `size_fits_int`, `counts_fit_int`, `probe_split`, `probe_single_iff`, `probe_consumed`. The model has a per-configuration `workers` input (`PROBE1` = the one slot production uses; `PROBE` keeps two slots for the fixed runs). The replay driver reads `workers`, adds independent checks (retry budgets, `eof_seen`/`verified`, `session Unknown <-> effect Session_Unknown`, cleanup/commit exclusion, post-commit failure shape) and rejects duplicate set elements and map keys.

## Create-only uploads and progress

`Ctl` has two more fields. `write` is the effect that the replies to the single PUT or Complete leave open; it moves only with `create_only`, and every failure out of those phases takes its effect through `ctl_write_effect`. `acked_bytes` grows in `Part_Ack` by the extent of the part. `ctl_safe` ends with `ctl_write_safe`: `write` stays `None` without `create_only`, a failed controller with an unknown write does not say `None`, and `acked_bytes` is at most `bytes` and equal to it when every issued part is acknowledged.

`Commit_Evidence.refusal` carries the refusal of an error inside a 200. The model has the same fields, two configurations with `create_only` (`ONLY1`, `ONLY3`), six right runs `only_*` and one wrong run for each new line of `safe`. The model adds the recorded length of a part where Odin computes it, so the replay compares the two.

## Known deviations and gaps

See `review.md` (round 2 disposition) and `tests.md` ("Not covered"). In short: the `fstat` failure branch is not forced by a test; the allocation sweep does not cover the threaded file path; the Quint `PROBE` configuration keeps two slots for the fixed runs while production uses one (`PROBE1` models the real budget).
