# Parallel upload of bytes in memory

Batch 19 of the Soko completion plan. Bukko holds a whole document in memory and uploads it create-only.

## Problem

| Place | Today | Cost |
| --- | --- | --- |
| `upload_reader` | length unknown, one part at a time | a large object goes up serially, and every byte is copied into a part buffer |
| `upload_file` | parts at the same time, but only from a path | the caller would write a file first |
| `put_object_bytes` | one request | limited by `max_upload_bytes`; one lost connection repeats everything |
| `ceil_div`, `plan_core` | `Upload.lean` proves a second copy of the arithmetic | the shipped code is only tested |
| `report_acked` before a wait | without a `cancel` hook, a part acknowledged between the report and the wait is told with the next one | left from batch 18 |

## API

Additive. No existing name, field, error or request changes.

```odin
// upload_bytes.odin (new)
upload_bytes :: proc(c_: ^Client, bucket, key: string, data: []u8, opts: Upload_Options) -> (Put_Result, Upload_Failure)
```

- `len(data) <= multipart_threshold`: one PUT, also for empty data. Else parts as in `upload_file`, at most `concurrency` at once. The size of a part grows when 10,000 parts are not enough.
- **No part buffers.** Every request sends a slice of `data`. `max_buffer_bytes` is not read, zero included. All other options mean what they mean for `upload_file`.
- **Ownership.** `data` is borrowed until the call returns, on every path: all workers have been joined by then. The caller must not change it meanwhile. Nothing detects a change: a server that checks the signature refuses a part whose bytes changed after it was hashed, and `Put_Result.sha256` may differ from the object.
- `Put_Result.size` and `sha256` speak about the whole of `data`. `source_changed` is never set.
- `create_only`, `refusal`, `effect`, `progress`, `cancel`, the retries and the abort are those of [the create-only upload](soko-create-only-upload.md). `total` of the progress is `len(data)` from the first call.
- As for `upload_file` with more than one worker, the client's allocator and hooks must be safe on several threads. `cancel` and `progress` run on the calling thread only.
- Validation order: client, credentials, capability, options, content type, target, `cancel`, plan. Nothing is sent before.

## Parts

### `odin/s3/layout` (new, pure, core Raven fragment; drafted)

- `pieces(length, size)`: the quotient, rounded up.
- `choose(length, wanted, most, longest) -> Layout{size, count, ok}`: the wanted part size, or the smallest longer one with which `most` parts are enough.
- `fits(size, count, room) -> bool`: `count * size <= room`, without the product.

`plan_core` calls them for D, N and the memory limit: `choose(s, p, max_parts, min(max_part, max_upload))` and `fits(d, w, max_buffer_bytes)`. Every error stays as it is; the checks of the options and of `max(int)` stay in front and behind. `ceil_div` is exported and stays; a test compares it with `pieces`.

`part_extent` keeps its signature but for the calling convention, and asks `parts.count` and `parts.part` with `Span{0, size, d}`. So the slices of `upload_bytes`, the reads of `upload_file` and the lengths in the controller come from code that is already proved. It refuses `d == 0`, `i == 0`, `size == 0` and `i > count` first.

### `multipart.odin`

It has 1,184 lines. First move the requests (`digest_of`, `part_target`, `finish_part_*`, `run_part`, `do_single`, `do_create`, `do_complete`, `do_abort` and their small helpers) to `multipart_requests.odin`, without any other change; what both files use becomes `@(private)`. `multipart.odin` must end below 1,000 lines. Then:

- `is_file: bool` becomes `from: Upload_Input`, private: the `Upload_Source` (`File`, `Reader`, `Bytes`) and the path, reader or borrowed slice.
- `upload_impl` gets the source. For `Bytes` the size is known, no file is opened, `max_buffer_bytes` is replaced by `max(u64)` for the plan, `needs_check` is false, and the slots get no memory. `mp_destroy` frees `Slot.buf` only for the other two sources.
- `flow_bytes`, multipart: `Begin_Create`, `do_create`, workers if `plan.workers > 1`. For each part: `acquire_slot`, `poll_cancel`, set `s.buf` to the slice, `dispatch`, then hash that slice for `Put_Result.sha256` in pieces of 1 MiB, with `poll_cancel` and `report_acked` between them. The part is on its way while it is hashed. At the end `wait_idle`. `finish` completes, joins and aborts as today.
- `flow_bytes`, single: `poll_cancel`, `Probe` with eof, `do_single(m, data)`.
- With one worker the part is sent on the calling thread by `dispatch`, as for a file.

### The late report

`Mp.heard_acked` is the count that `report_acked` has read last, set also when it stays quiet. `wait_done`, which `acquire_slot` and `wait_idle` share, looks at `ctl.acked_bytes` under the mutex just before it waits. If a progress hook is set and the count is another one, it returns, and they unlock and begin their loop again. So the calling thread never sleeps on news.

## Invariants

- B1: an object made by this call is `data`, every piece at its place.
- B2: a part has one worker, and an acknowledged part is not sent again.
- B3: after the first failure or a cancel no part is dispatched and none is repeated (with several workers, a part dispatched before a cancel may still be sent); no request is alive when the parts are removed or the call returns.
- B4: only an upload without a failure is completed, and with `create_only` never over another object.
- B5: the effect is true, and after a failure the parts are removed or reported as left.
- B6: progress tells only acknowledged parts, and all of them before the next answer is needed.

### Lean: `odin/s3/layout/proofs` (drafted, compiles, standard axioms only)

`Layout.lean` is extracted. `Cut.lean` proves about it, for a length, a wanted size and a number of parts above 0:

| Theorem | Statement |
| --- | --- |
| `pieces_exact` | no fault; the least number of parts that covers the length |
| `choose_sound` | `ok` gives wanted ≤ size ≤ longest, 1 ≤ count ≤ most, and (count - 1) · size < length ≤ count · size: all covered, none empty |
| `choose_least` | it refuses exactly when no allowed size is enough, and takes the smallest one |
| `fits_exact` | equals count · size ≤ room over the natural numbers |

That the slices lie end to end is `part_exact` and `one_part` in `odin/s3/parts/proofs/Cover.lean`. `Upload.lean` stays: its reader model has no other home. Its header must say that its statements about division, plan and extents are about a second copy, and name the two proofs about the shipped code.

### Quint 1: `odin/s3/specs/bytes.qnt` (new, drafted)

12 right and 7 wrong runs pass, 1,000 random traces keep `safe`, TLC visits all 10,505 states. It has the form of `parallel.qnt`: a free worker gets the next part in the same step.

| Action | What the runner's server does | Drives |
| --- | --- | --- |
| `answer(p, "ok")` | 200 with the tag of the part | `finish_part_ok`, the next `dispatch` |
| `answer(p, "busy" / "lost")` | 503 `SlowDown`; `Socket_Io` in `Head` after the bytes were taken | the repeat in `run_part` |
| `answer(p, "denied" / "untagged")` | 403 `AccessDenied`; 200 without an ETag | `finish_part_fail`, the stop |
| `late(p, "ok" / "busy")` | the same after the stop | draining |
| `cancel` | the hook says yes; only with more than one worker | `poll_cancel` |
| `commit("answer" / "lost")` | 200, or 412 if the condition is there and an object too; `Truncated` in `Head` after the work | `do_complete` |
| `clean` | the DELETE: 204, or 404 if nothing is open | `do_abort` |

`safe` is `exact` (B1), `one_owner` (B2), `quiet` (B3), `earned` (B4), `honest` (B5), `heard` (B6). Each is broken by a `wrong_` run.

### Quint 2: `odin/s3/multipart/upload.qnt` (one configuration more)

`BYTES3` is `FILE3` with `needs_check: false`: the last dispatch verifies. New right run `bytes_run`: both parts sent, acknowledged in reverse order, completed without `source_check`. Check its trace in and add it to `raven.json`. The 30 traces of today must stay byte for byte.

## Replay: `odin/s3/replay_bytes` (new, package main, `quint-odin`)

Same form as `replay_parallel` and `replay_create`: strict decoding, exit 0, 1 or 2, a mismatch in the form that `raven quint shrink` reads, one trace is one real call of `upload_bytes` with real threads.

- `data` has pieces of 5 MiB and a last one of 1 byte; part size 5 MiB, threshold 0, one retry. No piece equals another. One buffer, filled once, and its two expected hashes are constants from Python.
- The server decides from method, URI, headers and bytes. It notes which piece arrived for each part, and that the slice points into `data` (no copy). It gives every part its own tag, and the completion must list exactly these, ascending.
- An event happens only when the waiting requests are `held` and the progress hook has heard exactly the bytes of `told`. The second condition is B6, and it orders an acknowledgement before the next event.
- After a failure, a `late` answer waits until the client has recorded the failure. The worker frees the URI of its part after that: the runner's allocator notices the free of the pointer that the request carried. Do not use a sleep for this.
- `opts.cancel` is set only if the trace has a `cancel`. So the other traces also run the wait without a time limit.
- If the trace ends while the call runs, waiting and new requests end with `Tls_Validation` in `Handshake`: that error, unless the state already has one. After a cancel the waiting requests get a good answer instead. A DELETE after the end gets 204 and is not compared.
- After the call compare `err`, `part_number`, `cancelled`, `refusal`, `effect`, `abort`, `cleanup_failed`, `tries`, the object, the last count of the hook, and for a success size, digest and tag.
- Checked in: the 12 right runs. Every prefix agrees too.

`raven.json`: for `bytes.qnt` `{"samples": 1000, "traces": 150, "steps": 14, "seed": 12345, "runs": "^(whole|backwards|alone|repeated|taken|lost|denied|untagged|unsent|alone_fails|cancel|cancel_last)_run$", "verify": ["--backend", "tlc"]}` and `{"samples": 1, "steps": 14, "seed": 12345, "runs": "^wrong_[a-z_]+_run$"}`; `replays`: `odin/s3/replay_bytes`. 150 traces, because each one hashes up to 20 MiB without optimization. The 150 generated traces took 72 s.

## Tests with expected values

New file `odin/s3/upload_bytes_test.odin`, the comparisons with the old arithmetic in `upload_layout_test.odin`, and the progress in the present `transfer_progress_test.odin`, with the private limits (parts of 64 bytes) unless given.

| Test | Expected |
| --- | --- |
| lengths 0, 1, 63, 64, 65, 128, 129, 197 with threshold 64; workers 1, 2, 4 | one PUT up to 64; else 2, 2, 3, 4 parts; the parts put together are `data`; size and SHA-256 as from `core:crypto/sha2` |
| every body of the row above | points into `data` |
| 197 bytes, 4 workers, the answers wait for each other | 4 requests at once; with 2 workers never more than 2 |
| production limits, 10 MiB + 5 bytes, 2 workers, counting allocator | peak below 1 MiB; no leak |
| `max_buffer_bytes` 0 and 1 | accepted; the same call of `upload_file` stays `Invalid_Input` and `Limit` |
| private limit of 3 parts, 193 bytes | parts of 65, 65, 63 bytes |
| part size above `max_upload_bytes` | `Limit`, stage `Validate`, nothing sent |
| nil client, anonymous, no `Write`, 0 and 65 workers, control character in the content type, empty key | the errors of `upload_file`, nothing sent |
| part 2 refused with 403, 2 workers | `Access_Denied`, part 2, one DELETE, no POST, no worker alive at return |
| part 1 answers 503 twice with one retry | `Unavailable`, `attempts` 2, one DELETE |
| cancel before the first request; between parts; in the wait before a repeat with 1 and with 2 workers; after the last part | `cancelled`; no request, else one DELETE; no POST |
| cancel while a part of 5 MiB is hashed (production limits) | no part is dispatched after it |
| create-only: 412; 500 `InternalError`, then 412; answer lost | as for `upload_file` in `create_only_test.odin` |
| completion without memory for the tag; allocation sweep over 3 parts | `Committed` with `Allocation`; never `None` after a POST was accepted; no leak |
| no worker can be started | not reachable from a test; say so |
| progress, 197 bytes, answers in reverse order | the calls of the file test, `total` 197 from the first |
| late report: 3 parts, 3 workers, no `cancel`; the hook's first call waits until part 2 was answered and 50 ms more; part 3 is answered only after the second call | 64, 128 and the size, for a file and for bytes. Fails without `heard_acked` |
| `plan_upload` against a copy of the old arithmetic, sizes 1 to 400 with small limits and the edges of u64 | equal plans and errors |
| `part_extent` against its old body, same grid | equal |
| `layout`: table and edges (length 1, `max(u64)`; size 1; most 1) | written by hand |

**Real HTTP** (`tests/multipart/main.odin`, `tests/signing/multipart.py`; signed, 10 MiB + 5 bytes, all present modes stay): `bytes` with two workers, where the server withholds two answers until both parts are there; `bytes-exists`, create-only over an old object: 412, aborted, old bytes kept; `bytes-reject`, an error inside the 200 of the completion. Each checks the events, the hash and the progress.

## Mutation controls

`replay_bytes/replay_test.odin` runs checked-in traces with a wrong executor: the condition never reaches the server (`taken_run`: object), the bytes of another piece are sent on (`whole_run`: stored), another waiting request gets the answer (`whole_run`: held), the hook drops one call (`whole_run`: told), the cancel is taken but the hook says no (`cancel_run`: told), a 503 more than the trace says (`alone_run`: tries), the DELETE says 204 although nothing is open (`lost_run`: abort). Changed expectations and damaged traces are caught as in the present runners.

Once, in a scratch copy, change the shipped code and record in `implementation.md` which check caught it: slice begins one part later; slice one byte short; workers not joined before the return; a buffer freed that was lent; the whole hash skips the last piece; hash before the dispatch is no error and must pass; `heard_acked` not used; no `poll_cancel` in the hash loop; `needs_check` true for bytes; `pieces` without the rest; `choose` without either comparison; `fits` with `<` (renew the extraction: a theorem must fail). A control that can loop runs with a time limit that kills the program.

## Tasks and documents

- New task `test:bytes`, in `depends` of `test`, with `build:port-raven` and `build:tls`: `odin test odin/s3/layout` and `odin test odin/s3/replay_bytes` (`-o:none -vet`, `-vet-packages:main` for the runner, bad memory fatal). `verify:packages` gets a line for `odin/s3/layout` like that of `odin/s3/parts`.
- The new native tests, the replay and the loopback mode `bytes` run once under the thread sanitizer and once under the address sanitizer.
- Bring up to date: `README.md` (uploads in parts, with an example that compiles), `ODIN-PACKAGES.md`, `ODIN-MIGRATION.md` (one row, and Bukko's adoption as open), `docs/migration/ravenuse-soko.md`, and `design.md`, `implementation.md`, `tests.md` in `odin/s3` and `odin/s3/multipart`.

## Not covered

- Every byte is hashed twice, for its part and for the whole, on different threads. No speed is claimed; each request opens its own connection, as today.
- `cancel` does not interrupt a silent connection, as before.
- No checksum header is sent for parts, as [described before](soko-checksum-headers.md).
- A change of `data` during the call is the caller's error and is not detected.
