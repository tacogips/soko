# Every package model is replayed by `raven verify`

Batch 9 of the Soko completion plan.

## Problem

| Place | Today | Risk |
| --- | --- | --- |
| `odin/s3/multipart/replay` | decodes traces with `core:encoding/json`, so `raven verify` does not see it as a runner | Only `test:multipart` replays the upload controller; `raven verify odin/s3/multipart` is green without a replay |
| `odin/s3xml/parser.qnt` | replayed inside `odin test` with traces that the task makes itself | The same, and the replay reaches `machine_step` only, never the parser that feeds it |
| `odin/sigv4/replay` | replayed, but without a control and without a checked-in trace | A runner that compares nothing would pass |
| `parser.qnt`, `sigv4.qnt`, `upload.qnt` | simulated only | Rare states are not visited |
| the invariants of these models | no wrong rule is tried | A line that can never be false would not be noticed. `upload.qnt` has one: the number of workers never changes |

No wrong result of the shipped code is known.

## API

One change in shipped code, additive:

```odin
// odin/s3xml/parser.odin
parse_document :: proc(input: []u8, allocator: mem.Allocator, max_depth := MAX_DEPTH, max_nodes := MAX_NODES) -> (Document, Failure)
```

The limits are clamped to `0..MAX_DEPTH` and `0..MAX_NODES` and go to `machine_init`. `Parser.stack` has `MAX_DEPTH` places, so a larger depth must never reach the machine. Every present caller keeps today's limits. Ownership is unchanged: a failure owns nothing, a success is released by `document_destroy`.

`odin/s3` and `odin/sigv4` do not change. `s3.Error` and all exported names stay.

## Invariants

- V1: each model of a Soko package has a replay in `raven verify`, on the shipped transition code.
- V2: each line of `safe` in `parser.qnt` and `upload.qnt`, and each invariant of `sigv4.qnt`, is broken by a wrong run.
- V3: TLC finds no violation in the whole state space of each of the three models.
- V4: each runner has controls: a wrong executor, a changed expectation and a damaged trace are all refused.
- V5: for a document made from a trace, `parse_document` gives the failure, the verdict and the number of nodes that the model gives.

There is no new Lean theorem. The present ones (`odin/s3xml/proofs`, `odin/sigv4/proofs`, `odin/s3/multipart/Upload.lean`) are about numbers, text and part plans, not about these machines.

## Models

### `odin/s3xml/parser.qnt`

- New variable `cause`: `none`, `form` or `limit`. An element after the root is `form` even when a limit is reached too, as in `machine_step`.
- `safe` is `boundedCounts`, `phaseShape`, `verdictSound`, `causeSound` (a failure has a cause; `limit` only at a limit) and `absorbing` (both ends).
- 17 right runs and 12 wrong ones. `crossed_run` is a document that is complete but for the name of its closing tag: in the other mismatches the document is cut as well, so a parser that ignores the names would also answer `Malformed`.

| Action | Drives |
| --- | --- |
| `evDecl`, `evMisc`, `evWs`, `evData`, `evOpen`, `evClose`, `evInvalid`, `evEof` | one `machine_step`; and `parse_document` on the text of all events so far |
| `stutter` | `machine_step` with `.Misc` in a terminal phase; the document of a failed trace gets one more comment |

### `odin/s3/multipart/upload.qnt`

Transitions, configurations and the 21 runs stay as they are. `end_input_run`, `read_failed_run` and `bad_reader_run` are new, because no run reached `end_input`, `local_fail`, an unknown abort, or the causes `source_io` and `invalid`. `isSafe` is split into `identities`, `budgets`, `permission`, `ownership`, `evidence` and `outcome`. The line on the worker count goes, and so do parts that follow from another line. 35 wrong runs, each one wrong step (`bent`) after right ones. Every action drives one `s3.ctl_apply`; `init` drives `s3.ctl_init`.

### `odin/sigv4/model/sigv4.qnt`

Added are 9 wrong runs, one for each part of `inv_all`, and the right run `presignTokenTest`: no named run returned a presigned URL with a token. That the caller's head is never written is nearly trivial in the model, because no action assigns it. Say so there: the evidence is the runner, which compares the real head with a copy.

## Runners

All three use `quint-odin` and `q.run_cli`, so they decode strictly (unknown, missing and repeated fields are errors), print what `raven quint shrink` reads and fail on a leak. Exit 0, 1 for a difference or a trace that does not decode, 2 for usage, 3 for memory.

**`odin/s3xml/replay` (new, package main).** State: a `Machine` with the limits 2 and 3, and the document text.

- The machine half does what `itf_replay_test.odin` does today, and also compares `limit_hit` with `cause == "limit"`. Whether a closing tag matches is decided from the runner's own stack of names, never from the trace.
- The document half adds the text of each event: `<?xml version="1.0"?>`, `<!--c-->`, a space, `x`, `<Error>` or `<a>`, `<Error/>` or `<a/>`, `</Error>` or `</a>`, `<!DOCTYPE a>` for `invalid`, nothing for `eof`. After every state it calls `parse_document(text, allocator, 2, 3)` and compares:

| Phase of the model | Expected |
| --- | --- |
| `closed`, `accepted` | `None`, the verdict by `rootKind`, `len(nodes)` equal to `nodes` |
| `prolog`, `open` | `Malformed`: the document is cut |
| `failed` | `Limit` for `limit`, `Malformed` for `form` |

**`odin/s3/multipart/replay` (changed).** `main.odin` keeps `config_of`, `event_of`, `identities`, `independent_safe` and all comparisons. Decoding moves to `decode.odin` on `quint-odin`; `core:encoding/json` goes. `diverge` becomes `q.check_field`. The present tests stay with the same meaning; those that expect exit 2 for a damaged trace now expect the kind `Decode`, `Parse` or `Bad_Trace`, or `Action_Rejected` when `init` is missing or repeated or an event is not possible. State 0 must be `init` and no later state may be. `independent_safe` stays independent of `ctl_safe` and of the model.

A trace holds only events that the model allows, so it cannot show a guard that lets too much pass. After each state the runner therefore offers every event to a copy of the controller. A refused event must change nothing, and an accepted one must stay safe.

**`odin/sigv4/replay` (unchanged code, new test file).**

### `raven.json`

```json
"odin/s3/multipart/upload.qnt": [
  {"samples": 1000, "traces": 300, "steps": 20, "seed": 12345, "runs": "^(single|carry|reverse|cap|overflow|denied|changed|retry|exhausted|cancel|lost_create|lost_complete|abort_failed|commit_local|commit_local_single|idle_cancel_create|idle_cancel_single|idle_cancel_complete|cancel_retryable_complete|cancel_commit_wins|serial_probe|end_input|read_failed|bad_reader)_run$", "verify": ["--backend", "tlc"]},
  {"samples": 1, "steps": 20, "seed": 12345, "runs": "^wrong_[a-z_]+_run$"}
],
"odin/s3xml/parser.qnt": [
  {"samples": 1000, "traces": 300, "steps": 12, "seed": 12345, "runs": "^(nested|declared|error_child|depth|depth_empty|nodes|nodes_edge|mismatch|crossed|late_decl|text_before|text_after|second_root|stray_end|unclosed|nothing|invalid)_run$", "verify": ["--backend", "tlc"]},
  {"samples": 1, "steps": 12, "seed": 12345, "runs": "^wrong_[a-z_]+_run$"}
],
"odin/sigv4/model/sigv4.qnt": [
  {"invariant": "inv_all", "runs": "^(tokenIsolation|presignToken|expiry|postSignFailure)Test$", "verify": ["--backend", "tlc"]},
  {"invariant": "inv_all", "samples": 1, "steps": 10, "seed": 12345, "runs": "^wrong_[a-z_]+_run$"}
]
```

Under `replays`: `odin/s3/multipart/replay` with `upload.qnt`, `odin/s3xml/replay` with `parser.qnt`, `odin/sigv4/replay` with `sigv4.qnt`. A replay uses the first entry only, so no wrong run reaches a runner.

Check with `raven verify --list`: 24, 17 and 4 right runs; a `check`, a generated and a checked-in `replay` for each; the note "models were simulated only" is gone; the other parts are as before.

## Checked-in traces and tests

All right runs, as `traces/<run>.itf.json` beside each runner: 17, 24 and 4. Remove `#meta` values that hold a path. Each test file also replays every prefix of its traces. The three share `odin/tracecheck`, which replays a trace in memory, cut or with a changed value.

| Test | Expected |
| --- | --- |
| `s3xml`: 2 nested elements with depth 2; 3 with depth 2 | `None`; `Limit` |
| 3 elements with nodes 3; 4 with nodes 3 | `None`; `Limit` |
| 64 and 65 nested elements with `max_depth` 1000 | `None`; `Limit`, and no access outside `stack` |
| `<a/>` with depth 0, with nodes 0, with depth -1, with nodes -1 | `Limit` each |
| 64 and 65 nested elements without limits given | `None`; `Limit`, as today |
| second root when the node limit is reached | `Malformed`, not `Limit` |
| coverage of the `parser` traces | every event, both verdicts, both causes, and each limit met exactly and exceeded |
| coverage of the `upload` traces | every `Ctl_Op`, every cause, every effect and every abort value |
| complete documents with a wrong or crossed closing tag | `Malformed` |

In `itf_replay_test.odin` the test of generated traces and `XML_ITF_COUNT` go, because `raven verify` replays 300 of them; the embedded traces stay.

## Mutation controls

A wrong executor is a driver whose `apply_step` is wrapped in the test file; the runners get no switch for it. Inputs that a runner only repeats (`in_*` of signing) are put back after the wrong step, so that an observed field must catch it. Test the step and that the named field is among the differences.

| Runner | Wrong executor | Trace | Field |
| --- | --- | --- | --- |
| s3xml | both limits one higher in the machine | `depth_run` | phase |
| s3xml | `root_error` always false; forgotten only at the end | `declared_run` | rootKind; verdict |
| s3xml | every closing tag matches | `mismatch_run` | phase |
| s3xml | a declaration counts as a comment | `late_decl_run` | phase |
| s3xml | the document is parsed with the default limits | `depth_run` | document |
| s3xml | the document has `<Errors/>` | `declared_run` | document verdict |
| s3xml | the document loses its last element | `second_root_run` | document |
| multipart | idle flag of a cancel dropped | `idle_cancel_create_run` | phase |
| multipart | a lost create counts as rejected | `lost_create_run` | session |
| multipart | the other part is acknowledged | `reverse_run` | acked_set |
| multipart | a commit without its local result counts as success | `commit_local_run` | failed |
| multipart | `cfg.retries` is 0 | `retry_run` | phase |
| multipart | a failed abort counts as done | `abort_failed_run` | abort |
| signing | the token is not given to the signer | `tokenIsolationTest` | canon_token |
| signing | the second call keeps the token of the first | `tokenIsolationTest` | canon_token |
| signing | the old `Authorization` stays | `tokenIsolationTest` | canon_has_signature |
| signing | the caller's head is written | `tokenIsolationTest` | head_id |
| signing | the second call signs headers instead of a URL | `tokenIsolationTest` | result |
| signing | expiry 0 is taken as 900 | `expiryTest` | phase |
| signing | the failing allocation is left out and the call returns | `postSignFailureTest` | phase |

For each runner also: at least five changed expectations and five damaged traces (unknown action, missing, extra and repeated field, no `init`).

Once, in a scratch copy, change the shipped code and record in `implementation.md` which check caught each. One that nothing catches is reported as such.

- `machine.odin`: `>` instead of `>=` for each limit; `limit_hit` not set; root completion without the depth check; `first` never cleared.
- `parser.odin`: the end tag always matches; `Error` recognised at any depth; the clamp left out; the final `.Eof` step left out.
- `multipart_plan.odin`: `Begin_Complete` without `acked == issued`; without `verified`; `Part_Fail` without settling; `Create_Result` `Lost` without the unknown session; a second cause overwrites the first; no abort when the session is armed.
- `sign.odin`, `presign.odin`: prior `Authorization` kept in the signed head; token left out of the canonical request; token left out of the output; expiry not checked.

## Tasks and documents

- `test:s3xml`: without `quint run`; `odin test odin/s3xml` and `odin test odin/s3xml/replay`.
- `test:multipart`: only the native test of the runner; the plain shell is enough. `test:signing`: also `odin test odin/sigv4/replay`. All replay tests `-o:none -vet -vet-packages:main` with bad memory fatal. No task is removed.
- `verify:packages` and `ODIN-PACKAGES.md`: `odin/s3xml` with `--forbid` for `odin/s3`, `odin/sigv4`, `odin/publish`, `odin/objectfs` and the HTTP client.
- `ravenuse-soko.md`: the rows for signing, XML and multipart, and the paragraph that calls the JSON runner necessary. `ODIN-PACKAGES.md`: the three runners. `ODIN-MIGRATION.md`: one row, "Models of signing, XML and multipart upload". `design.md`, `implementation.md` and `tests.md` of the three packages: commands and counts that no longer hold.

## Not covered

- `upload.qnt` is about the controller. The reads, threads and requests around it in `multipart.odin` are covered by native and loopback tests, not by a replay.
- `parser.qnt` knows no namespaces, attributes, references or encodings, and the documents of the replay contain none. Native tests cover them.
- The signing model treats a signature as a number. Its value is compared with fixed vectors and an independent implementation in the native tests.
- TLC is complete for the small limits of the models, not for the shipped ones.
- The models of `vendor/odin-http-client` belong to that repository; `test:http` runs them.
