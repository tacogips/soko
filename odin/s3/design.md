# Signed S3 client for Bukko

The invariants below were reviewed against the local contracts and are implemented; see `implementation.md` for status and `review.md` for the review findings. Target macOS, Odin dev-2026-12, Odin core and OS APIs only. No curl, Rust runtime or external services.

## Scope and ownership

Under `.raven/soko-baseline/crates`, `soko-client/src/client.rs` defines operation options, guardrails, request assembly and retries. `soko-s3-core/src/protocol.rs` defines object heads, metadata and range checks. Supporting contracts are core `types.rs`, `auth.rs`, `xml.rs`, `range.rs`, `range_plan.rs` and client `download.rs`. Under `.raven/bukko-storage/src/storage`, `s3_soko.rs` and `mod.rs` define the consumer's error, metadata, listing and file semantics.

Implement pure validation, addressing, metadata, status and pagination decisions first. Then connect synchronous HEAD bucket, HEAD object, PUT, GET, DELETE object and ListObjectsV2. Support bounded bytes, single-transfer files and opt-in parallel file downloads. Multipart uploads are described in [multipart/design.md](multipart/design.md). Buckets can be made, removed and listed, and requests for one object can be presigned. Caching, and access rules, versions or other settings of buckets, are outside this package.

| Owner | Boundary |
| --- | --- |
| `s3` | Validate config and inputs, select operation and target, authorize, inject clock, prepare payload and conditions, orchestrate attempts, gate sinks, interpret status and metadata, advance pages and publish files. |
| `../sigv4` | Shared component escaping, exact SHA-256 and signed head including session token. Canonical sorting stays internal to signing. |
| `../http` | One exchange per attempt, exact wire target, TLS and peer policy, deadlines, framing, bounded memory or file region, synchronous final-head decision and actual decoded count. |
| `../s3xml` | Decode a complete bounded list or service error document, including namespace, entity and EncodingType handling. |
| Bukko adapter | Own storage IDs, StorageKey filtering, content defaults, object-specific missing behavior and redacted storage errors. |

Only sibling designs were available at review. Re-read their actual exported APIs before integration. Verify escaping modes, digest support for file regions, ordered duplicate headers, head rejection before writes, ownership on failure and XML error tags. Resolve gaps with the coordinator. Never substitute a second signer, XML parser or HTTP stack.

Client initialization copies retained endpoint, region and credential fields into its allocator. Destroy once after all calls. Borrow immutable request values, clock and transport context through synchronous use. Each attempt owns scratch and signed head through exchange. Copy retained fields before releasing borrowed views, HTTP replies or XML pages. Transfer one owned result to the caller with matching destruction, including any retained error details. Defer cleanup on all exits. Never expose partial results on error. Check additions against remaining capacity and conversions from u64 to int and signed file offsets before allocation or I/O.

## Reviewed invariants

### Endpoint and wire identity

1. Require an absolute HTTP(S) endpoint with valid ASCII DNS labels, strict IPv4 or bracketed IPv6, optional decimal port 1–65535 and optional escaped base path. Reject ambiguous numeric hosts, userinfo, query even empty, fragment, malformed escapes, raw whitespace, controls and backslashes. Validate nonempty region and complete signing inputs before I/O. HTTPS verifies the final host using the client’s fixed trust policy. That policy includes system roots and an optional validated extra CA bundle. Both trust checks share the dial budget. Plain HTTP requires explicit test opt-in and literal 127/8 or ::1 with peer confirmation by HTTP. Reject localhost and mapped addresses. Every attempt keeps its scheme, trust policy, addressing and authentication.
2. Require a 3–63 byte lowercase ASCII bucket using letters, digits, dots and hyphens, alphanumeric ends, no IPv4 literal, consecutive dots or dot adjacent to hyphen. Keys are 1–1024 UTF-8 bytes of XML 1.0 characters, including allowed tab, LF and CR. Never interpret keys as local paths.
3. Let A be the original authority including port, B the base with only trailing slashes removed, b the bucket and K the encoded raw key. Path style uses Host A and bucket path `B/b`. Virtual style requires a DNS endpoint, validates the combined name, uses Host `b.A` and bucket path B. Append `/K` for objects, then replace an empty path with `/`. URI authority and the single Host agree byte for byte. Dotted buckets still require successful TLS hostname validation.
4. Escape UTF-8 bytes once. Keep ASCII alphanumerics and `-._~`, plus slash only in keys. Use uppercase %HH for everything else. Preserve empty segments, dots, Unicode spelling and literal percent data. Leave existing base escapes intact. Append query only when present. Page query starts with `list-type=2`, then present prefix, delimiter, continuation-token, start-after and decimal max-keys in that order. Encode each value independently with slash escaped. Distinguish absent from present-empty.
5. Check read for both HEADs and GET, write for PUT, delete for DELETE and batch delete, list for listing objects or buckets, admin for making and removing a bucket, and both read and write for a copy before opening files or sending. Signed mode requires credentials. Any anonymous mode must be explicitly selected. Build a fresh head for each attempt. Include optional If-Match and If-None-Match, PUT Content-Type and any Range before signing. Reject header injection. Sign the exact body including empty bodies with the current UTC clock and configured region. Pass the resulting head unchanged to HTTP.

### Results, errors and retry

Bucket HEAD, PUT and DELETE accept completed 2xx responses. List requires a valid list result and rejects a root Error even on 200. Object metadata parsing accepts 200 or 206. Require 200 for a whole representation and 206 for a requested range. Reject unexpected partial data. HEAD never delivers bytes.

Look up names ASCII case-insensitively. Reject duplicate Content-Length, ETag or Last-Modified and malformed present values as InvalidResponse, allowing earlier HTTP framing rejection. Retain optional u64 length, first Content-Type, status, ETag and Unix seconds. Parse quoted tags with optional exact `W/`, excluding embedded quote, bytes below 0x21 and DEL. Parse IMF-fixdate with weekday and calendar validation, RFC 850 with the Rust 50-year future rule and asctime. PUT takes the first ETag if parseable, otherwise absent. Never treat a tag as a checksum. Bukko uses the opaque tag, trims content type and defaults blanks to `application/octet-stream`. Size falls back to actual GET bytes then zero. Read metadata has no inferred SHA-256; with the option `checksum` a read compares the bytes with the value that the server states.

Keep status, operation and typed cause separate. Handle 304 as NotModified without publication. For other failed statuses use s3xml on complete non-HEAD error bodies capped at 1 MiB. HEAD and absent or malformed error documents use the Rust fallback below, with addressed resource and first x-amz-request-id when available. Incomplete framing and allocation failures retain their own failure class. So does an oversize body, unless the status is 408, 429 or 5xx: that answer counts as the status and is repeated. Diagnostics omit credentials, headers, paths, tokens, body and arbitrary server text.

| Result | Fallback code and Bukko effect |
| --- | --- |
| 401 / 403 or capability denial | UnknownError / AccessDenied or local denial, storage auth |
| Object 404 | NoSuchKey. Adapter HEAD returns absent, DELETE succeeds, GET and download report missing object |
| Bucket 404 | NoSuchBucket, storage error for health or list |
| 412 / 416 | PreconditionFailed / UnknownError unless XML supplies a code. Representation changed or range failure, no publication |
| 408, 429, 5xx, transport, timeout, TLS | Storage unavailable, preserve TLS validation separately |
| Other HTTP errors | UnknownError fallback, storage error. Keep local configuration, input, I/O and resource failures distinct |

Use finite connect, request and idle budgets (defaults 10 s, 60 s and request duration). Client owns one retry budget per request, default three retries after the first attempt. Decrement remaining retries before each repeat. For replayable inputs retry transient transport failures, 408, 429, 5xx or InternalError, SlowDown, ServiceUnavailable, RequestTimeout, Throttling and ThrottlingException. Use injected sleep of `50 ms * 2^min(retryIndex,6)` starting at index zero. The policy is the proved package `retry`; see [the request machine design](../../docs/migration/soko-request-machine.md). Never retry 304, 412, redirects, TLS validation, policy, local limit or validation failures. Discard any failed sink before replay. No promise of exactly-once remote effects after a lost reply. For every write, `Failure.effect` reports what the call may have done; see [the write effect design](../../docs/migration/soko-write-effect.md).

### Ranges and files

Support one inclusive `bytes=f-l`, `bytes=f-` or `bytes=-n`. Reject inversion and zero suffix. Given size S > 0, require f < S, clip last to S−1, use S−1 for open ends and start a suffix at S−min(n,S). An empty object has no satisfiable range. Return InvalidRange (416) when known unsatisfiable. Use checked `last-first+1`.

Gate the sink on one Content-Range matching `bytes first-last/total` with case-insensitive unit and outer SP/HTAB allowed. Resolve against the reported numeric total for a standalone range and require equality with a pinned total when supplied. Require exact bounds and matching declared length if present. A pinned chunk also requires exactly one strongly equal ETag. Reject ignored Range, wildcard total, duplicate fields and changed validators before writing. Require complete HTTP framing and exact decoded count before success.

* PUT bytes borrow stable data. For file PUT open the regular source once and copy its bounded extent into a private, exclusively created snapshot using fixed scratch. Hash the snapshot via the shared digest facility and send that same immutable extent on every attempt. Reject oversize and snapshot failures. Reject a source that shrinks, grows or gets another size or modification time during the copy, with `File_Io` and `Failure.source_changed`. Close and remove scratch on every path. Return actual sent size, SHA-256 and optional server tag. The extra local copy prevents a source edit between hashing and sending from invalidating the reported digest.
* File GET first HEADs with optional If-None-Match. Require length and one strong ETag. Resolve any range before staging. Ensure parent exists, create a unique private sibling exclusively and arm cleanup only after successful creation. GET with If-Match and optional resolved Range into offset zero, validating tag, status, size and count even for zero bytes. Return full HEAD metadata separately from downloaded length.
* Opt-in parallel GET pins the HEAD length and ETag. Workers verify each 206 head before writing to its disjoint offset. The caller joins them, checks complete coverage and length, and verifies the optional SHA-256 before publication. An optional range is resolved after the HEAD and cut into parts in the same way; each part goes to its place in the file. See [the migration design](../../docs/migration/port-soko-s3.md) and [the scheduler and ranges](../../docs/migration/soko-parallel-download.md).
* Both downloads may begin again when a GET shows that the object changed (412 or another ETag), at most `restarts` times, zero by default. A round starts with a new HEAD and a new stage, after the old stage is gone and every worker has been joined. Only the budget goes from one round to the next. `Failure` describes the last round. See [the restart design](../../docs/migration/soko-download-restart.md).
* Opt-in `resume` keeps the parts of a parallel download for a later call: a data file, which is then the stage, and a table with one hash for each part. A part is used again only if the bytes read from the data file give the hash in the table; the hash covers the endpoint, object, ETag, range, part size and part number. Whoever has the lock on the table owns both files. A wrong whole digest removes them. Files that are busy or not private to the user are left alone, and the call uses a stage of its own. See [the resume design](../../docs/migration/soko-resume-download.md).
* Uploads in parts may be create-only: `If-None-Match: *` is signed on the PUT or the completion, on every attempt and on nothing else. The refusal of the server and the possible effect of the call are reported apart. A server that ignores the condition replaces the object unseen. See [the create-only design](../../docs/migration/soko-create-only-upload.md).
* `upload_bytes` borrows the caller's memory until every worker was joined, also after a failure or a cancel. Requests send pieces of it, and no path frees or copies it. It has the rules of `upload_file` for parts, repeats, completion and abort, without a check of the source. A caller with a progress hook hears of every acknowledged part before the upload waits for another one. See [the design](../../docs/migration/soko-upload-bytes.md).
* A server may answer a copy or a batch delete with 200 before the work is done. For these two the body decides: a cut, unreadable or unexpected one is never a success and leaves the effect `Unknown`, and an error document counts as the refusal that it names. A batch reports one line for each key and succeeds only when every key was confirmed and no other was named. See [the design](../../docs/migration/soko-copy-and-batch-delete.md).
* A streamed download hands the body to the caller. The caller is told once about one object, when its first byte is there, and then gets a prefix of the wanted bytes in order. The attempt that told the caller is the last one, whatever ends it. Success needs the proper end of the answer and every byte of a stated length. After `Stop` no hook is called and the call reports a cancel. See [the design](../../docs/migration/soko-stream-get.md).
* A pinned reader takes every byte from the object of its HEAD. A call gives every range whole, at its place, or nothing; a failed call leaves the kept tail as it was. Ranges are joined within three limits, and a call that would fetch more than its byte limit sends nothing. See [the design](../../docs/migration/soko-pinned-reader.md).
* The cache directory never decides alone: stored bytes are given only after a 304 to a request that named their strong ETag, and only if the hash over the whole file is right. It never makes a GET fail. An entry appears by a rename, so a store that dies leaves the old one or the new one. See [the design](../../docs/migration/soko-local-cache.md).
* With `checksum` a read asks for the SHA-256 that the server keeps with the object, and other bytes are never given or published. Only `Verified` in the result means that the bytes were compared; a value that is broken or stated twice is an error, not a missing one. The value of a file download comes from the HEAD of the same round, whose ETag pins every GET. Nothing is repeated after a mismatch. A PUT that the server accepted although it states another value fails with the effect `Committed`. See [the design](../../docs/migration/soko-checksum-headers.md).
* No default gives the capability `Admin`: not `ALL_CAPABILITIES`, not `default_config` and not a nil set. A 409 to a bucket call is never a success; code and effect say what happened. See [the design](../../docs/migration/soko-presign-and-buckets.md).
* A list of buckets is complete or an error. It goes to the host of the endpoint in both addressing modes.
* A presigned URL is made only for an operation that the client may do and sign, for 1 to 604800 seconds of the client's clock. Its path is byte for byte that of the client's own request; its host is written in lower case and without the default port, because other programs send it so. No URL, token or key goes into `Failure`.
* Uploads and parallel downloads may report progress. The proved package `progress` decides which counts the caller hears; the hook runs on the calling thread and under no lock.
* Finish all fallible result preparation, flush and close before atomic same-directory rename over the destination. Disarm cleanup only on promotion. On rejection, truncation, timeout, retry, I/O or rename failure close once and unlink only the owned stage. Surface cleanup errors without losing the original cause. Never truncate the destination or delete a colliding file. A 304 leaves no stage. This covers normal returns, without a crash recovery guarantee.

### Bounded pagination

Expose one owned page unchanged. The Bukko walk omits empty prefix, requests max-keys 1000, retains order and keeps the same bucket and filters. Do not derive allocation sizes from XML counts. Charge every accepted page, including empty ones, against a positive page limit. Also require finite per-response, cumulative decoded byte, entry and retained token byte budgets. Count contents and common prefixes before filtering. Check remaining budgets before growth. HTTP enforces the smaller of response and remaining byte caps for successful pages.

Stop on false IsTruncated even with a stray token. On true require a nonempty unseen next token and remaining budget before another request. Copy the opaque decoded token before page destruction, track exact bytes including any initial cursor and escape once on the next request. Reject cycles, missing tokens and exhaustion explicitly. This tightens Bukko's missing-token termination to avoid reporting an incomplete list as complete. Release accumulated output on failure. An answer over the remaining byte room ends with `Limit`, because HTTP stops reading it before the walk sees the page. With P pages and R retries per request there are at most P × (R+1) exchanges, using separate counters to avoid product overflow.

## Verification obligations

**Standalone Lean** in `proofs/Verified.lean` will prove that successful range resolution gives exactly the requested intersection or suffix with 0 ≤ first ≤ last < S and length in 1..S for u64-sized S. Prove the remaining-budget guard `cost ≤ cap-used` equivalent to `used+cost ≤ cap` under used ≤ cap, and induct over page and retry transitions for the exchange bound. Use natural arithmetic with explicit machine bounds, no admits, new axioms or runtime linkage. Mirror boundary vectors in Odin. These proofs exclude signing, parsing and OS behavior.

**Lean on extracted code** in `../decimal/proofs` and `../calendar/proofs` proves the digit step of `parse_u64_dec`, `resolve_range`, the text of a `Content-Range` and the date conversions of `meta.odin` for the shipped packages `decimal` and `calendar`. The sections of `proofs/Verified.lean` about ranges and digits remain as models.

**Lean on extracted code** in `retry/proofs` proves the retry policy, the waits, the budget and the bound on new rounds of a download for the shipped `retry` package.

The same in `pages/proofs` proves the page, entry, byte and token budgets and the decision after each page of the shipped `pages` package.

The same in `parts/proofs` proves that the parts of a download cover the wanted bytes exactly, that no part has two workers, and what `complete` means, for the shipped `parts` package.

The same in `partial/proofs` proves that two downloads with the same hashed text agree in every field, that entries do not overlap, and which files stay after a call, for the shipped `partial` package. That SHA-256 has no collisions is assumed.

The proof in `progress/proofs` shows that the counts a caller hears rise strictly and stay within the total, whatever is offered.

The proof in `delivery/proofs` shows that the count of a streamed download is the sum of the pieces that were given, never passes the limit, that the caller is told at most once and before the first piece, and what a complete answer is.

The proof in `spans/proofs` shows for every sorted list of ranges that each lies whole in one request of a pinned reader and at the stated place, that the requests are ordered and keep the limits, that the unasked bytes are counted exactly, and that the reserved memory never passes the limit. The loop over the ranges is a model there; a native test compares the real one with a plan on sets of bytes.

`Entry.lean` in `partial/proofs` shows that a cache file is read as exactly the fields that were written or is refused, that calls which differ in any field have different texts before hashing, and exactly when stored bytes are given. The loop over the bytes of a number, the cutting of the text and the list of the fields are models there, compared by native tests; that SHA-256 has no collisions is assumed.

The proof in `layout/proofs` shows for every length that the chosen part size keeps the limits, is the smallest that does, and gives parts that cover the upload with none empty, and that the memory check equals the exact product. Where each part lies is the proof in `parts/proofs`.

The proof in `checksum/proofs` shows that the Base64 text of a digest is read back and that no other text is accepted, which header values count for the whole object, and exactly when a read is told `Verified`, a difference, or why nothing was compared. The loops over the text are models there, compared by native tests; the scan of the headers is tested only.

**Quint** in `specs/s3.qnt` models one call of `get_object_bytes`, `download_file` or `list_all` as a sequence of exchanges: which failures are repeated and after which wait, where a body may go, the stage and its cleanup, and the page walk. `replay` drives the real client with each trace and compares requests, signatures, sleeps, stages, errors, counters and results. `specs/walk.qnt` models the page walk alone, with all four budgets and common prefixes, and `replay_walk` drives `Walk` and `list_all` with each trace; see [the page walk design](../../docs/migration/soko-page-walk.md). `specs/parallel.qnt` models one parallel download, and `replay_parallel` drives `parts` and the real `download_file_parallel` with real threads. `specs/restart.qnt` models one download while others replace the object, and `replay_restart` drives both downloads with it. `specs/resume.qnt` models up to three calls for one destination with failures, deaths, damaged files and new objects between them, and `replay_resume` makes those calls. `specs/create.qnt` models one create-only upload with a rival writer, and `replay_create` makes that call against a store in memory. `specs/stream.qnt` models one streamed download with answers that break off and a caller that stops, and `replay_stream` makes that call and compares every byte. `specs/reader.qnt` models the life of one pinned reader while the object is replaced, and `replay_reader` makes its calls and compares every request, slice and the kept tail. `specs/cache.qnt` models a series of cached calls for one object while it is replaced, the entry is damaged and stores fail or die, and `replay_cache` makes those calls and compares requests, bytes, reports and the files. `specs/checksum.qnt` models one read whose SHA-256 the server may state while the object is replaced and bytes are damaged, and `replay_checksum` makes that call with `get_object_bytes`, `download_file` or `download_file_parallel`. `specs/bytes.qnt` models one parallel upload of bytes with failing parts, a cancel and a completion that is refused or lost, and `replay_bytes` makes that call with real threads and compares which piece arrived for each part. Preserve seed and ITF under `.raven`, shrink divergences and replay before and after fixes. Only confirmed minimized regressions belong in package tests.

## Offline acceptance matrix

| Case | Stimulus and required observation |
| --- | --- |
| Endpoint | Reject missing scheme, userinfo, empty query, fragment, bad escapes, ports 0/65536, malformed IPv6, virtual IP, unapproved HTTP and incomplete credentials with zero sends. Verify bracketed IPv6 path style and explicit ports. |
| Addressing | For `https://store.test:9443/api///` and bucket `abc`, assert `store.test:9443 /api/abc` and `abc.store.test:9443 /api`. Virtual root without base uses `/`. Key `/a//../東 &+%2F` appends `//a//../%E6%9D%B1%20%26%2B%252F`. Test bucket 2/3/63/64 and key 0/1/1024/1025 bytes, invalid UTF-8 and XML controls. |
| Signed attempts | Capture all methods, exact binary and empty digests, conditions, token and port. Denied capability sends nothing. Script 503 then success across UTC midnight, zero retries, exhaustion, 412, redirect and trust failure. Verify fresh signatures and no fallback. |
| Metadata | Mixed-case duplicates, absent fields, first type, weak and malformed tags, bad weekday, three valid date formats, zero and overflowing lengths. Assert strict read parsing and tolerant PUT tag behavior. |
| Errors | Script each mapping above, HEAD without body, XML code-only, malformed XML, 200 Error on list, error cap and cap+1, secret-bearing server message. Verify typed results, redaction and unchanged destination. |
| Ranges | Closed, clipped, open, suffix larger than object, zero, last byte and u64 maximum. Reject 200 on range, unsolicited 206, wrong total, duplicate Content-Range, weak pinned tag, short and excess bodies. No invalid result escapes. |
| Bytes and files | Empty and binary data, larger than scratch, limits ±1, source changed after snapshot, staging collision, short read/write, failed close, rename and unlink, 304 and mid-body disconnect. Check digest, size, prior destination, exact cleanup and allocator/descriptor balance. |
| Pages | Bukko 3/3/1 under `documents/h/` and eight unfiltered. Empty truncated page, opaque `page+/=&`, late EncodingType, delimiter, start-after, absent vs blank prefix, stray final token, missing/empty token, A→A and A→B→A, unique tokens to each budget boundary. Assert exact query bytes, bounded calls and no partial aggregate. |
| Lifetime | Destroy HTTP and XML results, overwrite borrowed inputs, retain metadata and cursors. Inject allocation failures at each ownership transfer and verify no leaks or publication. |

### Coordinator smoke

Future `odin/s3/smoke` accepts a decimal port 1–65535 as argv[1]. Use only `http://127.0.0.1:<port>` with explicit loopback permission, path style `example-bucket`, region `ap-northeast-1`, synthetic ID `EXAMPLE`, secret `fixture-only` and token `opaque/+==`. Fail nonzero on any mismatch.

HEAD the bucket. PUT raw key `東 &+` with bytes 00 FF and key `a` with an empty body. Assert quoted tag `"test"`, HEAD the Japanese key and check length 2, octet-stream and the fixture's 2026-01-01 UTC timestamp. GET and compare both bytes. List two pages in order (a then 東 &+), checking sizes and second query component `continuation-token=page%2B%2F%3D%26`. DELETE the Japanese key (204), then GET and require 404 NoSuchKey. The fixture ignores Range, so exercise 206 separately with scripted responses.

### Future foreground checks

From the repository root using installed tools offline, run each command to exit. Capture combined output per command under `.raven/s3/` and record the final exit status and absolute complete log path. A missing or incomplete log is unverified. The coordinator owns the final fixture command, task integration and full suite.

```sh
mkdir -p .raven/s3
export MISE_OFFLINE=1
mise exec -- lean odin/s3/proofs/Verified.lean
mise exec -- bin/raven verify odin/s3
mise exec -- odin test odin/s3 -out:.raven/s3/s3-tests
mise exec -- odin build odin/s3/smoke -out:.raven/s3/smoke
python3 -B tests/signing/loopback.py .raven/s3/smoke
```

## Durable downloads

Set `Download_Options.durable` or `Parallel_Options.durable` to full-sync the
stage, close it, sync its ancestors, rename and sync the destination parent.
Use a destination path whose hierarchy remains in place during publication.
An ancestor that cannot be opened causes the download to fail before rename.
A parent sync failure after rename returns `File_Io` with
`Failure.published = true`. See the [shared contract](../../docs/migration/soko-durable-publication.md).
