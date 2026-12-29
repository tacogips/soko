# Copy an object, and delete many

Batch 12 of the Soko completion plan.

## Problem

`crates/soko-client` has `copy_object` and `delete_objects`; the Odin client has only the XML codecs for them. Rust returns the raw body of any 200, so its caller does not see

- an `<Error>` document inside a 200, which S3 sends when a copy fails after the head was sent,
- a key that a batch delete did not delete, or did not mention.

Our request machine has the same gap: every 2xx counts as accepted, also in `Failure.effect`.

## API

New files `odin/s3/copy_object.odin` and `odin/s3/delete_objects.odin`. Everything is additive. No member of `s3.Error` changes. `Operation` gets `Copy_Object` and `Delete_Objects` at its end; Bukko does not switch over it.

```odin
Copy_Options :: struct { source_if_match: Maybe(string) } // strong ETag in wire form, `"abc"`
Copy_Result  :: struct { has_etag: bool, etag: string /* owned, no quotes */, weak: bool, last_modified: string /* owned, as sent */ }
copy_object :: proc(c: ^Client, src_bucket, src_key, dst_bucket, dst_key: string, opts: Copy_Options = {}, fail: ^Failure = nil) -> (Copy_Result, Error)
copy_result_destroy :: proc(r: ^Copy_Result, allocator: mem.Allocator)

Key_Outcome :: enum u8 { Unclear, Deleted, Failed } // Unclear: not listed, or listed as both
Key_Result  :: struct { outcome: Key_Outcome, effect: Write_Effect, code: string /* borrowed from the report */ }
Delete_Report :: struct { keys: []Key_Result, deleted, failed, unclear, strangers: int, doc: s3xml.Delete_Objects_Result }
delete_objects :: proc(c: ^Client, bucket: string, keys: []string, fail: ^Failure = nil) -> (Delete_Report, Error)
delete_report_destroy :: proc(r: ^Delete_Report, allocator: mem.Allocator)
required_capabilities :: proc "contextless" (op: Operation) -> Capabilities
```

### `copy_object`

- Needs `Read` and `Write`. `required_capabilities` gives both, `authorize` and `send_once` check it. For all other operations it is the one of `capability_for`, which stays; it says `Write` for a copy and `Delete` for a batch.
- `PUT` on the destination without a body, signed `x-amz-copy-source: /<bucket>/<key>`, encoded by `sigv4.encode_into(.., true)` like a path, so a `?` in a key cannot become a version. With `source_if_match` also `x-amz-copy-source-if-match`; `*`, a weak or a malformed tag is `Invalid_Header`. Bucket, key and tag are checked before anything is sent.
- Success needs status 200 and a `CopyObjectResult`. An unreadable ETag in it gives `has_etag = false`, as for a PUT.
- A repeated copy after a lost answer copies again and may replace what another client wrote meanwhile, like a repeated PUT.

### `delete_objects`

- 1 to 1000 keys (`Invalid_Input` for none, `Limit` above), each valid (`Invalid_Key`). Needs `Delete`. The client never splits a request.
- `POST /<bucket>?delete=` with `Quiet` false, because a quiet server does not confirm a key. `content-md5` is the Base64 of the MD5 of the body (`core:crypto/legacy/md5`, only because the protocol asks for it) and is signed.
- `keys[i]` in the report belongs to `keys[i]` of the call. The report is there, and must be destroyed, whenever a whole `DeleteResult` was read, **also when `err` is not `None`**. Otherwise it is empty, and `Failure.effect` holds for every key.
- `None` is returned only when every key is `Deleted` and nothing else was named. Otherwise the first `Failed` key in the order of the call gives the error, by its code; without one it is `Invalid_Response`. `strangers` counts entries whose key was not asked for.
- `Failure.status` is 200 then, `code` that of the deciding key, or empty.
- A key given twice gets the same result twice. A missing key counts as deleted, as S3 defines it.
- The call does not repeat a request for single keys that failed; the caller may.

### Errors and effects

`code_error(code) -> Error`, for an error document in a 200 and for a key:

| Code | Error |
| --- | --- |
| `AccessDenied` | `Access_Denied` |
| `NoSuchKey`; `NoSuchBucket` | `Not_Found_Object`; `Not_Found_Bucket` |
| `PreconditionFailed` | `Precondition_Failed` |
| what `retryable_code` accepts | `Unavailable` |
| others, or no safe code | `Http_Error` |

A 404 for a batch is about the bucket, so `is_bucket_level` includes `Delete_Objects`.

Effect of a key: `effect.add(before, reply)`, where `before` is the effect of the earlier attempts and the reply is `Accepted` for `Deleted`, `Refused` for `Failed` with a final code, `Unclear` for a temporary code and for `Unclear`. `Failure.effect` is the highest of the keys (`None < Unknown < Committed`). If the answer names one key with several errors, the code of the first is shown, and one temporary code among them is enough for `Unclear`.

## Parts

### `odin/s3/effect` (extended, drafted)

`Said {Nothing, Done, Error}` and `judge_body(sent, status, complete, transient, said) -> Reply`: like `judge`, but a 2xx counts only when it was read to its end and its body says `Done`. An error document is `Refused`, or `Unclear` when its code is temporary. `judge` and `add` do not change.

### `odin/s3/batch` (new, pure, core Raven fragment, drafted)

`hear(Verdict, Entry) -> Verdict` collects what the entries say about one key. `join(Whole, Verdict) -> Whole` collects the keys. Neither sees a name; `delete_objects.odin` compares the names in two plain loops over keys and entries. An unexpected entry is found by a third loop. The answer is limited by `min(max_resp, s3xml.MAX_BYTES)` and the 65,536 nodes of the parser.

### Request machine (`machine.odin`)

`Request_Spec` gets `read_body: proc(user: rawptr, r: ^http.Response) -> Body_Answer` and `body_user: rawptr`; nil means as today. `Body_Answer` holds `said: effect.Said`, `err: Error`, and the validated code and request id of the document, each in a `[128]u8`. With it, `run` does this for a 2xx:

| `said` | Next |
| --- | --- |
| `Done` | success; the response goes to the caller as today |
| `Error` | `retry_next(.Status, status, code)`; repeated for a temporary code, else `err` with the code |
| `Nothing` | `err` (`Invalid_Response`, `Allocation` or `Limit`), never repeated |

All replies of such a request go through `judge_body`, also those of a failed exchange (`said = Nothing`, `complete = false`): a 200 that was cut is `Unclear`, not `Accepted`. `Run_Info.before` keeps the effect of the attempts before the last. `is_write` includes both operations.

Every response and every parsed document of a failed attempt is released before the next one. `delete_objects` allocates `keys` before it sends; an allocation failure while the answer is read is `Allocation` with effect `Unknown`. If only the ETag of a finished copy cannot be kept, `fail_after_write` reports `Committed`.

## Invariants

- D1: a report has one line for each requested key, in the order of the call.
- D2: `Deleted`, or success of the call, is never reported while a key failed or was not confirmed.
- D3: a copy sends nothing without both capabilities, and a 200 with an error, a cut or an unreadable body is never a success.
- D4: `None` as effect, for a key or a call, means that the server did nothing, if it does what it says.

### Lean (drafted; compiles with warnings as errors, no `sorry`)

- `odin/s3/effect/proofs/Body.lean` about the extraction: `body_accepted_exact` (D3), `body_refused_exact`, `body_not_sent_exact`. `Honest.lean` stays, and its theorems about `add` carry D4.
- `odin/s3/batch/proofs/Answers.lean`: `verdict` and `report` are the loops written in Lean, over the extracted `hear` and `join`. `report_keys` (D1), `deleted_exact`, `failed_exact`, `unanswered_exact`, `same_entries` (order and repetition do not count), `stranger`, `done_exact` and `whole_failed` (D2). The loops themselves are tied to the code by the exhaustive test below, and the file says so.

### Quint 1: `odin/s3/specs/effect.qnt` (extended, drafted), runner `odin/s3/replay_effect`

A new kind `copy`. A lost, cut, `late` or `garbled` copy may have been done or not (`does`). The seven checked-in traces stay as they are.

| Action | The runner's transport | Drives |
| --- | --- | --- |
| `exchange("late", does)` | works or not, then 200 with `<Error><Code>InternalError` | the repeat after a 200 |
| `exchange("inside")` | does nothing, 200 with `AccessDenied` | `read_body`, `judge_body` |
| `exchange("garbled", does)` | 200 with `<Other/>` | no repeat, `Unknown` |
| `exchange("answer" / "cut")` | 200 with a `CopyObjectResult`, whole or cut | `copy_object` |

The runner's server demands the copy source and an empty body, and stores its bytes. TLC visits all 3,835 states. New runs: `copy`, `copy_inside`, `copy_late`, `copy_garbled`; wrong: `status_is_enough`, `late_is_refused`.

### Quint 2: `odin/s3/specs/batch.qnt` (new, drafted), runner `odin/s3/replay_batch` (new)

Two keys and one call. `did` follows the server; the client's rules are written on their own. TLC visits all 7,836 states in 6 s. 12 right and 4 wrong runs pass.

| Action | The runner's transport | Drives |
| --- | --- | --- |
| `exchange("answer", does, say, stranger)` | builds the `DeleteResult` from `say` | `hear`, `join`, effects, errors |
| `lost`, `cut`, `busy`, `late`, `garbled` with `does` | deletes those keys, then fails as named | repeat, `before` |
| `dial`, `deny`, `inside` | does nothing | `run`, `judge_body` |

`safe`: `deleted_is_true`, `success_is_true` (D2), `both_or_none` (D1), `none_is_true`, `committed_is_true` (D4), `bounded`.

The runner has the form of `replay_effect`: strict decoding, exit 0, 1 or 2, one trace is one real call. Its server reads the keys from the body that the client sent and checks method, URI and `content-md5`. `say`: `deleted` is a `Deleted`; `denied` and `failed` are an `Error` with `AccessDenied` or `InternalError`; `silent` is no entry; `both` is one of each; a stranger is a `Deleted` for the key `other`. Entries come in the order b, a. Compare after each request the objects, `did` and the count; after the call `err`, status, attempts, `Failure.effect`, and each line of the report. If the trace ends while the call runs, the next request ends with `Tls_Validation` in `Handshake`, as in `replay_effect`. The 12 right runs are checked in.

`raven.json`: for `batch.qnt` `{"samples": 1000, "traces": 300, "steps": 5, "seed": 12345, "runs": "^(all|some|temporary|silent|both|stranger|lost|late|inside|garbled|denied|spent)_run$", "verify": ["--backend", "tlc"]}` and `{"samples": 1, "steps": 5, "seed": 12345, "runs": "^wrong_[a-z_]+_run$"}`, and the replay entry. Add the new names to both entries of `effect.qnt`. Check with `raven verify --list`.

## Tests with expected values

New files `odin/s3/copy_object_test.odin`, `odin/s3/delete_objects_test.odin`. `retries` is 1 unless given.

| Test | Expected |
| --- | --- |
| the copy request, key `a b/猫?versionId=1`, path style and virtual host | source `/src-bucket/a%20b/%E7%8C%AB%3FversionId%3D1`, one `PUT`, no body, both headers in `SignedHeaders` |
| all 16 capability sets, both operations | a copy is sent only with `Read` and `Write`, a batch only with `Delete`; else `Policy_Denied`, 0 requests |
| a right taken away in the sleep before a repeat | `Policy_Denied`, 1 request, effect of the first |
| `source_if_match` `*`, `W/"a"`, `a`; a bad source key | `Invalid_Header`; `Invalid_Key`; 0 requests |
| 200 with `AccessDenied`; with `InternalError` twice; with `InternalError`, then a result | `Access_Denied`, `None`, 1 request; `Unavailable`, `Unknown`, 2; success, 2 |
| 200 empty, with `<Other/>`, cut, above the limit; 204 | `Invalid_Response`; same; `Unavailable` after 2; `Limit`; `Invalid_Response`; effect `Unknown` in all |
| 412; 404 with `NoSuchKey`; with `NoSuchBucket` | `Precondition_Failed`; `Not_Found_Object`; `Not_Found_Bucket`; effect `None` |
| batch body for `a`; for `a&b`, `猫/\rx` | 66 bytes, MD5 as printed in `batch.md`; as printed there |
| 0, 1, 1000, 1001 keys; an empty and a 1025 byte key | `Invalid_Input`; sent; sent; `Limit`; `Invalid_Key` twice |
| every answer of up to 4 entries over `a`, `b`, `c` for the calls (a), (a, b), (a, a), (b, a) | the report, counts and error of a table written on its own: is it named as deleted, is it named with an error |
| each code of the table, alone and with a second failed key before it | the error of the first failed key |
| an unsafe code (`a b`, 200 bytes) | `code` empty, `Http_Error` |
| lost, then all denied; lost, then all deleted | each key `Unknown`; success |
| `judge_body` for statuses 0 to 999 and every flag; `hear`, `join` on every cell | tables written on their own |
| allocation sweep of a copy and of a batch with 3 keys, each also with a repeat | no leak, no bad free; `Allocation`, never success |
| `put_object_bytes`, `delete_object`: their tests of today | unchanged |

**Real HTTP**: new `tests/batch/main.odin` and `tests/signing/batch.py` on `loopback.py`: every signature and the MD5 (`hashlib`) are checked, and the store is a dict. Cases: copy between two buckets; copy with the wrong tag (412); a copy done and answered with `InternalError` in a 200, then a result; a copy whose answer is lost with `retries` 0; a batch of 1000 keys with escapes; a batch with one denied key; a batch that leaves one key out; a batch whose first answer is lost. Check the objects and the exact list of requests.

## Mutation controls

`replay_batch/replay_test.odin`, each caught by the named comparison: the answer drops the entry of `b` (`all_run`, err); `failed` is sent as `AccessDenied` (`temporary_run`, err); a lost answer is reported as a refused connection (`lost_run`, effect); one retry less (`late_run`, attempts); the server deletes what the trace says was not deleted (`some_run`, objects). `replay_effect` gets: `late` without its document (`copy_run`), and `inside` with a temporary code (`copy_inside_run`).

Once, in a scratch copy, change the shipped code and record what caught it: `read_body` ignored; a cut 200 judged by `judge`; `before` replaced by `None`; only `Write` checked for a copy; the check in `send_once` left out; a silent key taken as deleted; `strangers` ignored; the last failed key decides; MD5 of the hex text; source not encoded; each arm of `hear`, `join` and `judge_body` (renew the extraction: a theorem must fail). A control that can loop runs with a time limit that kills the program.

## Tasks and documents

- New task `test:batch`, in `depends` of `test`, with `build:port-raven` and `build:tls`: the tests of `odin/s3/batch` and `odin/s3/replay_batch`, and the loopback check, with the flags of `test:writes`. `verify:packages` gets a line for `odin/s3/batch` like that of `odin/s3/effect`.
- The new tests run once under the address sanitizer. No thread or lock changes.
- Bring up to date: `README.md`, `ODIN-PACKAGES.md`, `ODIN-MIGRATION.md` (a row for copy and batch delete), `docs/migration/ravenuse-soko.md`, and `design.md`, `implementation.md`, `tests.md` in `odin/s3`.

## Not covered

- Copying in parts, which S3 needs above 5 GB; new metadata, a chosen version, and a condition on the destination. The Rust client has none of them.
- A server that says that it deleted or copied and did not. No client can see that.
- A long copy must end within `request_timeout`; otherwise it is repeated and may end with `Unknown`. Raise the limit for large objects.
- Two keys that differ only in characters which XML changes when a server does not escape them, such as a carriage return: the key is then `Unclear`, never `Deleted` by mistake.
