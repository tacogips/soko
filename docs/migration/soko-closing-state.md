# Soko: last allocation sweeps, and documents that state what is there

Batch 20 of the Soko completion plan. The nineteen batches before it added every planned behaviour. Two things are left:

- `odin/s3/tests.md` lists one open item: allocation sweeps for `build_target`, `parse_object_meta` and `download_file` alone.
- `ODIN-PACKAGES.md` and the tables of `ODIN-MIGRATION.md` are right, but several documents beside the code still describe their first drafts. Some deny what exists, for example "Caching remains open" and "not compiled or run".

Status: implemented. No exported name or task changes. The download sweep found one ignored allocation failure, which is repaired; see below.

## Part 1: allocation sweeps

New file `odin/s3/allocation_test.odin`, package `s3`. It uses `Fault` and `fault_allocator` of `client_test.odin`: allocation number `k` fails once and later ones succeed. That is the harder case, because the code can go on with a hole in its data.

A sweep raises `k` from 1 until the call makes fewer than `k` allocations. It must reach that end below a fixed limit, and the test checks how many allocations failed. The test runner tracks memory with `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, so a leak or a bad free fails the test.

| Rule | Statement |
| --- | --- |
| Q1 | A call in which an allocation failed returns `Allocation` and a zero result. It never returns a shortened host, path, query, URI, type or tag with `None`. One exception: the code of an error answer that is followed by another request may be lost, and the call then goes on to its full result. |
| Q2 | A failed call keeps nothing: no memory, no stage file. The old destination stays, byte for byte. |
| Q3 | The first call without a failure returns the full expected value, written by hand in the test. |

### `test_build_target_allocation_sweep`

Endpoint `https://store.test:9443/api///`, bucket `abc`. Expected fields:

| Case | host | path | query |
| --- | --- | --- | --- |
| path style, key `/a//../東 &+%2F` | `store.test:9443` | `/api/abc//a//../%E6%9D%B1%20%26%2B%252F` | empty |
| virtual host, same key | `abc.store.test:9443` | `/api//a//../%E6%9D%B1%20%26%2B%252F` | empty |
| path style, no key, all five fields of `Page_Query` | `store.test:9443` | `/api/abc` | `list-type=2&prefix=documents%2Fh%2F&delimiter=%2F&continuation-token=page%2B%2F%3D%26&start-after=a%20b&max-keys=1000` |

- `uri` is `https://`, host, path and, if there is a query, `?` and the query.
- The fields of the query are those of the present test in `core_test.odin`.
- At least 6 allocations fail in each case. The exact number depends on how the buffers grow and is not fixed.
- One more case has a key of 1024 bytes `0x20`. Its path ends with 1024 times `%20`, so the buffers must grow several times.
- `build_service_target` is swept in the same test: host `store.test:9443`, path `/api`, URI `https://store.test:9443/api`, exactly 3 failures.

### `test_object_meta_allocation_sweep`

Status 200 and year 2026. The number of allocations is exact, because the procedure copies two strings.

| Headers | Allocations | Result |
| --- | --- | --- |
| type `text/plain`, ETag `"v1"`, length 5 | 2 | both strings, `has_length`, 5 |
| ETag `W/"v1"` | 1 | `v1`, `etag_weak` |
| type `text/plain` | 1 | `text/plain`, `has_etag` false |
| ETag `""`, empty type | 0 | `has_etag`, `has_type`, both strings empty |

### `test_download_file_allocation_sweep`

`download_file` without `checksum`; the sweep in `stated_sha256_test.odin` always sets it. The transport must report a failed allocation, like `sweep_transport` in `request_test.odin`. The scripted transport of `client_test.odin` does not. The object is 10 bytes with a strong ETag. The destination exists before the call and is the only entry of its directory.

| Case | Requests | Published |
| --- | --- | --- |
| whole | HEAD, GET | all 10 bytes |
| range 2 to 5 | HEAD, GET | those 4 bytes |
| GET answered 503 `SlowDown` once | HEAD, GET, GET | all 10 bytes |
| `durable` | HEAD, GET | all 10 bytes, `result.durable` |
| `restarts = 1`, first GET answered 412 | HEAD, GET, HEAD, GET | all 10 bytes, `result.restarts` 1 |

The first run gave two kinds of calls that succeeded although an allocation had failed:

- `download_single` made the buffer of the `Range` header also without a range and did not look at the failure. Nothing used the buffer, so the result was right. Now the buffer is made only for a range.
- `error_details` leaves out a code that it cannot copy, and the status alone decides about the next request. This stays: a status is a better report than `Allocation`. The test fixes the number of such failures: 4 for the 503, 1 for the 412, 0 in the other cases.

- A failed allocation ends with `Allocation`, also in `Failure.err`, a zero result, the old file, and one directory entry.
- Each case runs once with a `Failure` and once with `nil`.
- `Failure.published` stays false in all of them: nothing is allocated after the rename. If the sweep shows otherwise, report it and repair the order. Do not relax the test.

### Mutation controls

Each is applied alone to a scratch copy. The named test must fail; the result goes into `implementation.md` of `odin/s3`.

| Change | Caught by |
| --- | --- |
| `build_target`: no `target_destroy` after the copy of `path` failed | target sweep, leak |
| `build_target`: `path_b.err` is not looked at | target sweep, shortened path with `None` |
| `build_target`: a failed buffer gives `Limit` | target sweep, error |
| `parse_object_meta`: no `object_meta_destroy` after the copy of the ETag failed | metadata sweep, leak |
| `clone_bytes`: a failed allocation gives an empty string and `None` | metadata sweep, error |
| `build_service_target`: no `target_destroy` after the URI failed | target sweep, leak |
| the stage is not discarded when the call fails after the GET | download sweep, two directory entries |
| `download_single`: the buffer of the `Range` header is always made | download sweep, number of harmless failures |

An unchanged copy must pass. A mutant that can loop runs with a time limit that kills it.

## Part 2: documents

Rules:

1. A document in the present tense is true for the code beside it. A design says "implemented" and links to `implementation.md`.
2. A number of tests, theorems, runs or traces is taken from a log of this batch, or left out. Prefer to leave it out.
3. Old review rounds stay only where they explain a decision, below a heading `History`. What a session could not run is removed. The `review.md` files are dated records and are not edited.
4. "Not covered" lists only what was looked for in the tests and not found.

| File | False before this batch | Wanted |
| --- | --- | --- |
| `README.md` | "The port is under review". The list of `s3` leaves out uploads in parts, copy, batch delete and checksums. Large multipart transfers are called unverified without a size. | Drop the sentence. Complete the list. Say which sizes the loopback tests send, and that nothing was sent to a real S3 service. |
| `ODIN-MIGRATION.md` | It does not say what of the Rust client is not ported. | A short section "Not ported": the programs `soko` and `soko-reader`, the GraphQL front end, the benchmark tool, each with what is lost; HTTP/2 and a connection pool; cancel of a silent connection. The last two need the HTTP client. |
| `odin/s3/design.md` | Caching is "outside this package"; `Verified.lean` "will prove"; "Future `odin/s3/smoke`"; "Future foreground checks"; "Only sibling designs were available". | Link the cache design. Present tense. |
| `odin/s3/implementation.md` | "Caching remains open"; "Not done" in R2-F3; gap 6 says that `s3xml` has no tests; no injection of failed close and rename; no real TLS (`verify:soko-s3` has it). | Remove, or name the test that covers it. |
| `odin/s3/tests.md` | "Still to add" after part 1. | Describe the new file, remove the section. |
| `odin/s3/multipart/{design,implementation,tests}.md` | "No implementation ... is implied"; the counts of the second revision; "Not covered" names clock failures and the loopback fixture as missing. | Check every entry against `multipart_test.odin`, `create_only_test.odin`, `upload_bytes_test.odin`, `request_test.odin` and `tests/signing/multipart.py`. Keep the true ones. |
| `odin/objectfs/design.md` | "No implementation, proof or model run is claimed"; "Future" proofs, model and tests. | Implemented, with links. |
| `odin/objectfs/implementation.md` | Round 3 "none is compiled or run"; "most likely to need a compile fix"; "Written without a Lean checker"; "Follow-ups for the coordinator"; "Known test gaps" names cases that `boundary_test.odin` has. | Remove. Give the present commands: `test:storage`, `test:storage-proofs`, `raven verify odin/objectfs`. |
| `odin/objectfs/tests.md` | "not compiled or run"; the round 1 status table; "Likeliest first-run failures"; the ETag above 4 MiB is "checked only against the same" helper, but `test_etag_boundary_at_4_mib` in `store_test.odin` builds the text itself. | One present status, the tables of tests, the limits that still hold. |
| `odin/sigv4/{design,implementation,tests}.md` | "a later step"; "once sources exist"; "written, not yet run"; 62 native tests, but 59 are in the tree. | Present state. `replay/types.odin` says that codegen "could not be run": say that the decoder is written by hand and checked by the controls. |
| `docs/migration/port-soko-s3.md` | 114 tests; `client.odin` is "above 1,000 lines (1,340)"; checksum and split as open. | Today's state. The vendor requests and Bukko's steps stay open. |
| `docs/migration/soko-request-machine.md`, `soko-stream-get.md` | "Not covered" points to batches 5, 6 and 15 as future. | Link the page walk, parallel download and pinned reader designs. |

`ODIN-PACKAGES.md`, `docs/migration/ravenuse-soko.md`, the rows of `ODIN-MIGRATION.md` and `odin/s3xml` were read and compared with the tree; nothing false was found. The rows about Bukko were compared with its code: it does not use the new options yet, so they stay open.

## Proofs and models

None is new. The sweeps check memory and error paths, which no proof or model here covers, and the documents say so. The theorems and models of the earlier batches are unchanged and run again in `verify:formal`. A comment in `odin/sigv4/replay/types.odin` is the only change near a replay.

## Checks

No new task. `test:storage` runs the new tests. `test:signing`, `test:s3xml`, `test:multipart` and `test:storage-proofs` run because the documents of their packages are rewritten and name what they do.

After the edit, two searches must find nothing outside `review.md` and this file:

- the phrases of the middle column above;
- names of files, tasks and links that do not exist in the tree. Names of Rust, of Bukko, or explicitly called former are allowed.

## Not covered

- Sweeps with several worker threads: which allocation is number `k` then depends on the schedule. The parallel calls are swept with one worker.
- Whether a document explains well. Only its statements about the code are checked.
