# odin/s3 tests

`mise run test:storage` runs all native tests of this package, and the sections below name the tasks
of the other parts. `mise run test:s3-replay` runs the native tests of `retry` and the replay tests.
Real sockets and TLS are outside the replay drivers. No test uses a real S3 service.

## Request machine

- `retry/retry_test.odin`: the policy for every kind, statuses 0 to 999, both flags and three budgets, the wait table, and a budget spent to its end.
- `replay/replay_test.odin`: 21 checked-in traces of `specs/s3.qnt`, each one real call; every prefix of them; nine wrong executors that must be caught in a named field; wrong expected values; damaged traces.
- `request_test.odin`: error bodies over the cap, exactly at the cap, cut and empty, 401 and 416 with and without a code, server text that must not reach `Failure`, a clock that fails on the first or second attempt of twelve operations, the attempts of a refused HEAD in both downloads, a capability lost between two attempts, an allocation sweep over a get with one repeat, and the wrappers of `retry` for negative and huge numbers.
- `test_part_retries_an_oversize_503` and the `Busy_Over_Once` case of `test_parallel_download_retry_and_rollback`: the same answer for a multipart part and a parallel part.

## Page walk

`mise run test:pages` runs the first two:

- `pages/pages_test.odin`: `accept` for every small input against a table with sums in `i128`, and `fits`, `room` and `accept` at both ends of `u64`.
- `replay_walk/replay_test.odin`: 14 checked-in traces of `specs/walk.qnt`, each replayed on `Walk` and on `list_all`; every prefix of them; each limit met exactly and exceeded; seven wrong executors that must be caught in a named field; wrong expected values; damaged traces.
- `page_test.odin`: `Walk` with the largest limits, a negative count and a failed copy or append of a token; a listing of three pages with common prefixes and all filters, its entry budget, a last page that is gone and an allocation sweep; repeated fields in mixed case for HEAD, GET and ranges; range bodies that are too short or too long; a virtual host of 253 and 254 bytes.

Pages of 3/3/1 objects under a prefix and eight objects without one are in `tests/storage/parity_test.odin`, `A->B->A` in `test_list_nonadjacent_token_cycle_cleanup`, and the budgets of one page in `core_test.odin`.

## Supplemental trust and parallel downloads

`mise run --jobs 2 verify:soko-s3` runs the native tests of this package and
five loopback TLS cases. The [slice design](../../docs/migration/port-soko-s3.md)
lists the mutation controls of this part.

- `test_ca_bundle_validation` covers valid PEM and file input, malformed or empty bundles, mixed block labels, ambiguous config and file bounds.
- `test_ca_bundle_allocation_faults` checks ownership at each allocation during a two-certificate load.
- `test_ca_bundle_dial_fallback` covers fallback eligibility, trust stores and the shared deadline.
- `tests/s3_tls` checks that only the peer with the configured CA and matching host receives an HTTP request.
- `test_parallel_download_transfer` covers out-of-order writes, the worker cap, the wire precondition, signed and anonymous requests, digest verification, small objects and a conditional 304.
- `test_parallel_download_retry_and_rollback` covers per-part retries, rollback of a full-length but incomplete stage, changed tags, ignored or invalid ranges, missing objects, digest mismatch and cancellation during streaming or backoff.
- `cancel_test.odin` checks signal forwarding, retry and publication, loopback cancellation during TLS and range requests, and multipart effects and aborts. The default build checks an S3 cancellation against a real full backlog and runs a nil-signal control. The kernel determines the dial outcome. `verify:soko-s3` also checks cancellation on the second dial with supplemental TLS trust.
- The Darwin backlog and Connect Wait verdicts require a live TCP listener record from `proc_pidfdinfo`. The default `test_listener_check` exercises that check with live descriptors and changed records. Before any mode starts, `verify:soko-s3` checks the record layout and binding against the active SDK. `test:storage` runs the default test without checking the SDK.
- `verify:soko-s3` runs `test_cancel_leaves_nothing` alone with `S3_CANCEL_LEAKS=1` so its process-wide descriptor and thread counts cover only its own cases.
- `verify:soko-s3` runs `test_cancel_is_prompt` alone with `S3_CANCEL_ALONE=1` to measure five cancellation samples per mode without contention from other package tests. It measures scheduler lateness before and after each batch and requires a median below 100 ms for every measured mode.
- A separate `verify:soko-s3` build runs the four Connect Wait tests with `HTTP_CONNECT_WAIT_FIXTURE=true` and `S3_CONNECT_WAIT=1`. They use real loopback sockets and a real EINPROGRESS. With readiness withheld, they check cancellation inside HTTP's connect wait, the raw timeout with a present signal that is never requested, and isolated leak and prompt runs. The gate requires success output for each selected test. The C1 control that removes the signal from the request is caught by Connect Wait. The default backlog test may cancel after the dial has already failed.
- `test_stage_digest_of_a_long_file` reads a stage of more than 2 MiB back: every block counts, cancel is asked for each 1 MiB, and a short file is an error.
- `test_parallel_download_validation` checks invalid options and immediate cancellation before the HEAD, and the byte limit before the GET.

`mise run test:parallel` runs the next three:

- `parts/parts_test.odin`: every byte of every small span lies in one part; spans that end at the last `u64`; every event in every state with three parts that a caller can reach, against a table; `complete`.
- `replay_parallel/replay_test.odin`: 12 checked-in traces of `specs/parallel.qnt`, each replayed on `parts` and on `download_file_parallel` with real threads; every prefix of them; six wrong executors that must be caught in a named field; wrong expected values; damaged traces.
- `tests/parallel` with `tests/signing/parallel.py`: signed parts over loopback HTTP from a threaded server: the whole object, a range, a part cut once and always, a replaced object, and a cancel after the first part.
- `parallel_range_test.odin` (in `test:storage`): the requests, bytes and counters of closed, open, suffix and clamped ranges, small ranges, caps and digests; ranges that are refused before or after the HEAD; failures of the second part; a cancel at every question that one GET asks, the last one before the publication; and an allocation sweep.

## Restarted downloads

- `retry/retry_test.odin` (in `test:s3-replay`): `restart` for both flags with nothing, one and the most left.
- `replay_restart/replay_test.odin` (`mise run test:restart`): 12 checked-in traces of `specs/restart.qnt`, each one a real call with and without a `Failure`; every prefix of them; six wrong executors that must be caught in a named field; wrong expected values; damaged traces.
- `numbers_test.odin` (in `test:storage`): `parse_u64_dec` and `parse_content_range` on every short text of a small alphabet against independent readers; `resolve_range` against a scan and, near the end of u64, a u128 rule, with the order of its errors; the date conversions against the former formulas on 10,000 seeded values.
- `restart_test.odin` (in `test:storage`): `restarts` off, out of range and at the limit; new objects that are shorter, longer, empty or below one part; a suffix range; a digest of the new and of the old object; a second HEAD with 304, 404 or 412; the byte limit; a cancel between two rounds; workers of the first round that must return before the second HEAD; one publication with durability on; close, rename and cleanup faults; a caller's `Failure` that is used again; and an allocation sweep over both calls.
- `tests/parallel` (in `test:parallel`): objects that the server replaces after the first part, between HEAD and GET, and after every HEAD.

## Resumed downloads

`mise run test:resume` runs the first three:

- `partial/partial_test.odin`: places of entries, bytes of a number and the files that stay, against tables.
- `replay_resume/replay_test.odin`: 11 checked-in traces of `specs/resume.qnt`, each one up to three real calls; every prefix of them; five wrong executors that must be caught in a named field; wrong expected values; damaged traces.
- `tests/resume` with `tests/signing/resume.py`: the client is killed after eight whole parts and started again over loopback HTTP, for the same object and for a new one.
- `resume_test.odin` (in `test:storage`): vectors of the identity and of entries; `resume` off; only missing parts are fetched; close, sync and rename faults, also with durability; restarts; a cancel during a fetch and during a read; a wrong digest; a table that cannot be removed; a second call while the first one runs and just before its rename; a holder that ends before the lock is taken; links, directories, pipes and files that others can read or write; files replaced during the call; damaged, short, long and missing files; another object, range or part size; an entry that cannot be written; an empty object; `download_discard`; and allocation sweeps.

## Create-only uploads and progress

`mise run test:create` runs the first two, `mise run test:storage` the others:

- `progress/progress_test.odin`: `offer` at its borders, and every short list of counts.
- `replay_create/replay_test.odin`: 14 checked-in traces of `specs/create.qnt`, each one a real call; every prefix of them; wrong executors that must be caught in a named field; wrong expected values; damaged traces.
- `create_only_test.odin`: the header on every request of both shapes; each refusal and each lost, cut or temporary answer with its error, refusal and effect; the same answers with `create_only` off; a cancel and a failing clock before a repeat; `refusal_of` for statuses 0 to 999; an allocation sweep.
- `transfer_progress_test.odin`: files and bytes with 1, 2 and 4 workers and reversed answers, a reader, a part that is acknowledged while the hook runs, a repeated part, a failure and a cancel, downloads whole, by range, resumed and restarted; the thread of the hook and that no lock is held.
- `tests/multipart` with `tests/signing/multipart.py`: six create-only uploads over loopback HTTP: made, refused for a file and for bytes, refused by the call's own object, no answer, and a server that answers 501.
- `tests/parallel` (in `test:parallel`): progress of a download with four workers.

## Suites

- `core_test.odin`: pure core (endpoint, addressing, percent encoding, metadata, status, ranges, pages).
- `client_test.odin`: scripted fake transport that runs the real gate (`decide`), real signing, real files under `${RAVEN_OUTPUT_DIR}/s3/test-files/`.
- Real transport coverage: `tests/storage` (`put_object_file`, `list_all`, `download_file` incl. ranges through `http.perform`) and `tests/signing/loopback.py` with `smoke`.

## Core and client tests

`core_test.odin`
- `test_round2_endpoint_ports_and_mapped_ipv6`: every dotted-tail IPv6 literal rejected, hex-spelled mapped address parses and is not loopback, leading-zero and zero ports rejected.
- `test_round2_guards`: negative `max_entries` rejected by `walk_init`, `validate_received` at `last == max(u64)`, `valid_dest` accept/reject table.
- `test_status_mapping`: statuses and codes, among them `403 -> AccessDenied` and `304 -> NotModified`.

`client_test.odin`
- `test_capability_defaults`: nil selects `ALL_CAPABILITIES`, explicit empty set is deny-all with nothing sent. The sections below cover the later operations.
- `test_config_validation`, `test_timeouts_reach_http`: A cut CA bundle gives `Invalid_Input` and a missing bundle file gives `File_Io`. Negative timeouts and limits give `Invalid_Input`, mapped IPv6 endpoint fails at init, configured and default durations reach `http.Limits`.
- `test_put_conditions_and_content_type`: OWS trimmed, blank defaults to octet-stream, `If-None-Match: *` and `If-Match` sent and signed.
- `test_put_validation_precedes_io`: CR/LF/NUL/control/DEL content types and bad conditions give `Invalid_Header` in Signed and Anonymous modes; `put_object_file` on a missing source returns the header error, proving validation precedes file I/O; nothing is sent.
- `test_anonymous_sends_unsigned`: no authorization, date or token headers.
- `test_head_status_codes`, `test_failure_bookkeeping`, `test_list_error_keeps_request_id`: 403/304 codes, attempts and retries on exhausted, non-retryable, mixed and post-run failures, request id from header then XML on a 200 `<Error>`.
- `test_get_pinned_total_resolves_locally`, `test_download_validates_before_head`: nothing sent and no stage created for bad ranges, destinations and conditions.
- `test_stage_lifecycle_and_promote_failure`: create/discard idempotence, promote, failed rename over a non-empty directory keeps the stage armed, vanished stage gives `Cleanup_Failed`.
- `test_empty_file_round_trip`: zero-byte upload digest and zero-byte download.
- `test_retry_cleanup_failure_keeps_cause`: a 503 followed by a failing retry-time stage discard reports `Unavailable` with `cleanup_failed`, attempts 1 and retries 1.
- `test_stage_create_allocation_faults`, `test_client_allocation_faults`: a one-shot failing allocator swept over `stage_create`, `client_init` and a two-page `list_all`; leaks are caught by the test runner's tracking allocator and stage files by directory counts. These sweep into `odin/http` and `odin/s3xml` allocation paths too, so a failure may belong to a sibling package.

## Allocation sweeps

`allocation_test.odin` fails each allocation once, in turn, while the later ones succeed:

- `test_build_target_allocation_sweep`: both addressings, a key that needs escapes, all five fields of a listing, a key of 1024 blanks, and the target of the service itself. Every failure gives `Allocation` and an empty target; the last call gives the host, path, query and URI written in the test.
- `test_object_meta_allocation_sweep`: a type and an ETag, a weak one, a type alone and empty texts, with the exact number of allocations.
- `test_download_file_allocation_sweep`: a whole object, a range, a repeated 503, `durable` and a restart, each with and without a `Failure`. Every failure gives `Allocation` and an empty result, keeps the old file and leaves no stage. The only failures that do not end the call lose the code of an answer that is followed by another request; their number is fixed for each case.

The sections of the other parts name their own sweeps. Calls with several workers are swept with one, because otherwise the order of the allocations depends on the threads.

## Commands

```sh
mise run test:storage
mise run verify:soko-s3
mise exec -- bin/raven verify odin/s3
```

To run some tests only:

```sh
out="$(mise exec -- raven home --create)"
export RAVEN_OUTPUT_DIR="$out"
mise exec -- odin test odin/s3 -vet -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -keep-executable -out:"$out/s3-some"
"$out/s3-some" -tests:s3.test_object_meta_allocation_sweep
```

## Coverage limits

Lean proofs cover range resolution, the budget guard, the decimal parse step and, for a model, the exchange bound; on extracted code they cover the digit step, range resolution, the text of a `Content-Range`, the date conversions, the retry and restart policy, the budgets and decision of the page walk, the parts and scheduler of a parallel download, the framing and the file rule of a resumed one, the lengths and the decision of the cache directory, the text and the verdict of a stated SHA-256, and the evidence rule for writes. The Quint models cover control flow, and the replay checks each signature with the signer itself, which the Python fixture checks independently. Neither covers parsing, TLS or file-system behavior.

## Durable downloads

`durable_test.odin` checks the order and identities of the synced descriptors,
retry stage creation, failures before and after rename, actual failed writes,
cleanup and allocation failure. It exercises single GET and three-part
parallel publication. The signed loopback storage round trip downloads both
whole and ranged files with durability enabled. The shared Quint replay
advances the real stage executor through one operation at a time.

## Effect of a failed write

`mise run test:writes` runs the parts outside this package:

- `effect/effect_test.odin`: `judge` for statuses 0 to 999 with all flags, and all 12 cells of `add`; `judge_body` for the same with each `Said`.
- `replay_effect`: 17 checked-in Quint traces, each one real call of `put_object_bytes`, `delete_object`, `copy_object`, `create_bucket` or `delete_bucket`, and ten controls with a wrong executor that must be caught in a named field.
- `tests/signing/writes.py` with `tests/writes`: real files over real HTTP, with lost and cut answers, a closed port and interrupted downloads.

`mise run test:batch` runs the parts of the copy and the batch delete outside this package:

- `batch/batch_test.odin`: every cell of `hear` and `join`.
- `replay_batch/replay_test.odin`: twelve checked-in traces of `specs/batch.qnt`, each one a real call; every prefix of them; five wrong executors that must be caught in a named field; wrong expected values.
- `tests/signing/batch.py` with `tests/batch`: copies and batches over real HTTP, with lost answers, an error inside a 200, 1000 keys, a denied key and a key left out. Every signature and MD5 is checked.

`copy_object_test.odin` and `delete_objects_test.odin` in this package (`test:storage`) cover
the requests, all 32 capability sets, a right that is taken away before a repeat, every way in
which a 200 is not a success, the codes, every answer of up to four entries over three keys, lost
answers and allocation sweeps.

## Streamed download

- `stream_test.odin` (`test:storage`): whole, ranged, chunked and empty objects; repeats before the first byte with the metadata of the last answer; cuts after a byte and after the last one; `Stop` and unknown actions in both hooks; the limit; heads that do not fit; fourteen failures compared with `get_object_bytes`; the order of the checks; eleven ways in which a transport hook breaks the rules; the allocator that the hooks see; an allocation sweep.

`mise run test:stream` runs the parts outside this package:

- `delivery/delivery_test.odin`: every list of up to four events on six limits against a list kept by the test, and the end of `u64`.
- `replay_stream/replay_test.odin`: 21 checked-in traces of `specs/stream.qnt`, each one a real call; every prefix of them; six wrong executors that must be caught in a named field; wrong expected values; damaged traces.
- `tests/signing/stream.py` with `tests/stream`: an object of 20 MiB in less than 1 MiB of memory, the same one chunked, cuts and going on, an object that is replaced in between, a close after the head, `Stop`, and a hook that is slower than the idle timeout.

## Pinned reader

- `reader_plan_test.odin` (`test:storage`): the plan of every list of up to three ranges in an object of 6 bytes, on 64 mixes of limits, against a plan on sets of bytes.
- `reader_test.odin` (`test:storage`): the examples of the Rust planner, one to eight workers, the byte limit, fourteen bad answers with the number of the request, the first of two failures, cancel at four places, heads and options that are refused, the kept tail while the object is replaced, three threads on one reader, threads that cannot be started, and an allocation sweep.

`mise run test:reader` runs the parts outside this package:

- `spans/spans_test.odin`: each step of a span with numbers written by hand, and the end of `u64`.
- `replay_reader/replay_test.odin`: 16 checked-in traces of `specs/reader.qnt`, each one the life of a real reader; every prefix of them; six wrong worlds that must be caught in a named field; wrong expected values; damaged traces.
- `tests/signing/reader.py` with `tests/reader`: eight ranges in three requests, two of them open at once, the exact limit, cuts, an object that is replaced, the tail, and cancel.

## Local cache

- `cache_test.odin` (`test:storage`): the name and the file against vectors that Python computed; a change of each field of the name; every byte of a file flipped, every shorter length, huge lengths, and right hashes over wrong heads; hits in all four range forms; replaced objects and 304 answers for another version; what is not stored; errors with an entry; the directory and odd things in the place of an entry; faults of every step of a store; `cache_clear`, also during a store; eight threads with one that clears; an allocation sweep.

`mise run test:cache` runs the parts outside this package:

- `partial/partial_test.odin`: numbers read back, the lengths at the end of `u64`, and the whole table of `after_get`.
- `replay_cache/replay_test.odin`: 19 checked-in traces of `specs/cache.qnt`, each one a series of real calls on a real directory; every prefix of them; six wrong worlds that must be caught in a named field; wrong expected values; damaged traces.
- `tests/signing/cache.py` with `tests/cache`: one program for each call, other tokens and scopes, a range, a replaced object, a program that is killed beside its stage, a server that is gone, and a search of the files for secrets.

## Checksum headers

- `stated_sha256_test.odin` (`test:storage`): the text of five digests from Python; every byte value at each place of a digest and of a text, and lengths 0 to 50; 28 lists of headers; both PUTs with a repeat, seven answers and a refusal; the three reads for nine ways to state a value, for ten bytes and for none, with and without the option and the details; every byte damaged; ranges; the hash of the caller beside the stated one; kept parts; the value of a new round; cancel during the hash; an allocation sweep over all five calls.

`mise run test:checksum` runs the parts outside this package:

- `checksum/checksum_test.odin`: all 64 letters and 256 bytes, groups with numbers written by hand, and the whole table of `hear` and `judge`.
- `replay_checksum/replay_test.odin`: 18 checked-in traces of `specs/checksum.qnt`, each one a real call; every prefix of them; six wrong executors that must be caught in a named field; wrong expected values; damaged traces.
- `tests/signing/checksum.py` with `tests/checksum`: an object of 20,000,003 bytes stored and read by all calls, one bit changed on the server, a value of parts, a broken one, none, and a PUT that the server refuses.

## Upload of bytes

- `upload_bytes_test.odin` (`test:storage`): eight lengths with 1, 2 and 4 workers, where every body must be the caller's own memory at its place; how many requests are alive; the memory that the client takes for 10 MiB; the buffer limit; longer parts; ten refusals compared with `upload_file`; refused and repeated parts; a cancel at every call of the hook, during a wait, during the hash and after the last part; create-only answers; an allocation sweep.
- `upload_layout_test.odin` (`test:storage`): the plan and the parts equal the former arithmetic, for sizes 0 to 400 with small limits and at the edges of u64.
- `tests/multipart` with `tests/signing/multipart.py` (`test:storage`): bytes in two parts at once, over an old object, and with an error inside the 200 of the completion.

`mise run test:bytes` runs the parts outside this package:

- `layout/layout_test.odin`: tables written by hand, and every small case against a search without division.
- `replay_bytes/replay_test.odin`: 12 checked-in traces of `specs/bytes.qnt`, each one a real call with real threads; every prefix of them; seven wrong executors that must be caught in a named field; wrong expected values; damaged traces.

Not covered: a machine on which no worker can be started, and memory that the caller changes during the call.

## Presigned URLs and buckets

- `presign_test.odin`: path and object equal to the client's own request for every addressing, the spelling of the host, the exact query, the limits of the lifetime, all 32 capability sets with all methods, the order of the checks, and an allocation sweep.
- `buckets_test.odin`: the requests in both addressings with and without a base path, all 32 capability sets, `Admin` missing from every default and taken away before a repeat, the answers to both writes with code and effect, every way in which a list is not complete, names that are too long, allocation sweeps, and the tables of status, code and capability for every operation.
- `mise run test:buckets`: `tests/signing/buckets.py` with `tests/buckets`. Real HTTP with lost answers, a foreign and a filled bucket, and a list with a token. Python's `urllib` then uses the URLs without this client, and a check written from the AWS description refuses another method, another key, another lifetime and a URL whose time is over.

## Local failures of a write

`write_effect_test.odin` in this package covers the error, the attempts and the effect of
each kind of failure, operations that only read, requests that were never sent, local
failures after a lost reply, and a source that changes at each step of the copy. It checks
that no scratch file and no descriptor is left, also in an allocation sweep.
