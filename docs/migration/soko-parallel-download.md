# Parallel downloads: the scheduler and ranges

Batch 6 of the Soko completion plan.

## Problem

| Place | Today | Risk |
| --- | --- | --- |
| `claim_part`, `record_part_failure`, `download_worker`, end of `download_parts` in `odin/s3/parallel.odin` | the counters and the decision to publish are spread over four procedures | Nothing formal speaks about them. A lost failure or a part given out twice would publish a wrong file |
| `part_count`, `part_bounds` | tested on small sizes only | No proof that the parts cover the object, or that no sum wraps |
| `Parallel_Options` | no range; Rust has one | A large range can only be fetched by one GET |
| streamed parts | tested with a scripted transport only | The part sink has never run on real HTTP |

No wrong result of `download_file_parallel` is known.

## API

Additive only. New last field of `Parallel_Options`:

```odin
range: Maybe(Range_Spec), // nil: the whole object
```

- A malformed range is `Invalid_Input` before the HEAD, as in `download_file`. After the HEAD `resolve_range` applies; a range that the object cannot satisfy, also any range of an empty object, is `Invalid_Range`. Neither creates a stage.
- The file holds exactly the range. `max_bytes`, `parallel_above`, `part_size`, `expected_sha256` and `Parallel_Result.downloaded` speak about the range; `meta.length` stays the length of the object.
- A range that is not above `parallel_above` and `part_size` is one ranged GET through `download_single`, with `parts` 0. Rust cuts every range into parts; the bytes are the same.
- Without a range the requests on the wire, the errors and every `Failure` field stay as they are.

### `odin/s3/parts` (new, pure, core Raven fragment)

```odin
Span  :: struct {first, length, size: u64}          // wanted bytes, cut into pieces of size
Part  :: struct {first, last, offset, length: u64}  // place in the object, place in the file
State :: struct {next, running, finished, received: u64, stopped: bool}
Event :: enum u8 {Claim, Finish, Fail, Stop}
count    :: proc(s: Span) -> u64
part     :: proc(s: Span, index: u64) -> Part
advance  :: proc(s: ^State, parts: u64, event: Event, bytes: u64) -> bool
complete :: proc(s: State, span: Span) -> bool
```

`advance` returns true for `Claim` when the worker got part `next` (its value before the call), and for `Fail` and `Stop` when this event stopped the download, so that its cause is the one to report. The caller promises `length > 0`, `size > 0`, `first + length <= 2^64`, and sends `Finish` and `Fail` only for a part it holds.

### `parallel.odin` on top of it

Since the pinned reader ([its design](soko-pinned-reader.md)) the claim, the requests with their repeats, `part_decide` and the join are in `part_group.odin`, as `Part_Group` and `Part_Sink`. `Download_Group` holds a `Part_Group`, and `download_part_chunk` became `part_chunk` and `download_put`. The rules below are unchanged.

- `Download_Group` holds a `parts.State` (guarded by the mutex), the `parts.Span` and the object length `total`. These replace `next`, `completed`, `received`, `length`, `part_size`. The atomic `stop` stays, because chunks read it without the lock; it is set under the lock, only where `advance` returned true for `Fail` or `Stop`, together with `failure`.
- Every change of the state is one `advance` under the lock: claim, finished part, failed part (`Fail`), cancel and "no thread could be started" (both `Stop`; no part is held then).
- `Part_Sink` holds a `parts.Part`. `part_decide` checks `first`, `last` and `total` as today. `download_part_chunk` writes at `part.offset + written`. For a whole object this is the same place as today.
- After the join, `download_parts` publishes only if no failure is recorded and `parts.complete` is true; otherwise `Invalid_Response` as today.
- `part_count` and `part_bounds` go; `use_parts` stays and gets the wanted length. `test_download_part_partition` moves to the new package with the same expected values.

Ownership is unchanged: target, tag, stage and group belong to `download_parts` until every started thread is joined and destroyed. No new allocation and no new thread.

## Invariants

- P1: the parts cover the wanted range exactly, without overlap, and each is written at its place.
- P2: a part has one worker at a time; a finished part is not given out again; nothing is written after the join.
- P3: publication needs all parts, the exact length and, if given, the right digest.
- P4: after a failure or cancel no new part starts, the first cause is reported, and every worker is joined.
- P5: a call that fails before the rename leaves the old destination and no stage.

### Lean: `odin/s3/parts/proofs`

`Parts.lean` is generated: `bin/raven ir extract-lean odin/s3/parts -o odin/s3/parts/proofs/Parts.lean`. `raven verify` compares it with the Odin evaluator on generated vectors. `Cover.lean` proves, with the wrapping 64-bit arithmetic of the shipped code:

- `count_exact`: for a valid span `count` does not fault and is the rounded up quotient.
- `part_exact`, `one_part`: piece i has the stated bounds without a wrap, is not empty, ends inside the span, and every byte lies in exactly one piece (P1).
- `claim_fresh`, `one_owner`: over every sequence of events, a claim gives an existing piece that nobody holds, finished or gave up, and no piece has two places (P2).
- `complete_iff`: `complete` is true exactly when every piece is finished, none is held and nothing stopped the download. The byte count therefore never refuses a complete file (P3).
- `stopped_stays`, `first_cause`: after the first `Fail` or `Stop` no claim succeeds and no later cause is reported (P4).

Not covered by Lean: the lock, the threads, the writes, and that `parallel.odin` sends the events it should. The replay, the tests and the thread sanitizer look at these.

### Quint: `odin/s3/specs/parallel.qnt` (new)

One trace is one call of `download_file_parallel` with at most 3 parts, 1 to 3 workers, one repeat, a range or not, and no, a right or a wrong digest. A free worker claims at once, so a claim belongs to the step that made it free. That makes the order of the real threads irrelevant: the runner decides only which request is answered next. `safe` is `exact` (P1), `one_owner` (P2), `earned` (P3), `quiet` (P4) and `honest` (P5, and at most `retries + 1` requests for a part).

| Action | Drives |
| --- | --- |
| `answer(p, "ok")` | 206 with the whole part: `part_decide`, `download_part_chunk`, `Finish`, the next `Claim` |
| `answer(p, "busy")`, `answer(p, "cut")` | 503; one unit and then a lost connection: the repeat, or `Fail` |
| `answer(p, "changed")`, `"other"`, `"ignored"` | 412; 206 with another tag; 200 with the whole object: `Fail` |
| `late(p)` | an answer after the stop: the gate refuses it, `Fail` is not the first cause |
| `cancel` | the callback of the caller: `Stop`, or the last question before publication |
| `settle` | join, `complete`, length, digest, `stage_promote` |
| `rest` | nothing; the call has ended |

Signatures, waits and classes of failure of one request are the subject of `s3.qnt`; crash safety of the publication that of `publish.qnt`.

## Replay: `odin/s3/replay_parallel` (new, package main, `quint-odin`)

Same form as `replay_walk`: strict decoding, exit 0, 1 or 2, a mismatch in the form that `raven quint shrink` reads. From the trace come the configuration and `last`; everything else is compared. Each trace is run twice.

**On `parts`.** Send the events of each step to `advance` and compare `next`, `running` and `finished` with `given`, `held` and `finished`, `received`, `stopped`, the returned values, the bounds of every held part, and `complete` at `settle`.

**On the real `download_file_parallel`,** with real threads, a scripted clock, sleep and transport, a mutex allocator and a file in a private directory:

- One unit is 65,536 bytes, so `part_size` 2 units is allowed; `parallel_above` is 1. Byte i of the object is computed from i alone and has no period that divides a unit. The runner computes the expected file and its SHA-256 itself; the wrong digest is that of other bytes.
- The transport blocks each GET until the trace answers its part. An event may happen only when the set of blocked parts equals `held` of the state before it. A part that arrives and is not in `held`, or is already blocked, is a mismatch; so is one that does not arrive within 5 seconds. The runner never waits without that limit, and wakes all waiting requests on a mismatch.
- The configuration's `cancel` callback takes a `cancel` event under the same rule, and then stays true.
- `late(p)`: call the real `req.decide` with a right 206 head until it refuses, within the same limit. Then return `Head_Rejected`. This is how the runner sees the stop without private fields.
- For each request compare method, URI, `If-Match` and the text of `Range` with the runner's own numbers. Before each answer read the destination: it still holds the old bytes.
- After the call compare the error, `Failure.part_number`, `attempts`, `cancelled`, `digest_mismatch`, the requests per part with `tries`, the file with `dest`, `Parallel_Result` (`parts`, `downloaded`, `verified`), and that the directory holds one file.
- A trace may end while the call is running. If it was not stopped, the callback then returns true and a cancelled call is expected; if it was, the recorded cause. Waiting requests end like `late`.

Checked-in traces: the 12 right runs, as `<run>.itf.json`. The test checks that they cover every kind of answer, a cancel with and without waiting requests, more workers than parts, and both a ranged and a whole success. Every prefix of a right trace must agree too.

`raven.json`, for `parallel.qnt`: `{"samples": 1000, "traces": 300, "steps": 9, "seed": 12345, "runs": "^(whole|backwards|range|range_alone|digest|exhausted|changed|other|ignored|cancel|cancel_repeat|cancel_last)_run$", "verify": ["--backend", "tlc"]}` and `{"samples": 1, "steps": 9, "seed": 12345, "runs": "^wrong_(early|again|same|absolute)_run$"}`; under `replays`, `odin/s3/replay_parallel` with `parallel.qnt`. Check with `raven verify --list` that 12 and 4 runs are selected and that the other runners of `specs` keep their models.

## Tests with expected values

| Test | Expected |
| --- | --- |
| `parts`: length 1 to 40, size 1 to 12, first 0 and 7 | each byte once; `offset = first of the part - first`; 10 by 4 gives `0-3`, `4-7`, `8-9` |
| `parts`: first `max(u64)-9`, length 10, size 4; length `max(u64)`, size 1 and `max(u64)` | last byte `max(u64)`; count `max(u64)` and 1 |
| `parts`: every event in every state with counters 0 to 3 that a caller can reach | a table written independently in the test |
| parallel, object of 10, part 4, above 4, `Closed 1-9`, `Open 1`, `Suffix 9` | ranges `1-4`, `5-8`, `9-9`; 3 parts, `downloaded` 9, `meta.length` 10, the 9 bytes |
| the same with the digest of the 9 bytes; of the 10 bytes | `verified`; `Invalid_Response` with `digest_mismatch`, old file |
| `Closed 2-20` of 10 | bytes 2 to 9 |
| `Closed 3-5`, not above `parallel_above` | one GET `bytes=3-5`, `parts` 0, 3 bytes |
| `max_bytes` 9 and 8 with a range of 9 | success; `Limit` after the HEAD, no GET |
| `Closed 5-2`, `Suffix 0` | `Invalid_Input`, no HEAD |
| `Open 10` of 10; any range of an empty object | `Invalid_Range`, no GET, no stage |
| ranged: one 503, one cut body, 412, another total, cancel in the body | as for the whole object, `part_number` included |
| cancel at each question that one GET asks; without a digest 4, with one 5 | cancelled, no further question, old file; without a cancel all questions are asked |
| allocation sweep over a ranged call with one worker | `Allocation` and the old file, or success; no leak |

The present tests stay as they are, except the moved one. New ones go into `odin/s3/parallel_range_test.odin`; the range tests must fail before the option works.

**Real HTTP:** `tests/parallel/main.odin` with `tests/signing/parallel.py` on `loopback.Objects`. The loopback server handles one request at a time, so give `server` an optional threaded class; the present callers keep theirs. An object of 1,000,003 bytes, part size 65,536, 4 workers, signed requests:
- whole with digest: 16 GETs; range `Closed 70000-900000` with digest: 830,001 bytes in 13 GETs;
- one part cut once in its body: one more GET, right file; one part always cut: old file, `Unavailable`, its number;
- the object replaced after the first part was served: `Precondition_Failed`, old file;
- cancel after the first part: `cancelled`, old file.

The server proves that two requests were open at once by holding the first until a second arrives, with a time limit, and that no more than 4 were in any one round of a download. No stage is left in any case. The whole program ends in a few seconds.

## Mutation controls

`replay_test.odin` runs checked-in traces with a wrong executor and expects the named field:

| Wrong executor | Trace | Field |
| --- | --- | --- |
| the `parts` driver drops the `Fail` event | `changed_run` | stopped |
| the `parts` driver finishes with one byte less | `whole_run` | received |
| the transport answers another waiting part than the trace says | `backwards_run` | held |
| the transport serves the bytes of the object's start for a range | `range_run` | error (digest) |
| the callback ignores the cancel | `cancel_run` | late (no refusal within the limit; the controls use a short one) |
| the server repeats a 503 once more than the trace says | `range_alone_run` | error |

Changed expectations (another part number, one more try, another unit in `dest`, another error) and damaged traces must be caught or refused, as in `replay_walk`.

Once, in a scratch copy, change the shipped code and record in `implementation.md` which check caught each: `count` without the rounding; `part` with `first` instead of `offset` for the write; `Claim` without the stop check; `Claim` that does not move `next`; `Fail` that does not stop; `complete` without `running`, without `finished`, without `received`; the chunk written at `part.first`; a later cause that replaces the first; a failed part that sends `Finish`; no cancel question before publication; the digest compared with the whole object's length. A change that no check catches because another guard covers it is written down as such.

## Tasks and documents

- New task `test:parallel`, in the dependencies of `test`: `odin test` of `odin/s3/parts` and of `odin/s3/replay_parallel` (this one also `-vet-packages:main`), both `-o:none -vet` with bad memory fatal; then build `tests/parallel` with `-o:none -vet` and run `tests/signing/parallel.py`.
- `verify:packages` gets one line for `odin/s3/parts` with the same `--forbid` list as `odin/s3/pages`; the same line goes into `ODIN-PACKAGES.md`.
- The parallel tests and the replay run once under the thread sanitizer and once under the address sanitizer.
- Bring up to date: `ODIN-PACKAGES.md` (`parts`, `replay_parallel`), `ODIN-MIGRATION.md` (row "Parallel ranged file downloads"), `docs/migration/ravenuse-soko.md`, `docs/migration/port-soko-s3.md` ("No Lean or Quint file" and the names that move), `README.md` (a short section: parts, range, cancel, what must be thread safe), and `design.md`, `implementation.md`, `tests.md` of `odin/s3`.

## Not covered

- Cancel does not interrupt a connect, a TLS handshake or a silent read; it waits for the time limit. That needs a handle in the HTTP client.
- Every part opens its own connection. Nothing here claims a speed.
- A changed object ends the download unless the caller allows [restarts](soko-download-restart.md). A later call can go on with the parts only if the caller asks for [resume](soko-resume-download.md).
- The model has no failing write, thread or allocation. The replay's transport is scripted; the loopback program covers real HTTP, but not TLS.
