# Cancel a request of `odin/s3` while it connects

Base `6b75240`. Status: implemented in Soko. Bukko integration remains open. Step 2 of 3. Step 1 is pinned in `vendor/odin-http-client` (`c603334`, its
`docs/migration/http-connect-cancel.md`). Step 3 is Bukko's.

"Measured" means run in a scratch copy with a prototype. The prototype is in the notes directory of this slice as
`prototype/prototype.patch`. It applies to the base with `git apply` and is a starting point, not reviewed code. `prototype/cancel_probe.odin.txt`
is the loopback peer that was used to measure; it asserts nothing.

## 1. The gap

| Fact | Where (base) |
| --- | --- |
| No request of Soko carries a signal: `send_once` builds `Limits` and never sets `cancel` | `odin/s3/machine.odin:257-289` |
| `.Cancelled` without a part or stream gate becomes `.Unavailable, .Transport`, which is **retried** | `machine.odin:173-200` |
| A wait before a repeat is slept as a whole, up to 3.2 s | `machine.odin:357, 385, 401` |
| A download worker sees `stop` only between chunks, attempts and 50 ms slices of a wait | `odin/s3/part_group.odin:36, 116, 151, 178` |
| The coordinator of an upload asks the callback only between requests and while workers run. During create, single PUT and complete it is inside the request | `odin/s3/multipart.odin:182, 237` |
| `classify` takes `.Invalid_Input` for "nothing was sent". A cut completion reported that way would lose its open effect | `odin/s3/multipart_wire.odin:101-104` |
| The abort has no limit of its own | `odin/s3/multipart_requests.odin:334` |
| The end of a streamed GET overwrites `fail.cancelled` | `odin/s3/stream.odin:206` |
| `trust_dial` copies its limits, so a signal in them reaches the second dial. Nothing to change | `odin/s3/trust.odin:101` |

Measured cancel to return, limits 3 s, median of three:

| Case | Signal reaches HTTP | Same code with `lim.cancel = nil` |
| --- | --- | --- |
| Listener with a full backlog | 3.7 ms | 2.95 s |
| Silent TLS handshake | 0.9 ms | 2.99 s |
| Between two attempts | 2.0 ms | 2.2 ms (this check is Soko's own) |
| One part of a parallel download | 9.9 ms | 3.00 s |
| Silent completion, abort included | 4.1 ms | 3.00 s |
| Second list page silent | 2.0 ms | 3.00 s |
| Second dial after a refused certificate (one run) | 4.6 ms | not measured |

The right column is the prototype with one line removed. The base itself was not timed.

The prototype's backlog timing is historical. On the Darwin host used for the
[backlog follow-up](cancel-backlog-readiness.md), the kernel reported readiness
before the signal. The default build checks cancellation of the S3 call against
a full listener, including when the signal ends the retry wait. The fixture
build checks interruption inside HTTP's connect wait after a real EINPROGRESS.
It withholds the readiness answer and reports when the kernel was actually ready.

## 2. User journey

A user presses Stop while Bukko opens a connection to a host that does not answer. Today the operation ends with its time limit. With this slice the
interface thread calls `s3.cancel_request(&signal)`. The call on the worker thread returns within milliseconds with `Invalid_Input` and
`cancelled = true`. An upload also removes its parts from the server first, for at most about 5 s. The destination file is untouched.

## 3. Invariants

- **K1 Reach.** One signal of a client or a view reaches every request made with it, on every thread and every dial, except the abort.
- **K2 Final.** After the signal was seen, no request is sent or repeated, except one abort.
- **K3 No false success.** A request that the signal ended is an error, also if HTTP reports a 2xx status with it.
- **K4 Honest effect.** A cut write that may have reached the server keeps its present report: `Commit_Unknown` (`Session_Unknown` for a create).
  `None` only if no byte of any attempt was sent. A completed write seen by `run` keeps effect `Committed`.
- **K5 Abort.** An upload with a known session that ends without a commit sends one abort. Its signal is its own and never requested. Its connect, request
  and idle limits are at most 5 s.
- **K6 Callback.** `Upload_Cancel` is called only on the caller's thread, and not again after a cancel was seen.
- **K7 Lifetime.** A signal outlives every thread that reads it. The caller owns its signal. `Part_Group.cut` and `Mp.cut` live in the frame that joins the workers.
- **K8 No publication** of a file after the signal was seen.
- **K9 Unchanged without a signal.** Requests, waits, hook calls and results stay as they are. Exceptions: the 5 s limit of an abort after a
  callback cancel, and requests of workers are now cut by a callback cancel (and, for downloads, by a sibling's failure).

## 4. Public API

New file `odin/s3/cancel.odin`:

```odin
Cancel :: http.Cancel
cancel_request :: http.cancel_request
cancel_requested :: http.cancel_requested
ABORT_LIMIT :: 5 * time.Second

// lifetime: c and cancel outlive every call that is made with the view, and a Reader opened with it.
client_with_cancel :: proc(c: ^Client, cancel: ^Cancel) -> Client
```

`Client` gets two fields at its end: `cancel: ^Cancel` and `borrowed: bool`.

- **For a whole client:** set `client.cancel = &signal` before its first use.
- **For one operation:** `view := s3.client_with_cancel(&client, &signal)`, then pass `&view`. The view owns nothing; `client_destroy(&view)` only clears it.
  It *replaces* a signal of the client. `nil` removes it.
- The signal is latched. Use a new one for each operation.

There is **no** `Error.Cancelled`. A cancel is `Error.Invalid_Input` with `Failure.cancelled` or `Upload_Failure.cancelled`, as today. Bukko's `s3_fail`
switches over every `s3.Error`, so a new value would break its build.

### Signal and callback

| | `Cancel` signal | `Upload_Cancel` callback |
| --- | --- | --- |
| Who acts | Any thread requests it | Soko calls it, only on the caller's thread |
| When it acts | Also inside a connect, a handshake, a silent answer and a wait | Between requests, and about every 5 ms while workers run |
| Requests on their way | Ends them | Ends those of worker threads. A request on the caller's own thread runs on |

Both may be used together. Soko asks the signal first. Whichever is seen first ends the call, with the same report. If the callback says yes while
workers run, Soko requests its internal `cut`. A worker thread never calls the callback.

An answer that was complete before the last read of the signal stands, so a request may still succeed. Final verdicts (404, 412, certificate, spent
budget) that came first keep their cause.

### Package boundaries

All production changes are in `odin/s3`. `odin/s3/retry`, `parts` and `effect` keep their proved code. No new import, no change in `vendor/`.

## 5. Ownership and failure paths

| Path | What happens |
| --- | --- |
| Signal before the call | Nothing is sent. `attempts = 0`. An upload fails at stage `Validate` before it opens the source |
| During an exchange of `run` | `add_reply` first (effect), then `run_cancelled`. HTTP status kept, no wait |
| During a wait | The wait runs in 10 ms slices, only if the client has a signal. Then the loop's first check ends the call, before `on_attempt` |
| Parallel download or reader with workers | The caller's thread polls every 5 ms, calls `give_up` once, which sets `stop` and requests `group.cut`; every worker is joined; the stage is removed |
| Reader with one worker on the caller's thread | The request uses the client's signal directly |
| Upload part on a worker thread | `poll_cancel` tells the controller, **then** requests `m.cut`, both under the lock. So a cut part is never the first cause |
| Upload part on the caller's thread | The request uses the client's signal; after the cut the thread calls `poll_cancel`, then fails the part |
| Create cut | `Session_Unknown` if a byte may have left: there is no ID to abort. Else `None` |
| Completion or single PUT cut | `Commit_Unknown` if a byte may have left. A completion is followed by the abort |
| Abort fails or is silent | At most about 5 s, then `abort = .Failed` or `.Unknown` as today. Never repeated |
| Whole-file digest, publication | The digest asks each 1 MiB. `promote_download` asks once more before it publishes |

After a plain failure of one upload part, its siblings still finish as today. Only a cancel cuts them.

## 6. Files

| File | Change |
| --- | --- |
| `odin/s3/cancel.odin` | new: API, `request_signal`, `was_cut`, `run_cancelled`, `client_sleep` (moved from `machine.odin`) |
| `odin/s3/{client,machine,stream,files,parallel,part_group}.odin` | signal in requests, waits, workers, digest, publication |
| `odin/s3/{multipart,multipart_requests,multipart_plan}.odin` | signal in every upload request, cut results, abort |
| `odin/s3/specs/s3.qnt`, `odin/s3/multipart/upload.qnt`, `raven.json` | models and their `runs` |
| `odin/s3/replay/*`, `odin/s3/multipart/replay/{traces_test.odin,traces/}` | replay and traces |
| `odin/s3/cancel_test.odin` | new: tests of section 8 |
| `tests/s3_tls/{main.odin,check.py}` | fifth case: second dial |
| `scripts/check-soko-s3.py` | isolated leak test and isolated timing test |
| `README.md` (27, 78, 220), `ODIN-MIGRATION.md:89`, `odin/s3/{design,implementation,tests}.md`, `odin/s3/multipart/{design,implementation,tests}.md` | documents |

Every production file stays below 1,000 lines (largest in the prototype: `client.odin`, 937).

## 7. What the models must establish

**`s3.qnt`** (one call, its retries, stage and pages): a new end `how = "stopped"`, a new action `cancel` between exchanges, and `heard`, the number of
exchanges begun when the signal came (`-1` before). New invariant in `safe`:

- `cancel_ends`: after the signal `sends == heard`, the call is done, no wait is left, the error is `Invalid_Input`, nothing was handed out.

In `step`, draw the cancel as
`if (how == "stopped" and tok == 0 and more) cancel(fault) else any { refuse, exchange(...), rest }`. A plain extra branch in `any` made the random traces
useless: 300 traces had 6 exchanges instead of 219. This form has 172.

**`upload.qnt`** (controller): the input `in_flag` of the three result events now means "the signal ended this request". New invariants in `safe`:

- `cut_is_final`: a cut request is the last but for the abort, its cause is `cancelled`, a lost one has the open effect.
- `session_is_closed`: a failed upload whose session is gone and that did not commit has sent exactly one abort.

Runs, right: `bytes_stopped`, `bytes_cancel_first`, `bytes_cancel_wait`, `file_stopped`, `file_cancel_wait`, `list_cancel`; `cut_create`,
`cut_create_unsent`, `cut_complete`, `cut_complete_unsent`, `cut_single`. Runs, wrong: `wrong_repeats_stopped`, `wrong_deaf`; `wrong_cut_repeats`,
`wrong_cut_claims_nothing`, `wrong_cut_skips_abort`.

Measured: `raven verify` of both models with the prototype's replays passed 10 of 10 parts in 34 s. `safe` holds in every reachable state
(`s3.qnt` 14,730, `upload.qnt` 355,607).

**Lean:** nothing new. The retry policy, the part arithmetic and the effect table do not change; the abort limit is one `min`.

The models do not cover threads, time or sockets. The tests below do.

## 8. Acceptance tests

Expected values come from S3's protocol and section 3, never from the code's output.

### Loopback, `odin/s3/cancel_test.odin`

One peer thread with a poll loop. The peer records the time just before it requests the signal, so the measured time starts there. Client limits: connect
and request 5 s. Every run must return in less than 1 s, wherever it runs. The **median of five** must be less than 100 ms, and that is asserted only by
`test_cancel_is_prompt`, alone in its process (below). The first gate showed why: beside 320 other tests and the other tasks the medians were 101 to 177 ms,
and the same binary gave 2 to 10 ms in the next task. Such a median measures the scheduler. The tests of this table run each case once, with every other expectation.

| Test | Peer | Expected |
| --- | --- | --- |
| `test_cancel_full_backlog` (default build) | `listen(1)`, filled with 16 nonblocking connects, no accept | S3 call ends against the full listener with `Invalid_Input`, cancelled, attempts 1, retries 0. The kernel determines the dial outcome |
| `test_full_backlog_without_signal` (default build) | same listener, nil signal | `Unavailable`, attempts 1, retries 0, raw Connect or Timeout in Dial |
| `test_cancel_silent_handshake` | reads the ClientHello, stays silent | the same, 1 connection |
| `test_cancel_between_attempts` | answers 503, then requests the signal | the same, status 503, 1 request |
| `test_cancel_one_part` | HEAD 300 bytes; both GETs silent; signal at the second | `Invalid_Input`, cancelled; 2 GETs; old destination unchanged; no stage file |
| `test_cancel_completion` | 3 parts of 64, 64, 22 bytes; silent to the completion | cancelled, 1 completion, 1 DELETE, `Commit_Unknown`, abort `Succeeded`, stage `Complete` |
| `test_cancel_create`, `test_cancel_single`, `test_cancel_upload_part` | silent to that request | `Session_Unknown` and 0 DELETE; `Commit_Unknown` and 0 DELETE; effect `None` and 1 DELETE |
| `test_cancel_second_page` | first page complete, second silent | cancelled, 2 requests, no listing handed out |
| `test_abort_has_its_own_limit` | silent to completion and DELETE; client limits 30 s | returns after 4.9 to 6.5 s, 1 DELETE, abort not `Succeeded`. One run |

### Connect wait, fixture build

`test_cancel_connect_wait` sends the S3 HEAD with the client's signal and
requests it after the third wait starts. It requires raw Cancelled / Dial / 0 / 0
and an S3 cancellation in one attempt with zero retries. The signal is present
and never requested in `test_connect_wait_without_signal`, which requires raw
Timeout / Dial / 0 / 0 at a 250 ms connect limit. Both use the real listener and
a real EINPROGRESS, with the readiness answer withheld in HTTP's wait loop.

`test_connect_wait_leaves_nothing` runs both cases in its warm-up and in each
of three measured rounds. `test_connect_wait_is_prompt` measures batches of
five signalled samples using the same scheduler controls and 100 ms limit as
the default prompt test. The gate runs each of these two tests alone.

### With hooks, same file

- **Every kind of operation carries the signal.** The transport records `req.limits.cancel`. HEAD, GET bytes, GET file, stream, reader, parallel, resumed,
  list, PUT bytes, PUT file, upload with 1 and 4 workers, copy, delete, batch delete and the bucket calls: the pointer is the client's signal, or a signal that
  becomes requested after the client's. No request has `nil`.
- **The abort:** its pointer is not the client's, it is not requested, and connect, request and idle are at most 5 s, with 1 and 2 workers, after a signal and
  after a callback cancel.
- **Signal before the call:** 0 requests, 0 clock and 0 sleep calls for each operation above.
- **Signal in the sleep hook:** no further request; slept time at most the planned wait.
- **`retries = 0` and `retries = 2`** with a cut exchange: both `Invalid_Input`, cancelled, `retries == 0`.
- **A PUT that is cut with status 200:** error, cancelled, effect `Committed`; as a single upload `Commit_Unknown`.
- **Phases:** a completion cut in `.Dial` gives effect `None`, one cut in `.Head` gives `Commit_Unknown`.
- **Callback only:** it is called on the caller's thread only; when it says yes, the signals of the workers' requests become requested; it is not called again.
- **Publication:** the signal is requested as the last part answers; the destination keeps its old bytes.
- **Stream:** cancelled by the signal, `fail.cancelled` stays true although the sink did not stop.
- **Views:** `client_destroy(&view)` and then use of the client and `client_destroy(&client)` under the fatal bad-memory tracker.
- **No signal:** the sleep hook gets the same whole waits as before. The existing tests of the package pass unchanged.

### Second dial, `tests/s3_tls`

Case `("cancelled", "loopback", other-ca.pem, 2)`: the first handshake is refused by the client. On the second connection the peer reads the ClientHello, stays
silent and writes one byte to the client's stdin; a thread there requests the signal. The client exits 0 within 1 s, having seen `Invalid_Input`, cancelled,
attempts 1. (Measured with the prototype: passes.)

### Time from cancel to return, alone

`test_cancel_is_prompt` runs only with `S3_CANCEL_ALONE=1`. It runs every default mode but `Abort_Limit` five times, one after another, and prints the times. Around each
batch it measures a control without any code of Soko: how late a 1 ms sleep of this process wakes (median of 21). A median below 100 ms passes. A median of 100 ms or more
fails at once if the control is at most 5 ms. If the control is later than 5 ms, the machine cannot resolve the limit: the batch is measured again after 500 ms, and
the test fails if 20 s have passed since it started. It never passes without a median below 100 ms.

Measured in a scratch copy: control 0.01 to 2 ms on an idle machine and 60 to 127 ms in a starved process. With 150 ms added to `run_cancelled` it fails at the first batch.

### Descriptors of uploads beside socket tests

`test_file_uploads_do_not_leak_descriptors` counted every descriptor of the process and allowed 12 for other tests. One full-backlog case alone holds 17 sockets.
Uploads in that test use a transport hook and open files only, so its counter leaves out sockets (`S_IFSOCK`). The tolerance stays 12. Sockets of real requests are
counted by `test_cancel_leaves_nothing`.

### Descriptors and threads

`test_cancel_leaves_nothing` runs only with `S3_CANCEL_LEAKS=1`, alone in its process. It counts open descriptors with `fcntl(fd, F_GETFD)` for 0 to 4095 and
threads with `proc_pidinfo` with flavor `.TASKINFO` (`pti_threadnum`, in `core:sys/darwin`), runs each default loopback mode once as a warm-up, counts, runs each three
times, and counts again. Both counts must be equal. A joined thread can leave the kernel's count late, so ask for up to 1 s. Without the variable it returns at
once, and the task below is what really runs it.

### Mutation controls

Apply each in a scratch copy, run the named test, restore.

| | Change | Must fail |
| --- | --- | --- |
| C1 | `lim.cancel = nil` in `send_once` | Connect wait, handshake, part, completion, page. A kernel reset in the real backlog case can leave only Soko's retry wait to cancel |
| C2 | `was_cut` returns false | completion (measured: `Unavailable`, not cancelled); `retries == 0`. The backlog test alone does **not** catch it, because the loop's next check ends the call |
| C3 | a cut completion goes through `classify`, or `cut_result` always returns `.Local` | completion (measured: effect `None`) |
| C4 | the abort uses the client's signal | completion (measured: 0 DELETE, abort `Failed`) |
| C5 | no `cancel_request(&group.cut)` in `give_up` | one part (measured: 3.00 s) |
| C8 | 150 ms sleep in `run_cancelled` | `test_cancel_is_prompt` alone (measured: 153 to 158 ms, control below 0.3 ms) and `test_connect_wait_is_prompt` alone |
| C9 | `close_src` in `multipart.odin` returns true without `sys_close(m.fd)` | file upload descriptors (measured: 30 more after 30 uploads, all six cases) |
| C6 | replay executors `Unheard` and `cut_is_plain` | replay tests, checked in |
| C7 | the five wrong runs | the models, checked in |

See the [backlog follow-up](cancel-backlog-readiness.md) for the remaining
fixture controls. For the closed-listener control, close it once after the
fill and run `test_cancel_connect_wait` alone. Credit a failure at the listener
or dispatch errno assertion. For the control that returns raw Cancelled without
a signal, credit the failure at the exact raw Timeout assertion.

## 9. Mise task

The task exists already and stays in `[tasks.test] depends`. Its exact content stays:

```toml
[tasks."verify:soko-s3"]
description = "Verify S3 transfers and supplemental CA trust on loopback"
depends = ["build:port-raven", "build:tls"]
run = "python -B scripts/check-soko-s3.py"
```

`scripts/check-soko-s3.py` gets two more steps, one after the other, at the end of the `with` block in `package_tests`, on the binary that was just built and kept:

```python
        # Counts descriptors and threads of the whole process, so it runs alone.
        run(str(binary), "-tests:s3.test_cancel_leaves_nothing",
            env=dict(os.environ, RAVEN_OUTPUT_DIR=scratch, S3_CANCEL_LEAKS="1"))
        # Times cancellation without the other tests of the package beside it.
        run(str(binary), "-tests:s3.test_cancel_is_prompt",
            env=dict(os.environ, RAVEN_OUTPUT_DIR=scratch, S3_CANCEL_ALONE="1"))
```

After the three default invocations, the script builds once with
`HTTP_CONNECT_WAIT_FIXTURE=true` and runs the four fixture tests with
`S3_CONNECT_WAIT=1`. It requires a per-test success line for each selected
name, even when the runner exits zero. Models and replays run in `verify:formal`.

## 10. What Bukko changes in step 3

No existing call has to change to compile. All of this is in `odin/storage`:

1. `exchange_darwin.odin`, `Exchange`: add `cut: http.Cancel`. The frame that joins the request thread owns it.
2. `exchange_with`: set `x.req.limits.cancel = &x.cut`. This replaces Soko's pointer, so its wait loop must also treat
   `http.cancel_requested(req.limits.cancel)` (the pointer as Soko passed it) as a cut, for the abort (`always`) too.
3. `exchange_cut`: call `http.cancel_request(&x.cut)`.
4. `exchange_answer`: keep returning `.Head_Rejected` with phase and status if Bukko itself cut the request. A bare `.Cancelled` that Soko's signal did not
   cause is still retried by Soko.
5. A PUT that completed in the same moment now arrives as `.Cancelled` with a 2xx status, no longer as a success.

Only if Bukko also wants Soko's signal: use `client_with_cancel` for `download_file_parallel`, `download_file`, `get_object_bytes`, `head_object`,
`put_object_bytes`, `upload_file`, `upload_bytes`, `delete_object`, `list_all` and `head_bucket`. Then `s3_fail` must read `cancelled` before it maps
`Invalid_Input` to `Bad_Path`, and `parts_end` must look at `cancelled` before `Commit_Unknown`.

## 11. Left open

- A DNS look-up inside `net_dial`, OS trust evaluation and key generation cannot be interrupted. The signal counts when they return.
- An abort answer that drips can take longer than 5 s, because the idle limit starts again with each read.
- A cut part may still arrive at the server after the abort, so parts can remain there. S3 has the same race for every client; a lifecycle rule removes them.
- With a callback and no signal, a worker's wait before an upload repeat is still slept whole, and a request on the caller's thread runs to its limit.
- Siblings of a failed upload part are not cut.
- Bukko step 3. Its parity row stays open until then.

**Gekko gaps:** none. This package has no Metal, window or low-level system code, and no code shared by Emaki and Bukko was seen in it.

## 12. Implementation steps

Run the `prebuild` type check after every edit. Steps 1 to 5 are in the prototype patch; review each hunk against this document.

1. **Models.** Apply section 7. In `raven.json` the runs of `s3.qnt` become `^(bytes|file|list|denied)_([a-z]+_)*run$` and
   `^wrong_(repeats_412|repeats_stopped|deaf|any_head|endless|unchecked)_run$`; add `cut_create|cut_create_unsent|cut_complete|cut_complete_unsent|cut_single`
   to those of `upload.qnt`. Check with `bin/raven quint verify SPEC --invariant safe`.
2. **`cancel.odin`, `client.odin`, `machine.odin`, `stream.odin`.**
   - `Request_Spec` gets `cancel: ^Cancel` (nil: the client's) and `limit: time.Duration` (zero: none).
   - `send_once`, after the capability check: if the signal is requested, return `{err = .Cancelled, phase = .Dial}` with `sent = true`. Then cap the three limits
     with `limit` and set `lim.cancel`.
   - `run`: check at the top of the loop, before `on_attempt`. After an exchange: `add_reply`, then `was_cut`, then `classify_http`. Keep this order.
   - `was_cut` needs both `.Cancelled` **and** a requested signal. A stream callback that stops gives the same error.
   - `attempt_once`: set `info.cut` and `info.reached = request_sent(hf)`.
   - `stream.odin:206`: `||=`.
3. **`files.odin`, `parallel.odin`, `part_group.odin`.** `group.signal` is `&group.cut` with workers and `client.cancel` without. `give_up` requests `cut` after it has
   stored the failure. The join loop also polls if only a signal is set.
4. **`multipart_plan.odin`, `multipart.odin`, `multipart_requests.odin`.** Handle `info.cut` before `classify` for create, single PUT, completion and part. In
   `poll_cancel` request `m.cut` after `ctl_apply`. `do_abort` declares `own: Cancel` and passes `&own`; its `limit` is `ABORT_LIMIT` if the upload was or
   can be cancelled, else 0.
5. **Replays.** `Row.heard`; act `cancel`; how `stopped`; the server owns the client's signal and requests it before the call or just before the transport returns,
   when the next row is a cancel. After a cancel row `retries == max(0, tries - 1)`, since the reserved repeat did not begin. Regenerate all traces of `s3.qnt` (new variable) with
   `quint test ... --out-itf`; the files `bytes_retry`, `file_orphan` and `list_cycle` keep their names without `_run`. Add the five `cut_*` traces and the executors of C6.
   Then `bin/raven verify odin/s3/specs/s3.qnt odin/s3/multipart/upload.qnt` once.
6. **Tests.** Write `cancel_test.odin` from section 8. The probe in the notes shows a peer that works. Assert every expected value; print the medians.
   Pass thread data by value with `create_and_start_with_poly_data`, and join the peer before its frame ends.
7. **Second dial.** Take the `tests/s3_tls` hunks. **Task:** section 9.
8. **Lifetimes.** Each new pointer has a `// lifetime:` comment. Run the safety `check.py` against the base commit; repair or explain each finding on a changed line.
9. **Mutation controls** C1 to C5, one log each.
10. **Documents** of section 6. Remove the sentences that say a cancel does not interrupt a connection or a silent answer; keep the DNS look-up. State the two kinds of
    cancel, and that a signal is used once. In `ODIN-MIGRATION.md:89` keep only what section 11 leaves open.
11. Run `mise run verify:soko-s3`. Leave the complete `mise run test` to the gate.

## 13. What was run for this design

All in the scratch copy with the prototype, `-o:none`:

| Check | Result |
| --- | --- |
| Existing tests of `odin/s3`, fatal bad-memory tracking | 312 passed |
| `replay_parallel`, `replay_bytes`, `replay_create`, `replay_stream`, `replay_reader` tests | passed |
| `odin/s3/replay` (5) and `odin/s3/multipart/replay` (17) tests with new traces and executors | passed |
| `raven verify` of both models | 10 passed, 0 failed |
| `tests/s3_tls/check.py`, five cases | passed |
| Loopback probe, and with C1 to C5 | times and reports in sections 1 and 8 |

Not run: the tests of section 8 (not written), descriptor and thread counts, the silent abort, the replays of restart, resume, cache, checksum, walk, batch and effect,
the safety check, `mise run test` and `verify:soko-s3`.
