# Pinned reader with joined ranges

Batch 15 of the Soko completion plan.

## Problem

A caller that reads small pieces of a large object (the directory of an archive, some pages, a footer) has only `get_object_bytes`: one request for each piece, one after the other, and it must pin the ETag and the size itself. `crates/soko-client/src/reader.rs` has a reader for this. Each request opens its own TLS connection here, so joining pieces saves more than in Rust.

## API

New file `odin/s3/reader.odin`. Everything is additive; no member of `s3.Error` or `Failure` changes.

```odin
Read_Range :: spans.Want // offset, length: u64

DEFAULT_READ_GAP   :: u64(64 << 10)  // these three are Rust's
DEFAULT_READ_SPAN  :: u64(8 << 20)
DEFAULT_READ_EXTRA :: u64(256 << 10)
DEFAULT_READ_BYTES :: u64(64 << 20)

Reader_Options :: struct {
	gap:         Maybe(u64), // most unasked bytes between two joined ranges; nil: default. 0: only ranges that touch
	max_span:    Maybe(u64), // most bytes of a joined request; a single range may be longer
	max_extra:   Maybe(u64), // most unasked bytes in one request
	max_bytes:   u64,        // most bytes that one call fetches; zero: default
	workers:     int,        // zero: DEFAULT_DOWNLOAD_WORKERS; 1 to MAX_DOWNLOAD_WORKERS
	cancel:      Upload_Cancel, // called only on the calling thread
	cancel_user: rawptr,
}
Reader :: struct { meta: Object_Meta, size: u64, /* private */ }
Ranges :: struct { data: [][]u8, /* private: the answers and their allocator */ }

reader_open    :: proc(r: ^Reader, c: ^Client, bucket, key: string, opts: Reader_Options = {}, fail: ^Failure = nil) -> Error
reader_close   :: proc(r: ^Reader) // also after a failed open, and twice
read_range     :: proc(r: ^Reader, offset, length: u64, fail: ^Failure = nil) -> ([]u8, Error)
read_ranges    :: proc(r: ^Reader, wants: []Read_Range, fail: ^Failure = nil) -> (Ranges, Error)
ranges_destroy :: proc(r: ^Ranges)
prefetch_tail  :: proc(r: ^Reader, length: u64, fail: ^Failure = nil) -> ([]u8, Error)
```

### Contract

- `reader_open` sends one HEAD. It needs a length and one strong ETag, else `Invalid_Response`. Bad options, also a `max_bytes` above `max(int)`, are `Invalid_Input` and nothing is sent; so is a `cancel` that is already set. The reader borrows the client, which must outlive it and not move.
- Every byte comes from the object of that HEAD. If it was replaced, a call that sends a request fails with `Precondition_Failed`; it does not begin again. The caller opens a new reader.
- `read_ranges` gives one slice for each range, in the caller's order, duplicates included. The slices are views into the answers: `ranges_destroy` ends them all, and nobody may write to them. After an error the result is empty: never a part of a batch.
- `read_range` gives bytes that the caller owns: `delete(data, c.allocator)`. It is answered from the kept tail if the tail holds the range. `read_ranges` does not look there (nor does Rust).
- `prefetch_tail` keeps the last `min(length, size)` bytes in the reader and returns a view of them, valid until the next `prefetch_tail` or `reader_close`. A tail that is long enough is not fetched again. After an error the old tail and its views are still valid.
- A range of length 0 is empty and sends nothing. A range that does not end inside the object is `Invalid_Range`; Rust does not clip either.
- `max_bytes` counts the answers of one call, extra bytes included, and is checked before anything is sent: `Limit`. It also bounds the tail. The slices take no other copy, so this is the memory of the data; the lists need a few words for each range.
- `Failure.part_number` is the number of the joined request that failed, counted from 1 in the order of the object. `attempts` and `retries` are its own.
- `read_range` and `read_ranges` only read the reader, so several threads may call them at once if the hooks and the client allocator allow it. `prefetch_tail` and `reader_close` need the reader alone.

Other differences from Rust: the tail does not cost a second copy for its reader; the memory has a limit; cancel; 412 and a foreign ETag have one error.

## Implementation

| Place | Change |
| --- | --- |
| `odin/s3/spans` (new, pure, core Raven fragment) | `inside`, `single`, `add`, `bytes`, `place`, `take`: which ranges one request fetches, where each lies in the answer, and the memory |
| `odin/s3/part_group.odin` (new) | private; moved out of `parallel.odin`, without a change of behaviour, and used by both |
| `odin/s3/reader_plan.odin` (new) | private; sorts, runs the loop over `add`, fills the places |
| `odin/s3/reader.odin` (new) | the calls |

**The shared workers.** Do this first, alone, and run the tests and replays of the parallel, restarted and resumed downloads on that state.
- `Part_Group` holds what both need: client, target, tag, `If-Match`, total, `pieces`, mutex, `stop`, `parts.State`, first failure, and one hook `work(group, index) -> (bytes: u64, out: Part_Failure)`. `claim_part`, `finish_part`, `give_up`, the worker, the loop with its repeats (`fetch_part`), `part_decide` and the join move there.
- `Part_Sink` keeps `group` (now a `^Part_Group`; the tests read `part.group.stop`) and gets a hook that stores a chunk. The download stores with `pwrite` and hashes for `resume`; the reader copies into its buffer. An attempt begins at byte 0 of its piece in both, so the download starts its hash there.
- `Download_Group` holds a `Part_Group` as its first field with `using`, plus stage, span, files and `reused`.

**The plan.** Sort indices by offset, then by end; equal ranges get the same place in either order. Skip empty ranges. Take each range with `add`; after false, `single` begins the next span. `take` reserves every span once it is finished. For each range: number of its span and `place`. `place` stays right when the span grows, because the first byte never changes.

**A call.** In this order: capability; the reader is open (`Invalid_Input`); every range `inside` (`Invalid_Range`); the tail (`read_range`, `prefetch_tail`); the plan (`Limit`, `Allocation`). Then all buffers are allocated on the calling thread, the workers run, and the slices are cut. No span: no thread and no request.

**The scheduler** is `odin/s3/parts`, unchanged. The spans have different lengths, so the group counts requests: `pieces` is the number of spans, `Finish` counts 1, and the end is `parts.complete(state, {first = 0, length = pieces, size = 1})`. All its theorems hold for this span. The length of each answer is checked before `Finish`, as in a download.

**Threads.** `min(workers, spans)`. If one worker is enough and there is no `cancel`, the work runs on the calling thread. Without `cancel` the join waits for each thread and does not poll. With it, the join asks every 5 ms as today.

**Ownership.** The call owns plan, buffers and group until every started worker was joined; then success moves the buffers into `Ranges`, into the reader (tail), or to the caller (`read_range`, whose one span is exactly the range). The reader owns target, tag, quoted tag and metadata.

## Invariants

- G1: every range lies whole inside the answer to one request, at the stated place.
- G2: the requests are ordered: a later one begins no earlier and ends later. All stay inside the object. They can overlap, as in Rust: a range that overlaps a span but would make it too long begins its own request.
- G3: a request of joined ranges respects `gap`, `max_span` and `max_extra`; the extra bytes are counted exactly. A call never fetches more than `max_bytes`.
- G4: all bytes come from the pinned version; a failure gives nothing and leaves the tail as it was.

### Lean: `odin/s3/spans/proofs`

`Spans.lean` is generated: `bin/raven ir extract-lean odin/s3/spans -o odin/s3/spans/proofs/Spans.lean`. `Joined.lean` proves, with the wrapping arithmetic of the shipped code, for every list of ranges inside an object that is sorted by offset:

| Theorem | Statement |
| --- | --- |
| `inside_exact` | `inside` holds if and only if offset + length <= size over the natural numbers, for all inputs |
| `add_exact` | when `add` joins and what it writes; nothing wraps |
| `add_good` | one more range keeps `Good`: every range inside the span; `extra` is exactly the number of bytes of the span that nobody asked for, at most the limit; the span is within `span` or is one single range. The first byte does not move |
| `plan_whole` | after the whole loop every range is in exactly one span, every span is `Good`, and the spans are ordered (G2) |
| `place_exact` | the place is right, does not wrap, and place + length is within `bytes` (G1) |
| `limits_hold` | G2 and G3 in plain numbers |
| `take_exact` | the reserved sum is exact, never wraps, never passes the limit |

`plan` in Lean is the loop of `reader_plan.odin`, written a second time: a model. The Odin loop, the sort and the slices are compared with an independent plan by a test (below).

### Quint: `odin/s3/specs/reader.qnt`

One trace is the life of one reader with one worker and one repeat, while somebody replaces the object. The seven calls and their joined requests are written down by hand, not computed. The order of several workers is the subject of `parallel.qnt`, whose replay runs the same `part_group.odin`.

| Action | What the runner does | Drives |
| --- | --- | --- |
| `open(kind)` | answers the HEAD: `ok`, `weak` ETag, `unsized`, `gone` 404 | `reader_open` |
| `call(a)` | `read_ranges` (`joined`, `long`, `empty`), `read_range` (`one`, `early`) or `prefetch_tail` (`tail4`, `tail2`) | the checks, the plan, the tail |
| `answer(kind)` | `serve`: 206, or 412 if the object was replaced; `ignored`: 206 of the present object whatever `If-Match` says; `busy` 503; `cut`: one unit, then `Truncated`; if the object was replaced, the connection is lost before the head | `part_decide`, the chunk hook, repeats, `Finish`, `Fail` |
| `replace` | the server holds the next version, also between two answers of a call | what the next answer is |
| `rest` | nothing | the reader did not open |

`safe` is `exact` (G4, and G1 for the bytes), `tail_right` (the tail is the end of the pinned version; a failed call did not touch it) and `bounded` (at most `retries + 1` requests for each span, and what was not opened pins nothing).

### Replay: `odin/s3/replay_reader`

Same form as `replay_stream`: strict decoding, exit 0, 1 or 2, scripted clock, sleep and transport. A unit is 7 bytes and the text of each version is different. It takes from a trace only `last`; the runner has its own table of the calls. It looks ahead to the next `call` and feeds the events up to its end to the transport. Compared:
- each request: method, target, `If-Match` with the pinned tag, the text of `Range`, the sleep before it, and that no request comes where the trace has none;
- after each call: error, `attempts`, `part_number`, the number of GETs (`sent`), every slice with `out`, and the tail (`prefetch_tail` with the kept length must return the kept bytes and send nothing);
- the result is empty after an error, and no allocation is left after `reader_close`.

A trace may end inside a call: the next exchange then answers `Tls_Validation`, which is final.

Checked in: all 16 right runs. The test demands that every action, call and kind occurs, and replays every prefix. `raven.json`: `{"samples": 1000, "traces": 300, "steps": 14, "seed": 12345, "runs": "^(joined|long|empty|spent|changed|ignored|lost|tail|tail_again|tail_more|tail_failed|tail_early|tail_batch|weak|unsized|gone)_run$", "verify": ["--backend", "tlc"]}`, then `{"samples": 1, "steps": 14, "seed": 12345, "runs": "^wrong_(follow|partial|loose|absolute|drops|endless)_run$"}`, and the runner under `replays`.

## Tests with expected values

| Test | Expected |
| --- | --- |
| Plans that the Rust tests state (gap, span, extra): `(5,3) (0,2) (5,3) (2,0)` of 10, limits 3, 8, 3 | one span 0-7; places 5, 0, 5, none |
| `(0,4) (1,2)` and `(0,5) (1,2)` of 8, limits 0, 4, 0 | 0-3 and 0-4; place 1 |
| `(2,2) (0,2) (2,2)` of 4, limits 1, 4, 1 | 0-3; `cd`, `ab`, `cd` |
| `(0,6) (4,6)` of 10, limits 0, 8, 0 | 0-5 and 4-9: they overlap |
| every list of up to 3 ranges in an object of 6, limits 0, 1, 2, 6 | equal to a plan on byte sets, written apart in the test |
| `inside`: `(max, 1)`, `(1, max)`, `(max, 0)` of `max(u64)`; range that ends at `max(u64)` | false, false, true; no wrap |
| only ranges of length 0; no ranges at all | no request, success |
| object of 10, three spans, workers 1, 2, 8 | the same bytes; at most that many requests open; one thread's work on the calling thread for one span |
| `max_bytes` = sum of the spans; one less | success; `Limit`, no GET |
| one 503; cut body; 404; 416; 412; other tag; 200; wrong total; too many bytes | as in the parallel download, `part_number` included; the result is empty |
| first span fails while others wait | first cause reported, no further claim, all joined |
| cancel before the first request, in a body, in a wait | `Invalid_Input` with `cancelled`, empty |
| HEAD with a weak, missing or doubled ETag or no length; no `Read`; `workers` 65; closed reader | `Invalid_Response`; `Policy_Denied`; `Invalid_Input` twice; no GET |
| tail: longer than the object; 0; empty object; shorter after longer; failure after success | whole object; empty, no request twice; no request; old view still right |
| two threads read while the tail is kept | right bytes (run it under the thread sanitizer) |
| allocation sweep over open, a batch, a tail and a read | `Allocation` or success, no leak, the old tail usable |

Loopback, `tests/reader/main.odin` with `tests/signing/reader.py`: object of 1,000,003 bytes, signed requests, 4 workers, 2 repeats, limits 1000, 100000, 1500.

| Case | Expected |
| --- | --- |
| `(900000,100003) (0,1000) (1500,1000) (3400,600) (500,700) (0,0) (500000,50000) (500000,50000)` | GETs `0-3999`, `500000-549999`, `900000-1000002`, each once; the right bytes in this order; two open at once (the server holds the first until a second arrives) |
| the same with `max_bytes` 154003 and 154002 | success; `Limit`, no GET |
| second span cut once; always | 4 GETs; `Unavailable`, `part_number` 2, 3 GETs for it |
| object replaced after `reader_open` | `Precondition_Failed`, empty |
| `prefetch_tail(4096)`, object replaced, `read_range` in the tail, then before it | 1 GET; the old bytes and no GET; `Precondition_Failed` |
| cancel after the first answer, inside the two others | `cancelled`; the program ends within seconds |

## Mutation controls

In `replay_test.odin`, with the field that must differ: the server serves the new version under the old tag (`joined`, `tail`: out; `changed`: err); it shifts the bytes by one (`joined`: out); it answers `serve` where the trace says `busy` (`long`: sent); the runner opens with `max_extra` 2 and `max_span` 7 (`joined`: range); it drops `replace` (`ignored`: err); it asks `read_ranges` where the trace reads one range in the tail (`tail`: sent). Changed values (one byte of `out`, `err`, `sent`, kept length, `tries`) and damaged traces must be caught or refused.

Once, in a scratch copy, each program with a time limit that also kills it, a few at a time; record in `implementation.md` what caught each:
- `spans`: `add` without the test of the gap, of the extra bytes, of the length; `>` for `>=` in the last one; `extra` not raised; the gap one too large; `last` lowered by a range inside; `place` from 0; `inside` by addition; `take` without the limit. These must also fail in Lean.
- plan: no sort; sort by offset only (say if nothing sees it); empty ranges not skipped; place taken before the sort's index is mapped back.
- group: `Finish` before the length check; second attempt goes on where the first ended; the end does not ask `complete`; the first cause replaced; a worker not joined after a failed start.
- reader: tail also for a range that begins before it; tail replaced before the success; view not cut at the end; result kept after an error; the check of the capability missing.

The proofs of `parts` and the replays of the three downloads must pass unchanged after the move.

## Tasks and documents

- New task `test:reader`, in `depends` of `test`: `odin test` of `odin/s3/spans` and `odin/s3/replay_reader` (the flags of `test:stream`), then the loopback program.
- `verify:packages` and `ODIN-PACKAGES.md`: one line for `odin/s3/spans` with the `--forbid` list of `odin/s3/delivery`.
- The native reader tests, `replay_parallel`, `replay_resume` and the loopback program once under the thread sanitizer and once under the address sanitizer.
- `README.md` (a section with an example), `ODIN-MIGRATION.md` (a row), `docs/migration/ravenuse-soko.md` (a row), and `design.md`, `implementation.md`, `tests.md` of `odin/s3`; names that moved also in `soko-parallel-download.md` and `port-soko-s3.md`.

## Not covered

- Each request opens its own connection, and cancel does not interrupt a silent one. Both need the HTTP client.
- `read_ranges` does not use the kept tail.
- Failing threads and allocations are not in the model; native tests cover them. No request goes to a real S3 service.
