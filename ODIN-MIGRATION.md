# Soko storage port

Odin dev-2026-12 on macOS. The Rust reference is b3bc31fd55b53e565643ecd6ca0ede35b87aed96.
Bukko's consumer contract is de61b845157554df4256c8b072f969d11df87072,
under src/storage. Keep Rust in offline parity tests only. Use Odin core
and OS facilities for production. Pin any external dependency as a Git
submodule. The development verifier is vendor/raven.

Codex coordinates integration and resolves failures. Riela uses GPT 6.3
Astra for design, Claude Sonnet for implementation and testing, and
Gemini 4 Neon for independent review. Neon also measures and repairs
performance optimizations. Review the invariant before implementation.

## Acceptance order

1. Run s3-signing, s3-transport, s3-xml and local-objects independently.
   Use the exact request target throughout signing and transport. Verify
   TLS peers by default. Restrict test plaintext to explicit loopback.
   Check signing against Rust with fixed dates, Japanese UTF-8, repeated
   query keys, STS tokens, empty segments and binary payloads.
2. Keep the server side a simple filesystem adapter. Exercise safe
   relative keys, symlink refusal, atomic replacement, reads, ranges,
   metadata, deletion and prefix pagination under an isolated root.
   No separate database, network daemon or distributed storage layer.
3. Compose the S3 client. Test HEAD, GET, PUT, DELETE and ListObjectsV2
   plus bucket health, file transfers, error mapping and token handling
   on a loopback server validating signed requests. Check multipart,
   retry, cancellation and integrity separately before claiming full
   transfer parity. Never use live credentials in the test suite.
4. Check Lean theorems, Quint models and discovered replays with
   `mise run verify:formal`. Run `mise run test` for native tests and
   loopback checks, then inspect linked libraries. See the
   [Raven migration coverage](docs/migration/ravenuse-soko.md).
   Pin the reviewed revision in Bukko, then exercise the same storage
   operations on both backends, including interrupted writes.

## Offline inputs

Prepare `$(raven home)/soko-baseline` using git archive of the Rust reference
(crates, Cargo.toml and Cargo.lock). Prepare `$(raven home)/bukko-storage` using
git archive in the sibling Bukko checkout (src/storage, src/domain/object.rs,
src/config_toml.rs and src/config_toml). Keep generated data in the directory that `raven home` prints.
The mise run oracle:signing task calculates a TSV corpus with Python under
`$(raven home)/signing-oracle` and holds it against the recorded digest of the answers
of the Rust client. No Rust toolchain is used.

## S3 transfer parity

| Item | Status |
| --- | --- |
| Per-client supplemental CA trust | Implemented in `odin/s3`. Loopback TLS checks cover the configured CA, unrelated CA, absent bundle and wrong host. System-root fallback and its shared deadline are covered by a scripted dialer. |
| Parallel ranged file downloads | Implemented as opt-in `download_file_parallel`, for the whole object or for `Parallel_Options.range`. The parts and the scheduler are proved on code extracted from `odin/s3/parts`, Quint traces drive the real call with real threads, and loopback HTTP tests cover cut answers, a changed object and cancellation. A range that is not above `parallel_above` is one GET; the Rust client cuts every range. A signal interrupts connect, handshake and silent answers. Each part opens its own connection. See [the design](docs/migration/soko-parallel-download.md). |
| Restart after a change | Opt-in with `restarts` in `Download_Options` and `Parallel_Options`, off by default; the Rust client restarts three times by default. A 412 or another ETag in a GET begins a new round with a new HEAD and a new stage. The limit is proved on code extracted from `odin/s3/retry`, Quint traces drive both real downloads, and loopback HTTP tests replace the object during a transfer. Rust also restarts after a cut body or a malformed range answer; here the request is repeated, and a malformed answer is final. See [the design](docs/migration/soko-download-restart.md). |
| Resume in a later call | Opt-in with `resume` in `Parallel_Options`, off by default; the Rust client has nothing like it. A failed or killed call leaves its parts and a table of hashes beside the destination, and the next call reads the parts again, checks them and fetches only the rest. `Failure.resumable` reports the parts, and `download_discard` removes them. The framing of the hashed text and the rule for the files are proved on code extracted from `odin/s3/partial`, Quint traces of several calls drive the real download, and a loopback test kills the client. See [the design](docs/migration/soko-resume-download.md). |
| Durable file publication | Opt-in for S3 single and parallel downloads and objectfs writable open, put, export and delete. Both adapters report post-publication failures. Lean checks the shared transition order and Quint crash traces drive both executors. |
| Effect of a failed write | Implemented in `odin/s3` for PUT, DELETE, copy, batch delete and the making and removing of a bucket. `Failure.effect` is `None`, `Unknown` or `Committed`, and `Failure.source_changed` reports a file that changed while `put_object_file` copied it. The evidence rule is proved on code extracted from `odin/s3/effect`, Quint traces drive the real client, and loopback tests lose and cut real HTTP answers. See [the design](docs/migration/soko-write-effect.md). |
| Create-only upload in parts | Opt-in with `create_only` in `Upload_Options`, off by default. The PUT or the completion carries a signed `If-None-Match: *` in every attempt. `Upload_Failure.refusal` tells an existing object, a conflicting write and a server without support apart, and `effect` says whether an earlier attempt may have made the object. The controller uses the proved rule of `odin/s3/effect`, Quint traces drive the real upload against a store with a rival writer, and loopback tests refuse and lose real completions. A server that ignores the condition replaces the object unseen; the former Rust server of Soko does so on the completion. See [the design](docs/migration/soko-create-only-upload.md). |
| Parallel upload of bytes in memory | `upload_bytes`, on the workers and the controller of `upload_file`. Every request sends a piece of the caller's memory without a copy, so `max_buffer_bytes` is not read; the caller must not change the bytes before the return, and a change is not detected. The Rust client uploads memory in one PUT. How an upload is cut is proved on code extracted from `odin/s3/layout` and `odin/s3/parts`, which all uploads use now. Quint traces drive the real call with real threads, and loopback HTTP tests cover two parts at once, a refused create-only upload and an error inside a 200. Every byte is hashed twice; no speed is claimed. See [the design](docs/migration/soko-upload-bytes.md). |
| Progress of transfers by parts | Opt-in with `progress` in `Upload_Options` and `Parallel_Options`. That the reported counts rise strictly and stay within the total is proved on code extracted from `odin/s3/progress`. The counted bytes are in the controller model and in native and loopback tests. See [the design](docs/migration/soko-create-only-upload.md). |
| Copy and batch delete | `copy_object` and `delete_objects`. The Rust client returns the raw body of any 200, so its caller does not see an error inside it or a key that was left undone. Here a copy succeeds only with a whole `CopyObjectResult`, and a batch reports one line for each key and succeeds only when the server confirmed all. The rules are proved on code extracted from `odin/s3/effect` and `odin/s3/batch`; the loops that compare the names are tested with every answer of up to four entries. Quint traces drive both real calls, and loopback HTTP tests lose answers and hide errors in a 200. Copying in parts (above 5 GB), new metadata and versions are not covered; the Rust client has none of them. See [the design](docs/migration/soko-copy-and-batch-delete.md). |
| Streaming GET | `get_object_stream` hands the body to the caller's hooks while it arrives. The Rust client returns a response that the caller reads, and hands out whatever a 2xx answer carries; here the client calls the caller, and the head must fit the request first. The caller hears of one object only: no request is repeated after that, `Failure.delivered` counts the bytes, and the caller goes on with an open range and `If-Match`. The counting is proved on code extracted from `odin/s3/delivery`, Quint traces drive the real call, and a loopback test streams 20 MiB with less than 1 MiB of memory. That the client asks the proved package in the right order is replayed and tested, not proved. `Stop` does not interrupt a silent connection. See [the design](docs/migration/soko-stream-get.md). |
| Pinned reader with joined ranges | `reader_open`, `read_range`, `read_ranges` and `prefetch_tail`, with the default limits of the Rust reader. Which ranges share a request, where each lies in the answer and the exact count of unasked bytes are proved on code extracted from `odin/s3/spans`; the sort and the loop are compared with a plan on sets of bytes for every list of up to three ranges in a small object. The workers are those of the parallel download. Quint traces drive the real reader while the object is replaced, and loopback HTTP tests cover joined requests, cuts and cancel. New against Rust: a limit on the bytes of one call, and cancel. Requests can overlap, as in Rust, and `read_ranges` does not use the kept tail. See [the design](docs/migration/soko-pinned-reader.md). |
| Local cache | `cache_open`, `cache_clear` and `get_object_cached`. The server is asked on every call, and stored bytes are given only after a 304 for their strong ETag. When they may be given, that a file is read as exactly what was written, and that different calls have different names before hashing are proved on code extracted from `odin/s3/partial`, with the loop and the list of fields as models. Quint traces drive the real call while the object is replaced, entries are damaged and stores fail; a loopback test kills a program in the middle of a store. Different from Rust: a cache that cannot write does not fail the call, damage is found by a hash, a 304 for another version leads to a second request, and weak ETags are not stored. There is no eviction, as in Rust, and the bodies are not encrypted. See [the design](docs/migration/soko-local-cache.md). |
| SHA-256 checksum headers | Opt-in with `checksum` in the two single PUTs, `get_object_bytes` and both downloads; the Rust client has nothing like it. A PUT sends the value signed and reads the answer; a read compares the bytes with the value that the server states before they are given or published, and says when nothing could be compared. The Base64 rules, which header values count and the verdict are proved on code extracted from `odin/s3/checksum`; the loops over the text are a model, compared with the core library, and the scan of the headers is tested. Quint traces drive the three real reads with damaged bytes, wrong values and replaced objects, and a loopback test checks an object of 20 MB. Uploads in parts, ranges, streams, the cache and the pinned reader do not use it. See [the design](docs/migration/soko-checksum-headers.md). |
| Presigned URLs, and buckets | `presign_object`, `create_bucket`, `delete_bucket` and `list_buckets`. Making and removing needs the new capability `Admin`, which no default gives; the Rust builder gives it. A URL names the host in lower case and without the default port, as other programs send it; a Rust URL for such an endpoint is refused. `Failure.effect` says whether an earlier attempt may be the cause of a 409 or 404: two new kinds of the write model drive both real calls. An incomplete bucket list is an error; Rust returns the raw text. The URLs, the capability rule and the list are tested, not proved, and Python's `urllib` uses the URLs on loopback. No location is sent, as in Rust. See [the design](docs/migration/soko-presign-and-buckets.md). |
| Request machine | Every exchange goes through one procedure, which checks the capability and signs with a fresh clock reading. The retry policy is proved on code extracted from `odin/s3/retry`, and Quint traces of a get, a download and a listing drive the real client and check each signature. A 408, 429 or 5xx answer with too large an error body is repeated; the Rust client also repeats other statuses, which is not wanted here. See [the design](docs/migration/soko-request-machine.md). |
| Page walk of a listing | `list_all` returns every entry or an error. The page, entry, byte and token budgets and the decision after each page are proved on code extracted from `odin/s3/pages`. Quint traces with common prefixes and four budgets drive the real `Walk` and the real `list_all`. See [the design](docs/migration/soko-page-walk.md). |
| Models of signing, XML and multipart upload | `raven verify` replays all three on the shipped code. The XML traces drive the phase machine and the real `parse_document`, which has optional lower limits for this. Veil visits every state of the models, a wrong run breaks each invariant, and each runner has controls with wrong executors, changed values and damaged traces. No product behaviour changed. See [the design](docs/migration/soko-verify-replays.md). |
| Numbers, ranges and dates | The digit step of every decimal reader, the resolution of a range, the text of a `Content-Range` and the conversion between days and dates are proved on code extracted from `odin/decimal` and `odin/calendar`. `s3`, `s3xml` and `sigv4` call them behind their present names, and no result changed. The loops around the digit step are compared with an independent reader on every short text. The text of HTTP dates is tested only. See [the design](docs/migration/soko-number-date-proofs.md). |
| Signed header text, and one streaming hash | The two byte rules for header names and blanks are proved on code extracted from `odin/sigv4/fold`: a value is signed as its words with one space between them, the order of different headers does not count, and the signed text fixes the names and values. The loops around the rules are a model in Lean, compared with the real canonical request for every short value and every short list of headers. The S3 package hashes by pieces through `sigv4.Sha256`. No signature, file name or error changed. See [the design](docs/migration/soko-signed-headers.md). |
| Bukko adoption of the write effect | Open. Bukko turns retries off for conditional writes and derives the possible effect from the status and the number of attempts. It can read `Failure.effect` instead. |
| `upload_file` and a source rewritten in place | Open, for the owner. It checks the size, not the modification time. Refusing such files would make calls fail that succeed today. |
| Bukko adoption | Open. Bukko needs to forward its CA path, parallel range, restart, resume, durability, `create_only`, `checksum` and progress settings to the new APIs, to call `upload_bytes` instead of `put_object_bytes` where a document in memory should go up in parts, and to compare the bytes when a create-only upload ends with `Commit_Unknown`. |

Run `mise run --jobs 2 verify:soko-s3` for the S3 package and loopback
TLS checks. See [the slice design](docs/migration/port-soko-s3.md) for the
remaining HTTP integration gaps.

## Not ported

These parts of the Rust client are not in the Odin port. The first three were left out on purpose.

| Rust | What is lost |
| --- | --- |
| The programs `soko` and `soko-reader` | Work on objects and buckets from a shell, their configuration and their output formats. `soko-reader` offers only commands that read. |
| The GraphQL front end (`graphql.rs`) | Queries and mutations against the GraphQL endpoint of the Rust server, with typed results for buckets and objects. |
| The benchmark tool (`bench.rs`, `bench-read`) | Latency and throughput of sequential, range and tail reads. The port claims no speed. |
| HTTP/2 and a pool of connections | Every request opens its own connection, with its own TLS handshake. Needs the HTTP client in `vendor`. |
| Cancellation during DNS and Bukko integration | Soko can interrupt connect, handshake, silent answers and retry waits. DNS lookup, TLS key generation and OS trust evaluation observe cancellation after they return. A callback alone still relies on caller-thread polling. Bukko still needs to wire the new signal into its transport and UI. See [the Soko design and Bukko call changes](docs/migration/soko-connect-cancel.md). |

## Local object store

| Item | Status |
| --- | --- |
| Complete listing | Implemented in `odin/objectfs`. Errors during the walk stop the listing. Denied objects are counted, and `strict` turns them into `Access_Denied`. The page arithmetic is proved on code extracted from `odin/objectfs/paging`, and Quint traces of paged listings drive the real store. See [the design](docs/migration/soko-complete-listing.md). |
| Byte ranges | `range_select` calls the range arithmetic of `odin/decimal`, which is proved on the extracted code. |
| Bukko adoption of strict listing | Open. Bukko calls `object_list_ids` without `strict`, so a denied object is still left out of its library unless it reads `omitted` or sets `strict`. |
