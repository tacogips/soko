# The caller learns what a failed write may have done

Batch 3 of the Soko completion plan.

## Problem

| Place | Today | Risk |
| --- | --- | --- |
| `run` in `odin/s3/machine.odin`, for PUT and DELETE | a lost reply ends as `Unavailable`, like a refused connection | The caller cannot tell "nothing happened" from "it may have happened" |
| conditional PUT with retries | the first write succeeds, its reply is lost, the second gets 412 | Our own write looks like somebody else's object |
| DELETE with retries | the same, the second gets 404 | Our own deletion looks like a missing object |
| `snapshot_file` in `odin/s3/files.odin` | copies up to the size seen at the start | A file that grows is uploaded cut short, and one rewritten in place is uploaded mixed, both as a success |

Retries, error values and the requests on the wire do not change. A caller that does not read the new fields sees one difference: a source that changed while it was copied is now an error.

## API

```odin
// types.odin
Write_Effect :: effect.Effect // None, Unknown, Committed
Failure :: struct { ...,
	effect:         Write_Effect, // PUT and DELETE: what this call may have done to the object
	source_changed: bool,         // the file changed while it was copied; nothing was sent
}
```

- `None`: no attempt of this call changed the object. `Unknown`: one may have. `Committed`: the server accepted one, although the call failed.
- New fields go at the end of `Failure`. Operations that only read always report `None`. No member of `s3.Error` changes. Success still leaves `fail` untouched.
- `Precondition_Failed` or `Not_Found_Object` is an answer about other writers only together with `None`.
- `File_Snapshot` gets `source_changed: bool`. `snapshot_file` gets a last parameter `fault: ^Snapshot_Fault = nil`. `Client.snapshot_fault: ^Snapshot_Fault` is nil in normal use, borrowed, and used on the calling thread only:
  `Snapshot_Fault :: struct {on_step: proc(user: rawptr, step: Snapshot_Step, copied: u64), user: rawptr, fail: Snapshot_Step}` with `Snapshot_Step :: enum {None, Block, Probe, Stat}`. `on_step` runs after each copied block, before the probe read and before the last `fstat`. `fail` makes the probe or the last `fstat` report an I/O error.

## Parts

### `odin/s3/effect` (new, pure, core Raven fragment)

```odin
Effect :: enum u8 {None, Unknown, Committed}
Reply  :: enum u8 {Not_Sent, Refused, Accepted, Unclear}
judge  :: proc(sent: bool, status: u32, complete: bool, transient: bool) -> Reply
add    :: proc(e: Effect, r: Reply) -> Effect
```

| Evidence of one attempt, first match | Reply | `add` |
| --- | --- | --- |
| not sent | `Not_Sent` | unchanged |
| status 200 to 299, body complete or not | `Accepted` | `Committed` |
| complete answer 300 to 499, not transient | `Refused` | unchanged |
| everything else: no status, incomplete answer, transient answer, 5xx, odd status | `Unclear` | `Unknown`, unless already `Committed` |

### `odin/s3/write_effect.odin` (new, package s3)

- `request_sent(hf: http.Failure) -> bool` is false for the phases `Dial` and `Handshake`, and for `Validate` with `Invalid_Input`, `Policy_Denied`, `Limit`, `File_Io` or `Allocation`. `Validate` with any other error means that a custom transport did not set the phase: true. `Send` is true, because the last write may have reached the server before it was reported as failed.
- `transient` is `retryable_status(status) || retryable_code(code)`: an answer that the retry policy would repeat decides nothing. This holds also when the budget is used up. An "internal error" says that the server failed, not that it did nothing.
- `reply_of_failure(hf)` and `reply_of_status(status, code)` call `judge`. A status outside 0 to 999 becomes 0.

### `run`

- `Run_Info` gets `effect`. For `Put_Object` and `Delete_Object`, `run` adds one reply after every return of the transport: failure, success or error status. It does so before the retry decision.
- Every error return of `run` sets `fail.effect` after `set_fail`, which clears the struct; one `defer` at the top does this. That includes failures **before** a later attempt (clock, signing, allocation).
- `put_object_bytes` and `put_object_file`: when `put_finish` fails after a 2xx, set `fail.effect = info.effect`, which is `Committed`.
- `run_once`, the multipart controller and `Upload_Failure` do not change.

### `snapshot_file`

1. Copy as today. End of file before the first size: `File_Io` and `source_changed` (the error is the same as today).
2. Read one more byte (repeat on `EINTR`). A byte: `File_Io`, `source_changed`, also when the size equals `max_bytes`. A read error: `File_Io` only.
3. `fstat` again. Size or modification time (seconds and nanoseconds) differ: `File_Io`, `source_changed`. A failed `fstat`: `File_Io` only.

Every error closes both descriptors, returns `fd = -1` and leaves no scratch file. `put_object_file` copies `source_changed` into `Failure` after `set_fail`; `attempts` is 0 and `effect` is `None`.

## Invariants

- E1: `None` only if no attempt was applied by the server; `Committed` only if one was.
- E2: a 412 or 404 with `None` was caused by the state that others left, not by this call.
- E3: every attempt sends exactly the bytes whose length and SHA-256 are reported.
- E4: a source that was seen to change is never sent.

### Lean: `odin/s3/effect/proofs`

`Effect.lean` is generated (`bin/raven ir extract-lean odin/s3/effect -o odin/s3/effect/proofs/Effect.lean`), so the theorems are about the shipped `judge` and `add`. `Honest.lean` proves for every list of attempts:

- `none_sound`, `committed_sound`: E1, given `Attempt.Fair`: a request not sent or refused did nothing, an accepted one was done, an unclear one may be either. `Fair` is an assumption about servers and is named as such.
- `unknown_exact`: `Unknown` if and only if one reply was unclear and none was accepted. A client that always says "unknown" fails this.
- `refused_exact`, `not_sent_exact`: the rows of the table that lead to `None`.

### Quint: `odin/s3/specs/effect.qnt`

State: kind of write (`put`, `create` with If-None-Match `*`, `replace` with If-Match, `delete`), retry budget 0 to 2, the object (`absent`, `old`, `ours`, `theirs`), `applied` (what the server really did), attempts, phase, error, status, effect. `safe` is `none_is_true`, `committed_is_true`, `decisive` (E2), `success_is_true` and `bounded` (at most retries + 1 attempts). `applied` follows the server's branch and `effect` the client's rule, so none of them is true by construction.

| `exchange(how, does, rival)` | What the runner's transport does | Drives |
| --- | --- | --- |
| `dial` | `Connect`, phase `Dial`, status 0 | `request_sent`, retry in `run` |
| `lost` | works or not (`does`), then `Truncated`, phase `Head`, status 0 | `reply_of_failure` |
| `cut` | works, then `Truncated`, phase `Body`, status 200 | `reply_of_failure` |
| `busy` | works or not (`does`), then a complete 503 | `reply_of_status` |
| `deny` | complete 403 | `reply_of_status` |
| `answer` | decides by the object: 200, 204, 404 or 412 | success path, `reply_of_status` |
| `rival` | before the request another writer puts or removes the object | E2 |
| `rest` | nothing | the call has ended |

### Replay: `odin/s3/replay_effect` (new, package main, `quint-odin`)

- One trace is one real call of `put_object_bytes` or `delete_object` on a real `Client` with scripted clock, sleep and transport. The runner's server keeps its own object and decides 200, 204, 404 or 412 from the method and the condition headers of the request it receives. From the trace it takes only the configuration, `how`, `does` and `rival`.
- After each exchange compare the object, `applied`, the status and the number of attempts. After the call compare the error, `Failure.effect`, `Failure.attempts` and `Failure.status`. A successful call has no `Failure`: compare that the model says `Committed`, that the object is right and that the put reports size and digest.
- A trace may end while the model is `running`. The client then sends once more; the transport answers `Tls_Validation`, phase `Handshake`. That ends the call and adds nothing, so `Failure.effect` must equal the last state's effect; for this one exchange expect one attempt more and `Tls_Validation`. A client that stops early, or sends after `done`, is a mismatch.
- Decode strictly (`require_exact_fields`, known names only, exit 2); print mismatches in the form that `raven quint shrink` reads. No sockets, no files, no actual value from the trace.
- Checked-in traces in `replay_effect/traces`: the seven right runs `own_write_run`, `rival_run`, `cut_run`, `delete_run`, `exhausted_run`, `recovered_run`, `denied_run`. The test also counts over them that every `how` and every kind occurs.

`raven.json`: for `odin/s3/specs/effect.qnt` two entries like `publish.qnt`: the seven right runs with `{"samples": 1000, "traces": 300, "steps": 5, "seed": 12345, "verify": ["--backend", "tlc"]}`, and `^wrong_(lost_is_none|busy_is_refused|sent_is_committed)_run$` with one sample. `replays`: `"odin/s3/replay_effect": {"models": ["odin/s3/specs/effect.qnt"]}`. `odin/s3/replay` is named there with `s3.qnt` alone.

## Tests with expected values

`retries` is 2 unless given. Extend `Step` in `client_test.odin` with `phase` and `status` of a failure (zero keeps `Handshake`, 0) and capture the bytes of a `File_Region`.

| Test | Expected error, attempts, effect |
| --- | --- |
| create: reply lost in `Head`, then 412 | `Precondition_Failed`, 2, `Unknown` |
| create: 412 at once; refused connection, then 412 | `Precondition_Failed`, 1 and 2, `None` |
| create: 200 with the body cut, then 412 | `Precondition_Failed`, 2, `Committed` |
| delete: reply lost, then 404; 404 at once | `Not_Found_Object`, 2 `Unknown`; 1 `None` |
| put: `Timeout` in `Send`; `Socket_Io` in `Head`; retries 0 | `Unavailable`, 1, `Unknown` |
| put: `Timeout` in `Dial`; `Tls_Validation` in `Handshake`; retries 0 | `Unavailable`, `Tls_Validation`; 1, `None` |
| put: 503; 500 with `InternalError`; 400 with `RequestTimeout`; 408; 429; retries 0 | 1, `Unknown` |
| put: 301, 400, 403, 409, 412, complete | 1, `None` |
| put: 403 with the body cut; retries 0 | `Unavailable`, 1, `Unknown` |
| put: 200 with a body over 1 MiB | `Limit`, 1, `Committed` |
| put: reply lost, then the clock fails; the same with a failing allocation | `Clock`, `Allocation`; `Unknown` |
| put: 200 with an ETag, copy of the tag fails | `Allocation`, `Committed` |
| put: a custom transport returns `Timeout` without a phase | `Unavailable`, `Unknown` |
| head, get, list, head bucket: reply lost | `Unavailable`, `None` |
| denied capability, bad key, bad condition, body over the limit | 0 attempts, `None`, also if `effect` held another value |
| put file: `Block` hook appends one byte; `Probe` hook appends one byte; size equal to the limit | `File_Io`, `source_changed`, 0 attempts, nothing sent |
| put file: hook appends at `Probe` and restores size and time at `Stat`, so that only the probe sees it | the same |
| put file: hook truncates before the last block | the same |
| put file: hook rewrites one byte in place (set an old modification time first) | the same |
| put file: hook renames another file over the path | success with the old bytes: the open file did not change |
| put file: `fail` at `Probe` and at `Stat` | `File_Io`, `source_changed` false, 0 attempts |
| put file, 131,089 bytes: 503, then 200; the source is rewritten between the attempts | success; both bodies equal the snapshot, its size and SHA-256 |
| every snapshot error above, and an allocation sweep | no scratch file, open descriptors as before, no leak |
| `judge` for statuses 0 to 999 and all flags; `add` for all 12 cells | the tables above |

Write the rows for the lost reply and the changed source first, with only the new fields and hooks in place; they must fail before the repair. Record that. Bukko's forms `put_object_bytes(&c, b, k, data, ct, &sf)`, the same with `{if_none_match = "*"}` and `{if_match = tag}`, and `delete_object(&c, b, k, &sf)` must compile as they are.

### Real HTTP: `tests/signing/writes.py` with `tests/writes/main.odin`

The fixture extends `Objects` of `loopback.py`: it checks every signature, honours `If-None-Match: *` and `If-Match`, and takes one fault per case, chosen by the case name.

| Case | Expected |
| --- | --- |
| `put_object_file`, 200,003 bytes; `download_file` whole and for a range | equal bytes on both sides, right SHA-256 |
| create; the server stores and closes without a reply | 2 requests, `Precondition_Failed`, `Unknown`; the stored bytes are ours |
| create; 200 with `Content-Length: 10` and no body | 2 requests, `Precondition_Failed`, `Committed` |
| create on an existing key | 1 request, `Precondition_Failed`, `None`; the old bytes stay |
| delete; removed, closed without a reply; the fixture answers 404 for a missing key | 2 requests, `Not_Found_Object`, `Unknown` |
| put file, retries 0, closed without a reply | `Unavailable`, status 0, `Unknown` |
| put to a port that was closed before | `Unavailable`, `None`, no request |
| download; the first body is cut in the middle | 2 GET requests, right bytes, no stage left |
| download; every body is cut | `Unavailable`; the old file stays, no stage left |

## Mutation controls

`replay_effect/mutation_test.odin` replays checked-in traces with a wrong executor and expects the named field:

| Wrong executor | Trace | Field |
| --- | --- | --- |
| the transport reports a lost reply with phase `Dial` | `own_write_run` | effect |
| the transport reports status 0 for a cut body | `cut_run` | effect |
| the client has one retry less | `recovered_run` | attempts |
| the condition header is dropped before the server sees it | `own_write_run` | status |
| the server does the work of a `busy` answer that the trace says was not done | `recovered_run` | object |

Once, in a scratch copy, change the package: `add` ignores `Unclear`; `judge` accepts an incomplete 403 as refused; `run` adds the reply only on the last attempt; no `defer` for the clock failure; no probe read; no second `fstat`. Record in `implementation.md` which check failed for each.

## Tasks and documents

- New task `test:writes`, in `depends` of `test`, depending on `build:port-raven` and `build:tls`: `odin test odin/s3/effect` and `odin/s3/replay_effect` (`-o:none -vet`, `-vet-packages:main` for the runner, bad memory fatal), then build `tests/writes` and run `python -B tests/signing/writes.py .raven/writes-check`.
- `verify:packages` gets one line: `odin/s3/effect` with `--forbid` for `odin/sigv4`, `odin/s3xml`, `odin/publish`, `odin/objectfs` and the HTTP package.
- Bring up to date: `README.md`, `ODIN-PACKAGES.md` (`effect` and its runner), `ODIN-MIGRATION.md` (a row for failed writes, and an open row for Bukko, which today turns retries off for conditional writes and guesses the effect from the status), `docs/migration/ravenuse-soko.md`, and `design.md`, `implementation.md` and `tests.md` of `odin/s3`.

## Not covered

- `Fair` is an assumption. A proxy that answers 403 after it passed the request on would make `None` wrong.
- The effect speaks about this call. It does not say what the object holds now: another writer may have changed it since.
- A rewrite that keeps the size and restores the modification time, or one through a memory map whose time is updated later, is not seen. The bytes sent still match the reported digest.
- `upload_file` keeps its own rules: it checks the size and not the modification time, and it regards a 5xx with a service code as a refusal. Rust checks no more than the size there. Whether it should refuse a file rewritten in place is a question for the owner, because it would make calls fail that succeed today.
