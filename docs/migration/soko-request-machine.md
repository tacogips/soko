# The S3 request machine is the real client

Batch 4 of the Soko completion plan.

## Problem

| Place | Today | Risk |
| --- | --- | --- |
| `odin/s3/machine.odin` with `odin/s3/replay` | the replay of `s3.qnt` drives a second state machine that `client.odin` never calls | A mistake in the real retry loop, gate or page walk passes every formal check |
| `signedMode` in `s3.qnt` | no action changes it | The invariant is true by construction |
| `classify_http` in `client.odin` | `Limit` is a local failure, whatever the status | A 503 with an error body over 1 MiB is not repeated. Rust repeats it |
| `run` and `attempt_once` | the same signing, limits and dispatch written twice | One can lose a check that the other has |
| `download_file`, `download_file_parallel` | an unusable HEAD answer always reports one attempt | Wrong after a repeated HEAD |
| `client.odin` | 1,422 lines | Over the 1,000 line rule |

## API

Nothing new is public in `odin/s3`. Exported names keep their signatures and meaning, no member of `s3.Error` changes, and requests on the wire stay the same.

Two results change:
- A complete head with status 408, 429 or 5xx, followed by `http.Error.Limit`, is now a `Status` failure: repeated while the budget allows, then `Unavailable` with that status (before: `Limit` at once). The effect of a write stays `Unknown`. The same holds for multipart parts and parallel parts, which share `classify_http`. Any other status over the cap stays `Limit` and is not repeated. Rust repeats those too; we do not, because the status is final.
- `Failure.attempts` and `retries` of an unusable HEAD answer in both downloads are the real numbers.

The names `M_*`, `m_init`, `m_step`, `m_safe` and `m_terminal` go. They had no caller outside tests, and Bukko does not use them.

## Parts

### `odin/s3/retry` (new, pure, core Raven fragment)

```odin
Kind   :: enum u8 {Transport, Status, Trust, Local}
Budget :: struct {left, used: u64}
transient_status :: proc(status: u32) -> bool   // 408, 429, 500 to 599
again   :: proc(kind: Kind, status: u32, transient_code, replayable: bool, left: u64) -> bool
wait_ms :: proc(used: u64) -> u64               // 50 * 2^min(used, 6)
next    :: proc(b: ^Budget, kind: Kind, status: u32, transient_code, replayable: bool) -> u64 // 0 ends the call
```

`status.odin` keeps its exported names on top of it: `Attempt_Failure :: retry.Kind`; `should_retry`, `retryable_status` and `backoff_ms` call the package (a negative index counts as 0, a status outside 0 to 999 as 0). New and private: `retry_next(b: ^Retry_Budget, kind, status, code, replayable) -> (wait: u64, repeat: bool)` converts the counters, calls `retry.next` and writes them back. `run` and `fetch_part` use `retry_next` instead of `should_retry`, `retry_take` and `backoff_ms`. The multipart controller keeps its own counters and calls the wrappers. `MAX_RETRY_SHIFT` and `BACKOFF_BASE_MS` stay; `#assert`s or a test tie them to the package.

### Files (moved code, same behaviour)

| File | Holds |
| --- | --- |
| `machine.odin` (new content) | the request machine: `Request_Spec`, `authorize`, `set_fail`, error details, `classify_http`, `build_fields`, `run`, `run_once`, `attempt_once`, the clock, sleep and transport hooks |
| `gate.odin` (new) | `Gate`, `gate_decide`, `sink_decision`, `as_pairs` |
| `client.odin` | configuration and public operations, under 1,000 lines |

Do the move first, alone, and run the package tests before any other edit.

One private procedure makes every exchange of the package: `send_once(c, s, now: ^i64) -> (resp: http.Response, hf: http.Failure, sent: bool, err: Error)`. In this order: capability of `s.op`, clock, `build_fields`, limits, `gate.reason = .None`, transport, release of the head. `sent` is false when it ended before the transport; `err` is then `Policy_Denied`, `Clock` or the signing error. `run` and `attempt_once` both call it. `s.max_response`, where set, caps the response as today.

`classify_http(hf, gate)` takes the whole failure: `Limit` with a transient `hf.status` gives `(.Unavailable, .Status)`.

`head_object` becomes a wrapper of a package-private `head_object_info(…, info: ^Run_Info)`; both downloads use the latter for the attempts and retries of an unusable answer.

No ownership changes. The response of `send_once` belongs to its caller, who destroys it with `http.response_destroy`; signed heads and fields are released before it returns, on every path.

## Invariants

- C1: nothing is sent without the capability, and every send carries a fresh, valid signature, or none in anonymous mode.
- C2: one request makes at most `retries + 1` exchanges, and repeat number i (from 0) waits `50 * 2^min(i, 6)` ms.
- C3: no byte reaches the stage or the caller before the head was accepted, and an error body never does.
- C4: 301, 304, 404, 412, trust and local failures are never repeated.
- C5: every end has a result or an error, never both; no stage is left, unless `cleanup_failed` says so.

### Lean: `odin/s3/retry/proofs`

`Retry.lean` is generated (`bin/raven ir extract-lean odin/s3/retry -o odin/s3/retry/proofs/Retry.lean`), so the theorems are about the shipped functions. `Bounded.lean` proves:

- `again_exact`: the policy as one condition (if and only if), for every kind, status, code, flag and budget.
- `final_statuses`: 412 and 300 to 399 end the call, whatever the service code and the budget.
- `wait_exact`: `wait_ms` never faults and equals the formula, for every `u64`.
- `next_stop`, `next_repeat`: a refusal changes nothing; a repeat costs exactly one unit.
- `waits_bounded`: for every list of failures, a loop that sends again only when `next` gives a wait repeats at most `left` times, with the wait of C2 at each place.

That the real loop has this shape is not proved; the replay checks it. The exchange bound in `odin/s3/proofs/Verified.lean` stays and its header says that it covers only the model.

### Quint: `odin/s3/specs/s3.qnt` (rewritten)

One trace is one call of `get_object_bytes`, `download_file` or `list_all`, with 0 to 2 retries, with or without the capability, signed or anonymous. State: request (`head`, `get`, `page`), its attempts, all sends, the wait, status, what was written into the stage, the stage, pages, tokens, error and result. The rules `again`, `sink` and `may` are parameters of `exchangeWith`, so that wrong rules can be tried. `safe` holds C1 to C5 and `whole_list` (success only after a page that is not truncated, no token twice, at most three pages).

| `exchange(how, tok, more, fault)` | What the runner does | Drives |
| --- | --- | --- |
| `clock` | the clock hook fails | `send_once` |
| `dial`, `trust` | `Connect` in `Dial`; `Tls_Validation` in `Handshake` | `classify_http`, `run` |
| `cut` | 200 with a good head, half the body, then `Truncated` in `Body` | gate, `run`, `prepare_sink` |
| `busy`, `big` | 503; 503 with `ERROR_BODY_CAP + 1` bytes | `error_details`; `classify_http` |
| `slow` | 400 with the code `SlowDown` | `error_details`, `retryable_code` |
| `gone`, `changed`, `moved`, `same` | 404, 412, 301, 304, each with an error body; the last three name `SlowDown` in it | `map_status`, `run` |
| `bad` | 200 with two `ETag` fields (bytes) or another `ETag` (file) | `gate_decide` |
| `ok` | the object; for a page one key and, if `more`, the token `t<tok>` (0: none) | success paths, `walk_accept` |
| `fault` | arms `Stage_Fault` before the transport returns: `unlink` is `deny_cleanup`, `rename` is `.Rename`, `both` is both | `stage_discard`, `stage_promote` |
| `refuse` | nothing; the client has no capability | `authorize` |
| `rest` | nothing | the call has ended |

### Replay: `odin/s3/replay` (rewritten in place)

Same form as `replay_effect`: strict decoding, exit 0, 1 or 2, mismatches in the form that `raven quint shrink` reads. `adapter.odin` decodes, `main.odin` makes the call, a new `server.odin` holds the hooks. The runner takes from the trace only the configuration and `last`; every other value it compares is observed.

- The transport calls the real `req.decide` on the real head and obeys the decision: `Reject` gives `Head_Rejected`, `Memory` and `File` are written up to `limit`, more gives `Limit`. The bytes it had to write into a file are compared with `wrote`.
- **Signature (C1):** the clock hook returns a new second for every call. For each captured request take the fields without `authorization`, `x-amz-date`, `x-amz-security-token` and `x-amz-content-sha256`, sign them with `sigv4.sign_request` at that second, and compare every field. In anonymous mode none of the four may be there. The same signer is used on both sides; the Python fixture of `test:storage` checks it independently.
- Before each exchange: the last row was `running`; the sleeps since the last exchange are exactly `wait` (none for 0); the directory has one empty stage if `stage` is `owned`, none otherwise; the `continuation-token` of a page is the last of `used`; method and target fit `request`.
- After the call: sends, error, `Failure.attempts`, `retries` and `status`, `cleanup_failed`, stages left (0, or 1 for `orphaned`), and the result: the bytes; the destination (it holds `old` before the call); or exactly one key per page, in order, with `pages`. For `Page_*` errors `attempts` and `status` are 0, as today; for `Policy_Denied` too. `retries` is `tries - 1`, but `tries` when a repeat ended at its cleanup (`done` with `wait` not 0).
- A trace may end while the model is `running`. The client then sends once more, and the transport answers `Tls_Validation`; expect that error, one send more and no stage. Without the capability expect `Policy_Denied` and no send.
- Files live in a private directory under `$TMPDIR` that is removed at the end. A page budget of three comes from `Config.max_pages`; the model has three tokens, so that a list can reach it without a cycle.

Checked-in traces: every right run of the model (21). `bytes_retry`, `file_orphan` and `list_cycle` keep their present file names; the others are called `<run>.itf.json`. The test counts over them that each kind of call ends at least once with success and once with an error, and that each `how`, each `fault` and each error of the model occurs.

`raven.json`, for `s3.qnt`: `{"samples": 1000, "traces": 300, "steps": 12, "seed": 12345, "runs": "^(bytes|file|list|denied)_([a-z]+_)?run$", "verify": ["--backend", "tlc"]}` and `{"samples": 1, "steps": 12, "seed": 12345, "runs": "^wrong_(repeats_412|any_head|endless|unchecked)_run$"}`. Check with `raven verify --list` that all 21 and all 4 runs are selected.

## Tests with expected values

In `odin/s3`, with 2 retries unless given. "Over" is an error body of `ERROR_BODY_CAP + 1` bytes.

| Test | Expected |
| --- | --- |
| get: 503 over, then 200 | success, 2 sends, one sleep of 50 ms |
| get: 503, 500, 408, 429 over, each three times | `Unavailable`, that status, 3 attempts, sleeps 50 and 100 |
| get: 403 over; 404 over | `Limit`, 1 attempt, status 403, 404 |
| get: 200 over the caller's limit | `Limit`, 1 attempt |
| put: 503 over, retries 0 | `Unavailable`, 1 attempt, effect `Unknown` |
| multipart part and parallel part: 503 over, then success | success; that part was sent twice |
| get: 403 with a valid error document of exactly `ERROR_BODY_CAP` bytes | `Access_Denied`, code from the document |
| get: 403, 500 with cut XML; with an empty body | 403: `Access_Denied`, `AccessDenied`, 1 attempt; 500: `Unavailable`, `UnknownError`, 3 attempts |
| get: 401 with `InvalidAccessKeyId`; without a body | `Access_Denied`, that code; `UnknownError`; 1 attempt |
| get with a range: 416 with `InvalidRange`; without a body | `Invalid_Range`, that code; `UnknownError`; 1 attempt |
| a `<Message>` and a `<Resource>` with the secret and the token; a `<Code>` with spaces | no field of `Failure` contains them; the code is the fallback |
| failing clock for all seven operations; on the second attempt | `Clock`, 1 attempt, no send; 2 attempts, 1 send |
| both downloads: HEAD 503, then 200 without `ETag` | `Invalid_Response`, 2 attempts, 1 retry, no stage |
| `send_once` after the capability was removed from the client | `Policy_Denied`; clock, signer and transport not called |
| allocation sweep over a get with one repeat | no leak, `Allocation` or success |
| `odin/s3/retry`: `again` for all kinds, statuses 0 to 999, flags and `left` 0, 1, max; `wait_ms` for 0 to 8 and max; `next` until it ends | the tables above, written independently in the test |
| the wrappers in `status.odin` against the package over the same inputs, and for negative and huge numbers | equal; never a fault |

First write the rows for the oversize 503 and for the repeated HEAD, and run them on the old code: they must fail there. Record that. The two `test_machine_*` tests in `core_test.odin` go with the machine they test; the replay and `safe` take over what they claimed.

## Mutation controls

`replay_test.odin` replays checked-in traces with a wrong executor and expects the named field:

| Wrong executor | Trace | Field |
| --- | --- | --- |
| 412 reaches the client as 503, so that it repeats | `bytes_changed_run` | sends |
| the transport ignores the gate and writes the body into the stage | `file_changed_run` | wrote |
| the signature is compared with that of the attempt before | `bytes_retry` | signature |
| the sleep hook records half the time | `list_whole_run` | wait |
| something writes a byte into each new stage | `file_saved_run` | stage |
| the client gets all capabilities | `denied_run` | sends |
| the failing removal is not armed | `file_orphan` | sends (the client goes on) |
| the same | `file_rename_run` | cleanup |
| the server gives the wrong next token | `list_whole_run` | token |

Once, in a scratch copy, change the shipped code: `again` allows 412; `next` does not charge the budget; the shift limit is 7; `gate_decide` accepts any 200; `gate_decide` sends error bodies to the file; `prepare_sink` keeps the old stage; `send_once` signs with the clock of the first attempt; `send_once` does not check the capability; the `Limit` rule is removed. Record in `implementation.md` which check caught each. The first three must also fail in Lean. The replay cannot see the shift limit, because the model has at most two repeats, nor the missing check in `send_once`, because the public operations check first; native tests see both.

## Tasks and documents

- `test:s3-replay` first runs `odin test odin/s3/retry`, then the replay tests, both `-o:none -vet`, bad memory fatal.
- `verify:packages` gets one line: `odin/s3/retry` with `--forbid` for `odin/sigv4`, `odin/s3xml`, `odin/publish`, `odin/objectfs` and the HTTP package.
- Bring up to date: `ODIN-PACKAGES.md` (`retry`, and the rewritten runner), `ODIN-MIGRATION.md` (a row for the request machine), `docs/migration/ravenuse-soko.md`, and `design.md`, `implementation.md` and `tests.md` of `odin/s3`. Remove statements that `machine.odin` is a pure mirror or that the replay does not reach the client.

## Not covered

- PUT and DELETE are replayed by `replay_effect`, uploads in parts by their own runner, and [parallel downloads](soko-parallel-download.md) by `replay_parallel`.
- The entry, byte and token budgets of the page walk and common prefixes are in [its own model](soko-page-walk.md).
- Synced publication is replayed by `odin/publish/replay`; here a rename fails or succeeds.
- The model has no failing allocation. Native tests sweep it over a get with one repeat.
- The transport is scripted. Real HTTP is covered by the loopback tasks.
