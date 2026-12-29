# Create-only uploads in parts, and progress

Batch 18 of the Soko completion plan. Bukko waits for it.

## Problem

| Place | Today | Risk |
| --- | --- | --- |
| `upload_file`, `upload_reader` | no condition | An upload in parts replaces an object that somebody else made meanwhile. Only `put_object_*` can create without replacing, and it holds the whole body in one request |
| a repeated completion | a temporary error with a service code counts as "nothing happened" | With a condition, the repeat can be refused because of our own first request |
| both transfers by parts | silent until the end | The caller cannot show how far they are |

## API

All additive, off by default. No member of `s3.Error` or of an existing enum changes. New fields go at the end of their struct.

```odin
// upload_condition.odin (new)
Upload_Refusal :: enum {
	None,
	Exists,      // the server refused because an object is there
	Conflict,    // another write to this key was in progress; nothing says that an object is there
	Unsupported, // the server says that it cannot check the condition
}
// transfer_progress.odin (new)
Transfer_Progress :: proc(user: rawptr, done: u64, total: Maybe(u64)) // nil total: not known yet

Upload_Options   :: struct { ..., create_only: bool, progress: Transfer_Progress, progress_user: rawptr }
Upload_Failure   :: struct { ..., refusal: Upload_Refusal }
Parallel_Options :: struct { ..., progress: Transfer_Progress, progress_user: rawptr }
```

### `create_only`

- `if-none-match: *` is sent and signed on the request that makes the object: the PUT of a small source, or the completing POST. Never on Create, a part or the abort. Every repeat carries it. No path sends the request without it.
- `refusal` and `effect` are two facts:

| `refusal` | `effect` | Meaning |
| --- | --- | --- |
| `Exists` | `None` | Somebody else's object. This call made nothing |
| `Exists` | `Commit_Unknown` | An earlier attempt may have made the object that refused this one. The caller compares the bytes |
| `None` | `Commit_Unknown` | The answer was lost, or only temporary errors came. The object may be ours |
| `Conflict`, `Unsupported` | as above | Not made by the last attempt. After `Conflict` a whole new upload may succeed; the client does not start one |

- The error is `Precondition_Failed` for `Exists`, `Http_Error` for `Conflict`, `Unsupported` for `Unsupported`. `status` is the HTTP status, 200 for an error inside a 200.
- After any refusal the parts are removed by the one abort of today, and a failed one is reported as today. If our first request did make the object, the abort finds no upload: `abort = Failed`, `cleanup_failed`.
- Without `create_only` every request, error and effect is as before, and `refusal` is `None`, also for a 412.

### `progress`

- Called only on the thread that called the transfer, never while a lock is held, never after the call returned, and not after a failure or cancel was seen. It must return soon. `cancel` stays the only way to stop.
- `done` counts bytes that are safe on the other side: acknowledged parts, or parts written to the stage (with `resume` also the reused ones). It rises strictly over the whole call, also across `restarts`, and is at most `total`. So there is at most one call for each part, or one for a transfer by a single request. An empty object gives none.
- `total` is the size of the file, or of the wanted range. For a reader it is nil until the end of the input was seen.
- `done == total` is not success: the completion, the digest and the rename come later. After a restart with a smaller object the last calls may be missing, because `done` never falls.

## Parts

### `odin/s3/progress` (new, pure, core Raven fragment; drafted)

`State :: struct {reported: u64}` and `offer(s: ^State, done, total: u64) -> bool`: true, and `reported = done`, exactly if `reported < done <= total`.

### `transfer_progress.odin` (package s3)

`Meter :: struct {call, user, state: progress.State}`, private. `meter_report(m, done, limit, total)` calls the hook when `offer(&state, done, limit)` allows it.

- Upload: `Ctl.acked_bytes` grows in `Part_Ack` by the length of that part, `part_extent(c.bytes, part_size, i)`: every part but the last issued one is full, also for a reader. `limit` is the file size, or `Ctl.bytes` for a reader. The calling thread copies both under the mutex, unlocks and reports, at every turn of the loops in `acquire_slot` and `wait_idle`, also when a slot is free or nothing is live, and after a part sent inline. A single PUT reports once after its 200.
- Download: the join loop and its end read `state.received` and `stop` under the lock. A single GET reports once after it succeeded. The meter belongs to `download_parallel_limits` and is handed to each round, so a restart cannot make it fall.

### `upload_condition.odin` (package s3, pure but for the header)

- `refusal_of(status, code) -> Upload_Refusal`, first match: code `PreconditionFailed` or status 412: `Exists`; code `ConditionalRequestConflict`: `Conflict`; code `NotImplemented`: `Unsupported`; else `None`.
- It is asked only with `create_only`, and only for a complete answer: `info.kind == .Status`, or an error document in a 200 (`eval_complete` returns it in a new field of `Commit_Evidence`). A 412 whose body is cut stays `Lost`.
- A refusal makes the result `.Rejected`, whatever `classify` said. This matters for 501 with `NotImplemented`, which is repeated today. A 501 without a document stays `Lost`.

### Controller (`multipart_plan.odin`)

- `Ctl_Config.create_only`; `Ctl.write: Write_Effect` (`effect.Effect` under another name, because `Ctl` has a field `effect`), moved only with `create_only`, by the proved `effect.add`. Replies: `Ok` is `Accepted`, `Retryable` and `Lost` are `Unclear`, `Rejected` is `Refused`, `Local` is `Not_Sent`.
- Every failure out of `Single_Put` and `Completing`, idle cancel included, takes `Commit_Unknown` if `write` is `Unknown`, else the effect of today. `Commit_Local` adds `Accepted`.
- `ctl_safe` gets: `write` stays `None` without `create_only`; a failed controller with `write == .Unknown` does not say `None`; `acked_bytes <= bytes`, and equal when all issued parts are acknowledged.

`multipart.odin` is already over 1,000 lines: it gets only calls and fields; the rules live in the new files.

## Invariants

- U1: a create-only upload never replaces an object, if the server honours the condition.
- U2: `Exists` is never reported as success; `None` as effect is reported only if this call made nothing.
- U3: every refused, failed or cancelled upload in parts is aborted, or reported as left behind.
- U4: reported progress rises strictly and never exceeds the size.

### Lean: `odin/s3/progress/proofs` (drafted, compiles without warnings, standard axioms only)

`Progress.lean` is extracted. `Rising.lean` proves about it, for every list of offers: `offer_exact` (the rule), `heard_rises` and `heard_within` (U4), `new_is_heard` (a rule that stays silent fails). That the client offers the right count is outside; the controller model and the tests cover it. U2 rests on `none_sound` and `unknown_exact` in `odin/s3/effect/proofs/Honest.lean`, whose `add` the controller now calls; the mapping of replies is checked by the replays.

### Quint 1: `odin/s3/specs/create.qnt` (new, drafted)

One create-only upload from its committing request to the end, with a rival writer. `applied` and `replaced` follow the server, the client's rule is written separately. 14 right and 5 wrong runs pass; TLC visits all 2,236 states.

| Action | What the runner's transport does | Drives |
| --- | --- | --- |
| `commit("answer")` | decides from the stored object and the received headers: 200, 412, or 404 when the parts are gone | `do_single`, `do_complete` |
| `commit("embedded")` | 200 with `<Error><Code>PreconditionFailed` | `eval_complete` |
| `commit("lost", does)` | works or not, then `Truncated` in `Head` | `classify`: `Lost` |
| `commit("busy", does)` | works or not, then 503 with `SlowDown` | the repeat, `effect.add` |
| `commit("conflict" / "unknown" / "deny")` | 409, 501, 403, each with its code | `refusal_of` |
| `rival` | first puts or removes the object | U1, U2 |
| `cancel` | the hook says yes after the sleep before a repeat | `poll_cancel(idle)` |
| `clean("answer" / "lost", does)` | the DELETE: 204, 404 if nothing is open, or no answer | `do_abort` |

`safe`: `never_replaces` (U1), `none_is_true`, `exists_is_true`, `refused_is_failure`, `success_is_true` (U2), `parts_are_cleaned`, `left_is_told` (U3), `bounded`.

### Quint 2: `odin/s3/multipart/upload.qnt` (extended)

The controller, as today. New fields `create_only`, `write`, `acked_bytes`, and `lens` (length of each issued part, recorded at dispatch). New configurations: `ONLY1` and `ONLY3`, which are `SINGLE` and `FILE3` with `create_only`. `ackPart` adds `lens.get(i)`, while Odin computes the length: the replay compares the two. New lines of `safe` as in `ctl_safe`, each with a wrong run. New right runs, all `create_only`: `only_exists_run` (rejected, abort), `only_own_run` (retryable, rejected: `commit_unknown`), `only_spent_run`, `only_cancel_run` (retryable, idle cancel), `only_single_run`, `only_made_run`. The 24 checked-in traces are generated again, because the reader demands exact fields; their inputs must not change.

## Replay: `odin/s3/replay_create` (new, package main, `quint-odin`)

Same form as `replay_effect`: strict decoding, exit 0, 1 or 2, a mismatch in the form that `raven quint shrink` reads, one trace is one real call.

- `upload_reader` with 3 bytes in memory, part size and budget 5 MiB, one worker. Threshold 0 gives one part, threshold 8 a single PUT. Scripted clock, sleep and transport.
- The runner's server keeps the object and the open upload, and decides from the method, the URI and the headers. It fails the trace if Create, a part or the DELETE carries `if-none-match`. From the trace it takes only `cfg` and `last`.
- After each request compare the object, `applied`, `open` and the attempts. After the call compare `err`, `refusal`, `effect`, `abort`, `cancelled`, `cleanup_failed`, the status, and for a success size and digest. `Upload_Failure.attempts` and `status` are 0 after a cancel, as today; compare the requests counted by the server.
- The progress hook must have been called once with 3, except when the single PUT did not succeed: then never.
- If the trace ends while the call runs, the next committing request ends with `Tls_Validation` in `Handshake`: that error, the effect of the last state. A DELETE after the end of the trace gets 204 and is not compared.
- Checked in: the 14 right runs. Every prefix agrees too, and together they cover every `how`, refusal, effect and abort value.

`raven.json`: for `create.qnt` `{"samples": 1000, "traces": 300, "steps": 6, "seed": 12345, "runs": "^(made|small|exists|small_exists|rival|own|small_own|lost|gone|conflict|unknown|spent|cancel|denied)_run$", "verify": ["--backend", "tlc"]}` and `{"samples": 1, "steps": 6, "seed": 12345, "runs": "^wrong_[a-z_]+_run$"}`; `replays`: `odin/s3/replay_create`. Add the six `only_` runs to the entry of `upload.qnt`. Check the numbers with `raven verify --list`.

## Tests with expected values

New files `odin/s3/create_only_test.odin` and `odin/s3/transfer_progress_test.odin`. `retries` is 1 unless given. Write the first six rows with only the fields in place: they must fail before the change.

| Test | Expected |
| --- | --- |
| headers of every request, both shapes, `create_only` on and off | one `if-none-match: *`, signed, on the PUT or the POST with `uploadId`; off: none |
| completion 412; 200 with `PreconditionFailed` | `Precondition_Failed`, `Exists`, `None`, one POST, one DELETE, `abort` `Succeeded`; status 412; 200 |
| completion 500 `InternalError`, then 412; the same inside 200s | `Exists`, `Commit_Unknown`, two POSTs, both with the condition |
| 503 `SlowDown` twice; 503 `SlowDown`, then 404 `NoSuchUpload` | `Unavailable`; `Not_Found_Object`; both `None`, `Commit_Unknown` |
| 501 with `NotImplemented`; without a document | `Unsupported`, `Unsupported`, `None`, one POST; `Unavailable`, `None`, `Commit_Unknown`, one POST |
| 409 `ConditionalRequestConflict`; 409 with another code | `Http_Error` with `Conflict`; with `None` |
| 412 with the body cut; reply lost | `Unavailable`, `None`, `Commit_Unknown` |
| all rows above for the single PUT, where they apply | the same without a DELETE |
| the same answers with `create_only` off | exactly the errors and effects of the base, `refusal` `None` |
| cancel in the sleep after a 503 | `cancelled`, `Commit_Unknown`, one abort; without `create_only` `None` |
| clock fails before the second POST | `Clock`, `Commit_Unknown` |
| `refusal_of`: statuses 0 to 999 with no code and with each code | a table written on its own |
| `offer`: 0, equal, lower, above total, max u64 | as `offer_exact` |
| file of 3*64+5 bytes, 1, 2 and 4 workers, replies reversed; each answer waits until the hook has heard the earlier ones | exactly 64, 128, 192, 197; 64, 128, 133, 197; 5, 69, 133, 197; each with total 197 and on the calling thread |
| reader of 130 bytes in parts of 64 | (64, nil), (128, nil), (130, 130) |
| a part repeated after a lost connection | counted once |
| part 2 fails; cancel after the first call of the hook | no call after the failure was seen; `done` never the size |
| parallel download: 4 parts; a range; one GET; an empty object | total 4 steps at most; the range length; one call; none |
| resumed download with 2 of 4 parts present | the last call has the whole length |
| restart with a longer, then a shorter object | rises strictly; every `done` is within its total |
| the first call of the hook waits for a request that a worker can make only with the lock | the request comes: the hook runs under no lock. The servers hold answers back until the hook was called, so the test cannot pass because the hook came late |
| hook nil; allocation sweep of a refused upload | the requests of today; no leak |

**Real HTTP** (`tests/multipart/main.odin`, `tests/signing/multipart.py`; signed, 10 MiB, present modes stay): `only` succeeds; `exists` finds an object, 412, aborted, old bytes kept; `own` stores the object, answers 500 `InternalError`, then 412 and 404 for the DELETE: two POSTs, `Exists`, `Commit_Unknown`, `cleanup_failed`; `quiet` stores it and closes without an answer: `Commit_Unknown`; `old-server` answers 501. Each checks the header, its place in `SignedHeaders`, the exact list of events, and progress. Add one download with progress and 4 workers to `tests/parallel/main.odin`.

## Mutation controls

`replay_create/replay_test.odin` runs checked-in traces with a wrong executor:

| Wrong executor | Trace | Field |
| --- | --- | --- |
| the condition never reaches the server | `exists_run` | object |
| the call is made without `create_only` | `own_run` | effect |
| `busy` is sent without its document | `small_run` | attempts |
| the server does the work that the trace says was not done | `small_run` | object |
| the DELETE is answered 204 although nothing is open | `own_run` | abort |

`multipart/replay` gets two: `acked_bytes` counted twice, and `create_only` left out of the configuration. Changed expectations and damaged traces must be caught, as in the present runners.

Once, in a scratch copy, change the shipped code and record in `implementation.md` which check caught it: no header on the POST; header only on the first attempt; an unconditional repeat after 501; `write` not moved for `Retryable`; the idle cancel says `None`; `refusal` also without `create_only`; the abort skipped after `Exists`; `offer` without the first or the second comparison (renew the extraction: the theorem must fail); progress on a retry; progress from a worker thread; the meter made new in each round. A control that can loop runs with a time limit that kills the program.

## Tasks and documents

- New task `test:create`, in `depends` of `test`, with `build:port-raven` and `build:tls`: `odin test odin/s3/progress` and `odin test odin/s3/replay_create` (`-o:none -vet`, `-vet-packages:main` for the runner, bad memory fatal). `verify:packages` gets a line for `odin/s3/progress` like that of `odin/s3/effect`.
- The new native tests and the replay run once under the thread sanitizer and once under the address sanitizer.
- Bring up to date: `README.md` (create-only uploads, progress), `ODIN-PACKAGES.md`, `ODIN-MIGRATION.md` (two rows, and Bukko's adoption as open), `docs/migration/ravenuse-soko.md`, and `design.md`, `implementation.md`, `tests.md` in `odin/s3` and `odin/s3/multipart`.

## Not covered

- A server that ignores the condition answers 200 and replaces the object, and nothing in the answer shows it. The former Rust server of Soko does this on the completing request. The caller must know its server; the documents say so.
- The bytes of a doubtful object are not compared here. An abort after a lost completion can meet a server that still works on it, as today.
- The upload is refused at its end, after all parts were sent. A caller that wants to know early asks with `head_object` first.
- Without `create_only`, a temporary error with a service code still counts as "nothing happened", as [described before](soko-write-effect.md).
