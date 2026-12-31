# odin/s3 implementation notes

[design.md](design.md) holds the invariants and [tests.md](tests.md) names the tests of each part.
`mise run test:storage` runs the native tests, `mise run verify:soko-s3` runs them again with real
TLS on loopback, and `mise exec -- bin/raven verify odin/s3` runs the proofs, the models and the replay of
generated traces. Real sockets and TLS are outside the replay. [review.md](review.md) is the dated
record of the first reviews.

## Request machine

Every exchange goes through `send_once` in `machine.odin`: capability, clock, signature,
limits, transport. `run` repeats requests, `attempt_once` and `run_once` make one attempt for
parallel parts and multipart uploads. `retry_next` in `status.odin` asks the proved package
`retry` and converts the counters. `classify_http` turns too large an error body with a 408,
429 or 5xx status into a failure of that status. Any other status with such a body stays
`Limit`. `head_object_info` gives both downloads the attempts of a HEAD whose answer they
refuse.

`replay` runs traces of `specs/s3.qnt` through the public operations. It replaced a runner for
a separate transition function that the client never called.

## Page walk

`walk_accept` looks for the token among those already used, passes sizes and flags to
`pages.accept` and writes the counters back. The token's length is charged only after the
walk owns its copy, so a failed copy leaves `token_bytes` and `seen` as they were.
`walk_response_cap` and `walk_can_request` are `pages.room` and `pages.may_ask`.

`replay_walk` runs each trace of `specs/walk.qnt` twice: step by step on `Walk`, and as one
call of `list_all` with a scripted transport. It compares the counters, the room before each
request, the whole URI, the error, and the objects and prefixes in their order.

## Parallel download

`Part_Group` in `part_group.odin` holds a `parts.State`, the workers and the repeats of a piece; the
pinned reader uses it too. `Download_Group` in `parallel.odin` has one as its first field and adds the
stage and the files of `resume`. Every change of the state is one call of
`parts.advance` under the group's lock: `claim_part`, `finish_part` and `give_up`. `give_up`
records its cause and sets the atomic `stop` only when `advance` says that this event stopped
the download. `part_chunk` checks a chunk against the place of the part in the object, and
`download_put` writes it at its place in the file; the two differ when a range is wanted.

`replay_parallel` runs each trace of `specs/parallel.qnt` twice: event by event on `parts`,
and as one call of `download_file_parallel`. The scripted transport holds every GET until the
trace answers it, and an event happens only when exactly the expected requests wait.

## Restarted download

`restart.odin` checks the options once and calls `download_file_round` or
`download_parallel_round` until a round succeeds or `rounds_next` refuses another one. With
`restarts` 0 the round gets the caller's `Failure` directly. Otherwise `Rounds.last` collects
each failure, so the decision does not depend on whether the caller passed one, and the last
failure is moved to the caller. `cleanup_failed` is read only after the round has returned,
because the round sets it in a `defer`.

`replay_restart` runs each trace of `specs/restart.qnt` as two real calls, with and without a
`Failure`. It reads the stage before every answer to a GET, so bytes of an earlier round are
seen even if the download would overwrite them.

## Resumed download

`resume_open` (`resume.odin`) takes the table and its lock, then the data file, and returns the
data file as a `Stage`. The table is never renamed and goes last, so its lock covers the whole
call, also the time between the close of the data file and the rename. A worker that has claimed
a part calls `reuse_part` first and sends `Finish` without a request if the entry agrees. During a
fetch each accepted chunk goes into the `Entry_Hash` of that attempt, and `record_part` writes the
entry before `Finish`. `run_parts` checks before the rename that both names still lead to the files
of this call. `resume_end` asks `partial.leave` which files stay. `download_parallel_limits` sets
`Failure.resumable`, because a later round may end before it takes the files of an earlier one.

`replay_resume` runs each trace of `specs/resume.qnt` in one directory with one real call for each
`call`. It checks every request against its own arithmetic, damages bytes or entries between the
calls, and compares results, failures, the destination and the files after each call.

## Streamed download

`get_request.odin` prepares the target, the headers and the checks of the gate for `get_object_bytes`
and `get_object_stream`. `Stream_Sink` (`stream.odin`) lives in the frame of the call; `Gate.stream`
points to it. After the shared checks of the head `gate_decide` calls `stream_accept`, which reads the
metadata and sets up a `delivery.State`. `stream_chunk` clears `Request_Spec.replayable` before it
calls `open`; `run` reads the same struct when the transport has returned, so nothing that ends the
answer leads to a repeat. A set `Gate.reason` ends all further pieces of that attempt, and
`stream_attempt` empties the sink before the next one. An empty object is told in `stream_end`.
`max_response` of the request is the limit of the stream, so the cap for answers in memory does not
count. The hooks see the `context.allocator` of the caller; the HTTP client puts its own there.

## Pinned reader

`read_plan` (`reader_plan.odin`) sorts the ranges that are not empty and gives them to `spans.add` one by
one. The place of a range is computed when it is added; it stays right because the first byte of a span
never changes. `reader_fetch` (`reader.odin`) takes one buffer for each span on the calling thread and runs
a `Part_Group` whose pieces are the spans. They differ in length, so `Finish` counts 1 for each, and
`parts.complete` is asked about a span of as many bytes as there are requests. A repeat begins at byte 0 of
the buffer. The buffers move into `Ranges`, to the caller or into the reader only after every join.
If one reader worker is enough and there is no cancellation callback, the calling thread does the work itself and passes the client signal to HTTP. The coordinator passes an owned group signal to threaded range requests and requests it after recording the first stop cause.

`replay_reader` runs each trace of `specs/reader.qnt` as the life of one reader. It has its own table of the
calls and refuses a trace that states other ranges or requests.

## Local cache

`get_object_cached` (`cache.odin`) reads the entry first, sends its ETag as `If-None-Match`, and asks
`partial.after_get` what follows. `get_bytes` is the body of `get_object_bytes`; for a cached call the gate
also notes whether a 304 is about another version than the one asked for. Then the call asks once more
without the condition. The `Failure` that the 304 left is cleared before a result is returned.

`cache_entry.odin` checks both lengths of a file against its size before it allocates anything, and reads the
body into the buffer that a hit returns. `entry_write` uses the stage of the downloads without `durable`. If
the stage cannot be removed because `cache_clear` took it, that is `Write_Failed`, not `Cleanup_Failed`.
`cache_clear` collects all names before it removes the first, because removing can hide names from `readdir`.

`replay_cache` runs each trace of `specs/cache.qnt` in one directory. A program that dies before the rename is
played by a rename and a removal that both fail, because this leaves the same files.

## Checksum headers

`stated_sha256.odin` writes and reads the Base64 text and reduces the headers of an answer to `Stated`, which
holds no string. The rules are `checksum/`. `put_finish` compares before it copies the ETag, so nothing has to
be released after a mismatch. `get_bytes` hashes the body only if a value for the whole object is stated. For
files `Stage_Checksum` belongs to one round: `head_object_info` fills `stated`, and `verify_download_stage`
hashes the stage once for it and for `expected_sha256`, and sets `seen`. The call reports `seen` only after the
file was published. `rounds_next` repeats a 412 only, so a mismatch ends the call.

`replay_checksum` runs each trace of `specs/checksum.qnt` as one real call. The hashes of its
objects are constants from Python, so a mistake in the client cannot hide in them.

## Create-only upload and progress

`upload_condition.odin` holds the rules: `refusal_of` reads a complete answer, `refused` makes it
a final `Rejected` whatever `classify` said, and `ctl_note_write` moves `Ctl.write` with
`effect.add`. `multipart.odin` adds the header to the PUT or the completion from one list,
`commit_headers`, so no attempt can go without it. The controller is in
[multipart/implementation.md](multipart/implementation.md).

`Meter` (`transfer_progress.odin`) holds the hook and the state of `progress`. The upload copies
its counts under the mutex, unlocks and reports, at every turn of its two waiting loops and after a
part that was sent inline. The parallel download does the same with `parts.State.received` in its
join loop. `download_parallel_limits` owns the meter, so a restart goes on with the same one.

`replay_create` runs each trace of `specs/create.qnt` as one call of `upload_reader`. Its store
decides from the method, the target and the headers that it receives, and takes from the trace only
the configuration and what happens to the answer.

## Upload of bytes

`upload_bytes.odin` holds the call and its flow. It gives `Upload_Input` with the source `Bytes`
to `upload_impl`, which every upload shares. A slot then borrows its piece of the caller's memory,
and `mp_destroy` frees slots only for the other sources. The flow sends a part first and hashes
the same piece for `Put_Result.sha256` while it is on its way, 1 MiB at a time, with a look at
`cancel` and `progress` between.

`report_acked` keeps the count that it read in `Mp.heard_acked`. `wait_done` compares it under the
mutex and does not sleep when a part was acknowledged meanwhile. Before, a part that ended during a
call of the hook was told only when the next one ended, unless a `cancel` hook woke the thread.

`replay_bytes` answers a request only when exactly those wait that the trace says and the hook
has heard exactly what it says. After a failed part it waits until the worker frees the URI of
that part, which happens after the client has recorded the failure.

## Request cancellation

`run` checks the effective signal before the next attempt and passes it in
`http.Limits` for every exchange. It records write evidence before reporting
a cut request. A signal requested during a retry wait prevents the reserved
repeat from counting as an attempt or a retry. With a client signal, wait
slices are at most 10 ms. Successful HTTP responses and definitive errors
that settled first keep their verdict. The file stage checks the signal
during whole-file digest and again before publication.

## Files

| File | Contents |
| --- | --- |
| `types.odin` | `Error` (typed, input-free `error_string`), `Config`, `Credentials`, `Auth_Mode`, `Capabilities`, `Object_Meta`, `Failure`. |
| `endpoint.odin` | `parse_endpoint` (invariant 1), `check_trust`, bucket/key validation (invariant 2), `build_target` (path vs virtual-host addressing, exact percent encoding, ListObjectsV2 query order; invariants 3 and 4). Uses `sigv4.encode_into` for escaping. |
| `meta.odin` | Strict read metadata (`parse_object_meta`), ETag, `parse_u64_dec`, the three HTTP date formats with calendar and weekday checks, tolerant `put_etag`, Bukko content-type default. |
| `status.odin` | `map_status`, `fallback_code`, the wrappers of `retry` (`should_retry`, `retryable_status`, `backoff_ms`, `retry_next`), `Retry_Budget`, `max_exchanges`. |
| `range.odin` | `resolve_range` (closed, open, suffix), `Range:` formatting, `parse_content_range`, `validate_range_head` (gate before any write), `validate_received`. |
| `page.odin` | `Walk`: keeps and compares the tokens, asks `pages` about each page; `budget_ok`. |
| `pages/` | The proved counters and decision of the page walk: page, entry, decoded-byte and token-byte budgets, missing token, cycle. |
| `part_group.odin` | The workers of the parallel download and of the pinned reader: claim, request, repeats, stop, join. |
| `reader.odin`, `reader_plan.odin` | The pinned reader: open, joined ranges, one range, kept tail; the plan of the requests. |
| `parallel.odin`, `parallel_plan.odin` | `download_file_parallel`: options, workers, part requests and writes, verification and publication. |
| `restart.odin` | `download_file` and the loop of both downloads over rounds. |
| `resume.odin`, `partial_id.odin` | The files, the lock and the hashes of a download that a later call goes on with; `download_discard`. |
| `cache.odin`, `cache_entry.odin` | The cache directory: open, clear, the cached GET; the name and the file of one entry. |
| `partial/` | The proved numbers and rules of such a download and of the cache directory. |
| `stated_sha256.odin`, `checksum/` | The SHA-256 that a server keeps with an object: its text, the headers of an answer; the proved rules. |
| `upload_condition.odin` | Create-only uploads: the header, the refusals and the effect of a write. |
| `multipart.odin`, `multipart_requests.odin` | Uploads in parts: the source, the slots and the workers; the requests and their answers. |
| `multipart_plan.odin`, `multipart_wire.odin` | The options, the plan and the pure controller; the text of requests and answers. |
| `upload_bytes.odin` | `upload_bytes`: an upload from the caller's memory. |
| `layout/` | The proved size and number of the parts of an upload. |
| `progress/`, `transfer_progress.odin` | The proved rule for reported counts, and the meter that calls the hook. |
| `parts/` | The proved partition and scheduler of a parallel download. An upload takes its parts from it too. |
| `client.odin` | `Client`, `client_init/destroy`, injectable `Hooks` (clock, sleep, transport), and the operations below. A transport hook that wraps the network calls `client_transport` (`machine.odin`), which keeps the configured certificate bundle. |
| `copy_object.odin` | `copy_object`: the encoded source, its condition and the result. |
| `delete_objects.odin`, `batch/` | `delete_objects`: the request, the comparison of the names and the report; the proved rules for one key and for the call. |
| `buckets.odin` | `create_bucket`, `delete_bucket`, `list_buckets`. The two writes share one request. |
| `presign.odin` | `presign_object`: the checks and the spelling of the host. `sigv4.presign_url` makes the URL. |
| `effect/`, `write_effect.odin` | The proved evidence rule for failed writes, and its translation from HTTP failures and answers. |
| `files.odin`, `sys_darwin.odin` | Upload snapshot with change detection, stage verification reads and Darwin file bindings. |
| `stage.odin` | Stage ownership and execution of the shared publication machine. |
| `machine.odin` | The request machine: `send_once`, `run`, `attempt_once`, classification and error details. |
| `gate.odin` | `Gate` and `gate_decide`: what may happen to a body, decided on the final head. |
| `retry/` | The proved retry and restart policy. |
| `proofs/Verified.lean`, `specs/` | Standalone proofs and the Quint models of the request machine, the write effect, the page walk, the parallel download, the restarted download, the resumed download, the create-only upload, the batch delete, the local cache, the checksum headers and the upload of bytes. |
| `core_test.odin`, `client_test.odin` | Pure-core tests and scripted-transport tests. |
| `allocation_test.odin` and the other `*_test.odin` | One file for each part; [tests.md](tests.md) says what they check. |
| `smoke/main.odin` | The smoke check that `test:storage` runs against `tests/signing/loopback.py`. |

## Operations

`head_bucket`, `head_object` (optional If-None-Match, 304 gives `Not_Modified`), `put_object_bytes`, `put_object_file`, `get_object_bytes` (optional range, If-Match, If-None-Match, pinned total, byte cap), `download_file` (HEAD, resolve range, stage, GET with If-Match and a closed range, validated flush/close/rename), `delete_object`, `copy_object` (optional ETag of the source), `delete_objects` (one line for each key), `list_page` (one decoded page, unchanged), `list_all` (bounded walk), `create_bucket`, `delete_bucket` and `list_buckets`. `presign_object` makes a URL and sends nothing. Every operation takes an optional `^Failure` carrying status, validated S3 code, first `x-amz-request-id`, attempt count and `cleanup_failed`.

The other calls have sections above: `download_file_parallel`, `download_discard`,
`get_object_stream`, the pinned reader, `get_object_cached` and `upload_bytes`.
[The slice design](../../docs/migration/port-soko-s3.md) describes per-client supplemental CA trust.
`upload_file` and `upload_reader` are in [multipart/implementation.md](multipart/implementation.md).

## Decisions worth reviewing

* **No silent downgrade.** `Auth_Mode.Signed` with missing credentials fails `client_init` (`Invalid_Credentials`). `Anonymous` is explicit and rejects supplied credentials. Plain HTTP needs `allow_plain_http` and a literal 127/8 or `::1`; `http` re-checks the peer. `client_init` dry-runs the real signer, so unsafe signing inputs fail before any I/O.
* **Capability and input checks come first.** Capability is checked before files are opened. Bucket, key, header and range validation run before signing or sending.
* **Fresh head per attempt.** Each attempt reads the injected clock, signs a new head and calls the transport. Retries never reuse a signature.
* **Retry** follows the design: transport faults, 408, 429, 5xx and the listed S3 codes. 304, 412, redirects, TLS validation, policy and local failures are never retried. A list response with HTTP 200 and a root Error is mapped to `Unavailable` or `Http_Error` and is not retried (conservative).
* **Failed sinks are discarded before replay** (`prepare_sink` replaces the stage for each attempt). Cleanup failure sets `Failure.cleanup_failed` and never replaces the original cause.
* **Pagination** counts every accepted page, including empty ones. Decoded-byte accounting uses `len(page.backing)`. `max-keys=1000`, and the empty prefix is omitted.
* **Error documents** are decoded only for non-HEAD responses. Codes and request ids are kept only when they are short printable tokens. Messages are never retained.
* **Headers of the caller** are checked before a file is opened, in both modes of authentication: the content type and the conditions of a PUT, and the condition of a GET. `build_fields` checks every header again.
* **Capabilities.** nil gives `ALL_CAPABILITIES`; an explicit empty set allows nothing. `Admin` is in neither.
* **Time limits.** Zero is the default of the HTTP client, except for `idle_timeout`, which is then the request limit. A negative value is `Invalid_Input`. The session token is overwritten before its memory is freed.
* **A lost code is not an error.** If there is no memory for the code or the request id of a failed answer, `error_details` leaves it out, and the status alone decides. A 503 or a 412 is then repeated or restarted as before. A code that would make another status temporary, such as `SlowDown` in a 400, is not seen, so that request is not repeated.

## Limits

* `sys_darwin.odin` declares a few libSystem bindings that `objectfs` also declares privately.
* A bucket name with dots in virtual-host style over TLS relies on the host name check of `http` against the final host.
* The proofs cover the pure packages and the models that [design.md](design.md) lists. The Quint models cover control flow with opaque digests. Neither covers parsing, TLS, memory or the file system; the native and loopback tests do.

## Allocation sweeps

`allocation_test.odin` fails every allocation of `build_target`, `build_service_target`,
`parse_object_meta` and `download_file` in turn. The first run found that `download_single` made
the buffer of the `Range` header also without a range and did not look at a failure. The result was
still right, because nothing used the buffer. Now it is made only for a range.

In a download, a failure that the call survives is always in `error_details`: four for a 503 that is
repeated, one for a 412 that begins a new round. The test states these numbers.

Each of these changes was made alone in a scratch copy, and the named test failed. An unchanged copy passed.

| Change | Failing test |
| --- | --- |
| `build_target` keeps the host after the copy of the path failed | `test_build_target_allocation_sweep`: a leak |
| `build_target` does not look at `path_b.err` | the same: a shortened path without an error |
| `build_target` gives `Limit` for a failed buffer | the same: the error |
| `build_service_target` keeps its strings after the URI failed | the same: a leak |
| `parse_object_meta` keeps the type after the copy of the ETag failed | `test_object_meta_allocation_sweep`: a leak |
| `clone_bytes` gives an empty string and `None` | the same: the error |
| the stage is not discarded when the call fails after the GET | `test_download_file_allocation_sweep`: two directory entries |
| the buffer of the `Range` header is always made | the same: one more harmless failure than stated |

## Durable downloads

Both download paths pass the requested durability setting to stage creation.
A retry gets a fresh stage with the same setting. Durable staging pins the
destination parent descriptor for creation, cleanup and rename. Publication
starts only after transfer validation and, for ranged workers, after all
workers join. The transfer reports the shared machine's outcome through
`result.durable` on success or `Failure.published` after a post-rename error.

## Effect of a failed write

`run` adds one reply to `Run_Info.effect` after every return of the transport
for each operation that writes, before it decides about a retry. One
`defer` copies the effect into `Failure` on every error return, including
clock, signing and allocation failures before a later attempt.
`fail_after_write` does the same when the result of an accepted PUT cannot be
built. An answer that the retry policy would repeat counts as unknown, also
when no retry is left. `run_once` and multipart uploads are not changed:
`Upload_Failure` keeps its own report.

`copy_object` and `delete_objects` set `Request_Spec.read_body`. `run` calls it for
every whole 2xx answer, and all replies of such a request go through
`effect.judge_body`, so a cut 200 is `Unclear`. The reader parses the document into
a struct of the caller and says `Done`, `Error` or `Nothing`; only `Error` with a
temporary code is repeated. For a batch `Done` means that the list was read.
`delete_objects` then judges each key from `Run_Info.before`, the effect of the
earlier attempts, and replaces what `run` said about the whole call. The lines of
the report are allocated before the request is sent.

`snapshot_file` probes for one byte past the first size and compares size and
modification time with a second `fstat`. A rewrite that keeps both is not
seen; the bytes sent still match the reported digest.
`Client.snapshot_fault` is a test hook and nil in normal use.
