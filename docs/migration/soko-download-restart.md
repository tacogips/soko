# Downloads that begin again when the object changes

Batch 7 of the Soko completion plan. Status: implemented.

## Problem

`download_file` and `download_file_parallel` pin the ETag of one HEAD. If the object is replaced before the last byte has arrived, the call ends with `Precondition_Failed` and the old file stays. That is safe, but the caller must start again itself. The Rust client does it (`retry_on_etag_change`, on by default, `max_retries` 3). No wrong result of the present code is known.

## API

Additive only. Zero means the behaviour of today.

```odin
MAX_DOWNLOAD_RESTARTS :: 100
Download_Options.restarts:  int // new last field; new rounds allowed after the object changed
Parallel_Options.restarts:  int // the same
Download_Result.restarts:   int // rounds that followed the first one
Parallel_Result.restarts:   int
Failure.restarts:           int // downloads only
```

- Below 0 or above `MAX_DOWNLOAD_RESTARTS` is `Invalid_Input`, before the HEAD.
- A round is what one call does today: HEAD (with `if_none_match`), range, limits, a new stage, GETs with `If-Match`, checks, rename. Nothing is carried from one round to the next except the budget. So the length, the resolved range, `max_bytes`, the number of parts and even the choice between parts and one GET are decided again from the new HEAD.
- A new round begins only if all of this holds: the round failed with `Precondition_Failed`; the failure belongs to a GET (`Failure.operation == .Get_Object`), not to the HEAD; its stage was removed (`cleanup_failed` is false); a restart is left.
- Everything else ends the call at once: 404, 416, a wrong digest, exhausted repeats, cancel, any local error, any error of a later HEAD. A later HEAD may answer 304: then the object is again the one the caller has, and the call ends with `Not_Modified`.
- `Failure` describes the last round only, and `restarts` counts the rounds before it. On success the caller's `Failure` stays untouched, as today.
- Each round has the full budget of `retries` for each request. There is no wait between rounds, as in Rust.
- `cancel` is asked at the start of each round, as at the start of a call.

**Differences from Rust.** Off by default. Rust also restarts the whole download after a cut body or a malformed range answer; here the single request is repeated within `retries`, and a malformed answer is final.

### Policy: `odin/s3/retry`

```odin
// charges one new round and allows it
restart :: proc(b: ^Budget, changed: bool, clean: bool) -> bool
```

It belongs here because it is the same budget and the same question. No new package.

### Loop: `odin/s3/restart.odin` (new)

- `download_file` moves here as the loop; its present body stays in `client.odin` as the private `download_file_round`. `download_file_parallel` keeps its place. The body of `download_parallel_limits` becomes the private `download_parallel_round`, and `download_parallel_limits` (which the tests call) becomes the loop.
- Options are checked once before the loop. The order of today's checks stays: capability, then input.
- With `restarts` 0 the round gets the caller's `fail` directly: the same allocations and the same failure as today.
- Otherwise a local `Failure` collects each round. The decision must not depend on whether the caller passed `fail`. It is destroyed before the next round and on success. On failure the caller's old `Failure` is destroyed and the local one is moved into it, or destroyed if the caller passed nil. One owner on every path.
- The metadata of a failed round is released by the round. In the parallel case every worker is joined before the round returns, so no thread of an old round can touch a new stage.

## Invariants

- R1: the published file consists of the bytes of one single ETag, and is the whole wanted span of that version.
- R2: at most `restarts + 1` rounds, one HEAD for each; each new round follows a change.
- R3: a failure leaves the old destination, and no stage unless `cleanup_failed` says so.
- R4: with `restarts` 0 nothing on the wire and no reported value differs from before.

### Lean: `odin/s3/retry/proofs`

Extract `Retry.lean` again. `Bounded.lean` keeps its theorems and gets, about the extracted `restart`:

- `restart_exact`: true exactly for changed, clean and `left ≠ 0`; then one unit moves from `left` to `used`; otherwise nothing changes.
- `rounds_bounded`: for every list of round ends, at most `left` rounds follow the first, `used` counts them, no unit is lost, and each follows a round that ended changed and clean (R2).
- `rounds_reach`: if every round ends with a change, the whole budget is used.

Not covered by Lean: that `restart.odin` recognises a change, and that a round starts fresh. Replay and tests look at these.

### Quint: `odin/s3/specs/restart.qnt` (new)

One trace is one call of `download_file` or `download_file_parallel` (one worker) while others replace the object. Three versions of 5, 2 and 3 units make the calls change their shape: three parts, one GET, two parts, or no satisfiable range. `safe` is `one_version` (R1), `bounded` (R2) and `honest` (R3).

| Action | Drives |
| --- | --- |
| `change(v)` | the scripted server now holds version v; it may return to an old one |
| `pin` | HEAD: the start of a round, `resolve_range`, `use_parts` |
| `answer("ok")` | the piece is written; the last one publishes through `stage_promote` |
| `answer("cut")` | one unit, then a lost connection: the repeat, or the final `Unavailable` |
| `answer("changed")`, `answer("other")` | 412; a success with another tag: `restart`, then a new round or `Precondition_Failed` |
| `answer("missing")` | 404: final, whatever is left |
| `rest` | nothing; the call has ended |

In a jammed configuration the removal of a stage fails (`Stage_Fault.deny_cleanup`). Several workers are the subject of `parallel.qnt`, waits and signatures that of `s3.qnt`.

## Replay: `odin/s3/replay_restart` (new, package main, `quint-odin`)

Same form as `replay_parallel`: strict decoding, exit 0, 1 or 2, a mismatch in the form that `raven quint shrink` reads. The trace supplies the configuration and `last`; everything else is compared.

- One unit is 65,536 bytes; `part_size` 2 units, `parallel_above` 1, one worker, `retries` 1. A `first` above 0 is the range `Open first`. Byte i of version v is computed from v and i, with no period that divides a unit; the tags are `"v0"` to `"v2"`.
- The transport first takes every `change` that comes next in the trace, then the event must fit the request: `pin` a HEAD, `answer` a GET. Compare method, URI, `If-Match` with the tag of `pinned`, and the text of `Range` (absent for a whole object by one GET) with the runner's own numbers.
- `other` is the right head for the pinned version except for its tag. No byte follows it.
- Before each answer the destination still holds the old bytes. `on_stage` counts the stages: each round has a new, empty one, and so has each repeat of a single GET. The runner also reads the stage before each answer.
- After the call compare the error, `part_number`, `cleanup_failed`, `Failure.restarts` or the result's `restarts` with `used`, the number of HEADs with `heads`, the file with `dest`, `meta.length`, `meta.etag`, `downloaded` and `parts`, and that the directory holds one file, or two when `dirty`.
- Run each trace twice, with a `Failure` and with nil: both must send the same requests, return the same error and leave the same file.
- If the trace ends while the call runs, the next request ends with `Tls_Validation`, which is never repeated, and that error is expected.
- The worker thread and the calling thread use the server one after the other; create and join order them. The thread sanitizer checks this.

Checked-in traces: the 12 right runs, as `<run>.itf.json`. The test checks that they cover both calls, every kind of answer, a success after 0, 1 and 2 restarts, a spent budget, a jammed stage and a round of another shape. Every prefix of a right trace agrees too.

`raven.json`, for `restart.qnt`: `{"samples": 1000, "traces": 300, "steps": 16, "seed": 12345, "runs": "^(calm|off|file|shapes|range|no_range|back|spent|missing|lost|jammed|jammed_cut)_run$", "verify": ["--backend", "tlc"]}` and `{"samples": 1, "steps": 16, "seed": 12345, "runs": "^wrong_(kept|free|every|blind)_run$"}`; under `replays`, `odin/s3/replay_restart` with `restart.qnt`. Check with `raven verify --list` that 12 and 4 runs are selected.

## Tests with expected values

New file `odin/s3/restart_test.odin`; the present tests stay as they are. All but the first two must fail while the field exists but is ignored.

| Test | Expected |
| --- | --- |
| `retry`: `restart` for both flags and `left` 0, 1, max | a table written on its own; a refusal changes nothing |
| `restarts` 0, 412 in the GET, both calls | one HEAD, `Precondition_Failed`, `Failure.restarts` 0 |
| `restarts` -1 and 101; 100 | `Invalid_Input` without a request; accepted |
| 10 bytes "v1", replaced by 6 bytes "v2" after the first part (part 4, above 4) | 6 bytes, `meta.etag` v2, `parts` 2, `restarts` 1, two HEADs |
| the new version has 3 bytes; has 0 bytes | one GET, `parts` 0; an empty file |
| `Suffix 4` of 10, then of 6 bytes | bytes 2 to 5 of v2 |
| `max_bytes` 8: 7 bytes, then 9 | `Limit` after the second HEAD, `restarts` 1, old file |
| `expected_sha256` of v2, then of v1 | `verified`; `Invalid_Response` with `digest_mismatch`, no third round |
| the second HEAD: 304 with `if_none_match`; 404; 412 | `Not_Modified`; `Not_Found_Object`; `Precondition_Failed` with operation `Head_Object` and `restarts` 1, no third round |
| cancel asked first at the start of round 2 | `cancelled`, `restarts` 1, one HEAD, old file |
| 4 workers, 412 for part 2 while three wait | every worker of round 1 has returned before the second HEAD arrives |
| `durable`, changed once | `durable` true; the syncs of one publication |
| a close or rename fault after a restart | `File_Io`, no further round |
| `fail` that already holds a failure, and nil | replaced once without a leak; the same requests |
| allocation sweep over a call with one restart, both calls | `Allocation` and the old file, or success; no leak |

**Real HTTP:** extend `tests/parallel/main.odin` and `tests/signing/parallel.py` (threaded, signed requests; the present objects and counts stay):

- `moving`: replaced by a shorter object after the first part of round 1 was served; 4 workers, `restarts` 2, the digest of the new object: success, `restarts` 1, two HEADs, the new bytes.
- `moving-file`: the same through `download_file`, replaced between HEAD and GET: two HEADs, two GETs.
- `restless`: replaced after every HEAD; `restarts` 2: three HEADs, `Precondition_Failed`, `restarts` 2, old file.

No stage is left in any case.

## Mutation controls

`replay_test.odin` runs checked-in traces with a wrong executor and expects the named field:

| Wrong executor | Trace | Field |
| --- | --- | --- |
| `on_stage` fills the stage of a later round with the whole file of the first version | `file_run`, `shapes_run` | stage |
| the same, and the runner does not look into the stage | `file_run`; `shapes_run` | dest; error |
| the call gets one restart less; one more | `shapes_run`; `spent_run` | error; request |
| the server answers a changed object with its new bytes under the old tag | `range_run` | events: the changed piece was the last one, so the call ends with success |
| `deny_cleanup` is not set | `jammed_run` | request |

Changed expectations (one more HEAD, another part, another unit in `dest`, `used`, `dirty`) and damaged traces must be caught or refused, as in `replay_parallel`.

Once, in a scratch copy, change the shipped code and record in `implementation.md` which check caught each: `restart` without `changed`, without `clean`, without the budget, without the charge; the operation not looked at; `cleanup_failed` read from the caller's `fail`; the budget reset in each round; the metadata, range or part count of round 1 kept; the local failure not moved to the caller; `restarts` not reported. A change that no check catches because another guard covers it is written down as such.

## Tasks and documents

- New task `test:restart`, in the dependencies of `test`: `odin test odin/s3/replay_restart` with `-o:none -vet -vet-packages:main` and bad memory fatal. The policy table runs in `test:s3-replay`, the native tests in `test:storage`, the loopback cases in `test:parallel`.
- The new native tests and the replay run once under the thread sanitizer and once under the address sanitizer.
- Bring up to date: `ODIN-PACKAGES.md` (`retry`, `replay_restart`), `ODIN-MIGRATION.md` (a row), `docs/migration/ravenuse-soko.md`, `docs/migration/port-soko-s3.md` ("here a change ends the transfer"), `docs/migration/soko-parallel-download.md` (its last section), `README.md` (parallel downloads and `download_file`), and `design.md`, `implementation.md`, `tests.md` of `odin/s3`.

## Not covered

- Only a 412 or another ETag counts as a change. A server that ignores `If-Match` and answers a single ranged GET with another total gives `Invalid_Response`; one that has become too short may give 416. Both are safe and final.
- A server that gives two contents the same strong ETag is not noticed, except by `expected_sha256`.
- An object that is replaced faster than it can be fetched uses up the budget. A big download may then transfer `restarts + 1` times its size.
- A later call can go on with the parts of a parallel download only with [`resume`](soko-resume-download.md). `download_file` cannot.
- The model has one worker and no failing write or allocation; the tests above cover those only at the places they name.
