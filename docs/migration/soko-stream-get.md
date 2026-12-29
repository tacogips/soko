# Streaming GET

Batch 14 of the Soko completion plan.

## Problem

`get_object_bytes` holds the whole object in memory and `download_file` needs a file. `crates/soko-client` also has `get_object_stream_with_options`: the caller reads the body as it arrives. A caller that unpacks, hashes or forwards a large object has no such call here.

Two things differ on purpose:
- Rust gives a response that the caller reads. The HTTP client here is synchronous, so the client calls the caller. No thread is added.
- Rust hands out whatever a 2xx answer carries, for example a 200 with the whole object where a range was asked for. Here the head must fit the request before the caller hears anything, as in `get_object_bytes`.

## API

New file `odin/s3/stream.odin`. Everything is additive; no member of `s3.Error` changes.

```odin
Stream_Action :: http.Stream_Action // Continue, Stop

Stream_Head :: struct {
	meta:   Object_Meta,
	first:  u64,        // place of the first byte in the object
	length: Maybe(u64), // bytes to come; nil if the server states no length
	total:  Maybe(u64), // length of the whole object, if stated
}
Stream_Options :: struct {
	range:         Maybe(Range_Spec),
	if_match:      Maybe(string),
	if_none_match: Maybe(string),
	pin_total:     Maybe(u64), // checked with a range only, as in Get_Options
	max_bytes:     u64,        // zero: no limit. The response cap of the client does not apply
}
// open may be nil. chunk is required.
Stream_Hooks :: struct {
	user:  rawptr,
	open:  proc(user: rawptr, head: ^Stream_Head) -> Stream_Action,
	chunk: proc(user: rawptr, data: []u8) -> Stream_Action,
}
Stream_Result :: struct { head: Stream_Head, delivered: u64 }
stream_result_destroy :: proc(r: ^Stream_Result, allocator: mem.Allocator)

get_object_stream :: proc(
	c: ^Client, bucket, key: string, hooks: Stream_Hooks, opts: Stream_Options = {}, fail: ^Failure = nil,
) -> (Stream_Result, Error)
```

`Failure` gets one field at its end: `delivered: u64`, the bytes that `chunk` got before the error. It is 0 for every other operation.

### Contract

- `open` is called at most once, before the first `chunk`. It is called when the first byte is there, not when the head arrives: an attempt that breaks off earlier may still be repeated, and the next answer may be about another object. For an empty object it is called at the end. A successful call always called it.
- Each `chunk` gets the next bytes, never an empty slice. Once `open` was called, no other attempt follows. A later error ends the call with the usual error and `delivered`.
- Anything but `Continue` stops the call: `Invalid_Input` with `Failure.cancelled`, as in the downloads. The bytes of the `chunk` that says `Stop` count as delivered.
- **Bytes that were given are not yet a success.** Only the return value is: the answer may break off after its last byte.
- There is no hidden continuation. To go on, call again with `range = {kind = .Open, first = head.first + delivered}` and `if_match` set to the quoted ETag, copied in `open`. If the caller had asked for a closed range, keep its `last`.
- `head` is valid until `get_object_stream` returns, `data` until `chunk` returns. The caller may not change either. On success the result owns the head: `stream_result_destroy(&r, c.allocator)`. After an error it is empty.
- The hooks run on the thread that runs the transport: the calling thread, unless the client has a transport hook that uses another. No lock is held. `context.allocator` in a hook is the caller's; the HTTP client sets that of the client, which is not what a caller expects who frees outside.
- Time spent in a hook counts against `idle_timeout`. A hook that is slower ends the call with `Unavailable`. `Stop` is seen when data arrive, not while the connection is silent (cancel handle: outside this repository).

## Implementation

| Place | Change |
| --- | --- |
| `odin/s3/delivery` (new, pure, core Raven fragment) | `State`, `accept`, `fits`, `tell`, `give`, `stop`, `whole`: what the caller was given |
| `get_request.odin` (new) | private; the preparation that `get_object_bytes` does today (target, conditions, range header, pinned tag and total), moved and used by both calls. Move it first, alone, and run the tests |
| `gate.odin` | `Gate.stream: ^Stream_Sink`. The checks of the head are shared; at their end `gate_decide` calls `stream_accept` instead of `sink_decision` |
| `machine.odin` | `classify_http`: `Cancelled` with `gate.stream` set gives `gate.reason` and `Local`, as it does for a part. `run` does not change |
| `types.odin` | `Failure.delivered` |

`Stream_Sink` (private) lives in the frame of `get_object_stream` and borrows the hooks, the `Request_Spec` and the `Run_Info`. It owns the head until success moves it.

`stream_accept`, after the shared checks:
1. If the caller was already told, reject with `Invalid_Response`: only a wrong transport hook sends a second head.
2. Release the metadata of an earlier attempt. Read the new ones with `parse_object_meta` and the year of `Run_Info.now`; an error is the reason of the rejection (`Invalid_Response`, `Allocation`).
3. Length: from the range, else from `Content-Length`, else unknown. A length above `max_bytes` is `Limit`, before the first byte.
4. `state = delivery.accept(length or max_bytes, known)`, where a `max_bytes` of zero is `max(u64)`. Return `Stream` with that limit and, if known, `expected`.

`Request_Spec.max_response` is the same limit, so that the default cap of 16 MiB does not end a stream.

The chunk callback, in this order:
1. a reason is set (stopped, or a rule was broken): `Stop`, and the reason stays; an empty piece is passed over;
2. not `fits`: reason `Invalid_Response`, `Stop`. `on_attempt` empties the sink before every attempt, so without an accepted head nothing fits;
3. if `tell`: **set `spec.replayable = false`**, then call `open`; if it stops: `delivery.stop`, reason `Invalid_Input`, `Stop`;
4. `give`, then call `chunk`; if it stops, the same.

`run` already refuses to repeat a request that is not replayable, for every kind of failure; that rule is proved (`again_exact`).
After `run` succeeds: a set reason is the error; a status other than that of the accepted head, `resp.count` different from `delivered`, or not `whole` gives `Invalid_Response`; if `tell`, call `open`. Every error return after the preparation sets `fail.delivered`.

Before anything is sent, in this order: capability; `chunk` is nil (`Invalid_Input`); then the checks of `get_object_bytes`, unchanged.

## Invariants

- S1: the caller gets a prefix of what it asked for, in order, each byte once, from the one representation that `open` described.
- S2: success means that `open` was called and that every byte of the stated length was given. If the server states no length, the proper end of the chunked body counts.
- S3: the attempt that called `open` is the last one.
- S4: after `Stop` no hook is called and the call reports a cancel.

### Lean: `odin/s3/delivery/proofs`

`Delivery.lean` is generated. `Pieces.lean` is about any list of `tell`, `give` and `stop` on an accepted answer:

| Theorem | Statement |
| --- | --- |
| `give_exact` | a piece is counted if and only if the caller was told, did not stop and has room for it |
| `delivered_exact` | `delivered` is the sum of the counted pieces, never wraps, never passes the limit |
| `told_once` | `tell` is true at most once, and exactly once if a piece was counted |
| `stopped_stays` | after `stop`: no `tell`, no `give`, not `whole` |
| `whole_exact` | with a stated length, `whole` holds if and only if nothing was stopped and the pieces add up to it |

Not proved: that the bytes are the right ones, and that the client calls the package in the order above. The replay checks both.
### Quint: `odin/s3/specs/stream.qnt`

One trace is one call: whole object, open range, chunked body without a length, or empty object, with 0 to 2 retries. One answer is several steps. `safe` holds S1 to S4 and the bound on attempts and waits.

| Action | What the runner does | Drives |
| --- | --- | --- |
| `refuse(how)` | `dial`: `Connect`; `trust`: `Tls_Validation`; `busy` 503, `gone` 404, `changed` 412, `same` 304; `other`: 206 for a whole object, 200 for a range; `large`: an object whose stated length is above `max_bytes` | `run`, `classify_http`, `gate_decide`, `stream_accept` |
| `accept(v)` | 200 or 206 with the ETag of version v | `gate_decide`, `stream_accept` |
| `piece(say)` | calls the client's stream callback with the next piece; the caller's hooks answer: `go`; `stop` from `chunk`; `refuse` from `open` | the chunk callback, `delivery` |
| `break(how)` | `cut`: `Truncated`, after the last piece `Timeout`; `garbled`: `Invalid_Framing` | `classify_http`, `run` |
| `end(say)` | returns a success, also after too few pieces | the checks after `run`, `open` of an empty object |
| `rest` | nothing | the call has ended |

### Replay: `odin/s3/replay_stream`

Same form as `replay` (strict decoding, exit 0, 1 or 2, scripted clock, sleep and transport). It takes from a trace only the configuration, the version and `last`. Observed and compared:
- before each exchange: attempts, the sleep since the last one, request (method, target, `range`);
- after each `piece` and `end`: what `open` was told (ETag, `first`, `length`, `total`) and the exact bytes of every `chunk`; what the callback returned (`Stop` if and only if `say` is not `go`);
- at the end: error, `status`, `attempts`, `retries`, `cancelled`, `delivered`, and the result, which is empty after an error.

The three pieces of each version are different texts of one size. The range is `{kind = .Open, first = one piece}`; `max_bytes` is three pieces; the object of `large` has five. A trace may end early: idle, the next exchange answers `Tls_Validation`; in a body, `Invalid_Framing`; both are final.

Checked-in traces: all 21 right runs. The test demands that every action, `how` and `say` occurs, and replays every prefix.

`raven.json`: `{"samples": 1000, "traces": 300, "steps": 12, "seed": 12345, "runs": "^(whole|fresh|cut|cut_last|spent|garbled|garbled_early|short|large|range|range_other|changed|gone|same|trust|stop|stop_last|refuse|unsized|empty|empty_refuse)_run$", "verify": ["--backend", "tlc"]}`, then `{"samples": 1, "steps": 12, "seed": 12345, "runs": "^wrong_(repeats|early|short|deaf|endless)_run$"}`, and the runner under `replays`.

## Tests with expected values

Native, `odin/s3/stream_test.odin`, scripted transport, 2 retries, object of 10 bytes in pieces of 4, 4 and 2 unless given:

| Test | Expected |
| --- | --- |
| whole; without `open` | `open` once with `first` 0, `length` 10, `total` 10 and the metadata; 3 chunks; `delivered` 10 |
| range 2 to 7; suffix 3 | `first` 2, `length` 6, `total` 10; `first` 7, `length` 3 |
| chunked without a length | `length` and `total` nil; success |
| empty object; empty object and `open` stops | `open` once, no chunk, success; `Invalid_Input`, `cancelled` |
| 503, then cut before the first byte, then success with another ETag | 3 attempts, sleeps 50 and 100; `open` once with the last ETag; no leak |
| cut after 4 bytes | `Unavailable`, 1 attempt, no sleep, `delivered` 4, status 200, empty result |
| `Stop` in the second chunk; in `open`; an action value of 7 | `Invalid_Input`, `cancelled`, `delivered` 8; 0; as `Stop` |
| stated length 11, `max_bytes` 10; `max_bytes` 11 | `Limit`, `open` not called; success |
| `Last-Modified` malformed; two `ETag`; 200 for a range; 206 unasked; wrong total | `Invalid_Response`, `open` not called, 1 attempt |
| `if_match` and another strong ETag; weak `if_match`; 304; 412; 404; 416 | the errors of `get_object_bytes` for the same script, compared by calling both |
| no capability; no `chunk`; bad key; inverted range | `Policy_Denied`; `Invalid_Input`; `Invalid_Key`; `Invalid_Input`; nothing sent |
| transport hooks that break the rules: too many bytes; success after 8 bytes; goes on after `Stop`; second head after a piece; never asks for a decision | `Invalid_Response`; the same; the cancel, no further hook call; `Invalid_Response`; `Invalid_Response` |
| client with `max_response_bytes` 5 | the stream succeeds; `get_object_bytes` gives `Limit` |
| allocation sweep over a call with one repeat | success or `Allocation`, no leak, `open` at most once |
| `odin/s3/delivery`: every list of up to 4 steps with pieces 0 to 3, limits 0 to 4 and `max(u64)` | equal to a list kept in the test |

Loopback, `tests/stream/main.odin` with `tests/signing/stream.py`, real sockets and signed requests:

| Case | Expected |
| --- | --- |
| object of 20 MiB + 3 bytes | SHA-256 right; the peak of a tracking allocator is below 1 MiB |
| the same object chunked, no length | the same digest |
| chunked, longer than `max_bytes` | `Limit`; `delivered` not above `max_bytes` |
| cut in the middle, then a second call with an open range and `if_match` | `Unavailable`, 1 GET, `0 < delivered < size`; then success; both parts together have the right digest |
| the same, but the object is replaced between the calls | second call: `Precondition_Failed`, nothing given |
| connection closed after the head, then a good answer | success, 2 GETs, `open` once |
| `Stop` after the first chunk | `cancelled`; the server sees the connection close |
| `chunk` sleeps 400 ms, `idle_timeout` 100 ms | `Unavailable`, 1 GET, `delivered` is the size of the first chunk |

## Mutation controls

In `replay_test.odin`, with the field that must differ:

| Wrong executor | Trace | Field |
| --- | --- | --- |
| the second piece never reaches the client | `whole` | heard |
| the pieces come from the other version | `fresh` | heard |
| the caller goes on where the trace says `stop` | `stop` | say |
| the short answer states no length | `short` | err |
| `max_bytes` is not set | `large` | decision |
| the sleep hook records half the time | `whole` | wait |

Also change single values of the last row (error, `delivered`, `told`, attempts, status) and expect that field.
Once, in a scratch copy, each run with a time limit that also kills the program: `replayable` is not cleared; it is cleared only after `open`; `open` is called when the head is accepted; it is not called for an empty object; `whole` is not asked; `fits` always holds; the state is not reset for a new attempt; the old metadata is not released; `Failure.delivered` is not set; `max_response` stays the client's; `Cancelled` counts as `Transport`; the check of `max_bytes` is missing; `delivered` wraps or counts a piece twice (must also fail in Lean). Record in `implementation.md` which check caught each. The second one changes nothing that can be seen from outside; say so if no check catches it.

## Tasks and documents

- New task `test:stream`: `odin test` of `odin/s3/delivery` and `odin/s3/replay_stream`, then the loopback check. It joins `depends` of `test`.
- `verify:packages`: one line for `odin/s3/delivery`, with the same `--forbid` list as `odin/s3/progress`.
- `README.md` (a section with an example of going on after a cut), `ODIN-PACKAGES.md`, `ODIN-MIGRATION.md` (a row), `docs/migration/ravenuse-soko.md` (a row), and `design.md`, `implementation.md` and `tests.md` of `odin/s3`.

## Not covered

- A reader that the caller pulls from: see the [pinned reader](soko-pinned-reader.md). A check against a digest: the caller sees every byte and can hash it.
- Which slices the bytes arrive in is not promised. Today they have at most 64 KiB.
- Failing allocations are not in the model; the native sweep covers them. No request goes to a real S3 service.
