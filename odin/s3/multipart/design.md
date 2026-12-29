# Bounded S3 uploads

Design review for macOS and Odin dev-2026-12. This document freezes the proposed package interface and the conditions for accepting an implementation. No implementation, proof or test result is implied.

## Contract review and boundaries

| Local evidence | Decision |
| --- | --- |
| `.raven/soko-baseline/crates/soko-client/src/upload.rs`, `upload_file_with_digest`, `upload_parts` | Select by initial handle size, read once in order, allow parallel sends, hash in source order, probe for growth and complete in part-number order. |
| Same file, `upload_reader_with_limits` and `complete_multipart`, plus `soko-client/tests/audit_client_regressions.rs` | Probe exactly one byte across the threshold, preserve carry, upload serially, check EOF at the cap and classify embedded completion errors. |
| `soko-client/tests/upload_digest_and_body_timeout.rs`, `.raven/bukko-storage/src/storage/s3_soko.rs` (`put_file` and large-file test) | Return actual byte count, lowercase SHA-256 and optional opaque object tag. Preserve caller media type, failure classification and secret-free diagnostics. |
| `soko-client/src/client.rs`, `soko-s3-core/src/{auth,types,xml}.rs` | Both guardrails require write. Preserve endpoint addressing, exact payload signing, session token, XML shapes and bounded exponential backoff. Tighten retry rules below. |
| `odin/s3/{client,types,endpoint,files,meta,status}.odin`, `odin/s3xml/{decode,encode}.odin` | Reuse client configuration, target construction, signing, HTTP, XML codec, status mapping and owned results. The existing file PUT snapshots one extent and cannot implement this source contract. |

Production belongs in `odin/s3/multipart*.odin` in package `s3`. Keep the pure controller there too. Limit existing file edits to necessary package-private integration, primarily in `client.odin`. Leave all existing signatures, enum values, single-transfer behavior and retry defaults intact. No server, CLI, adapter, dependency, task or release changes. Use only existing repository components, Odin core and OS APIs. No curl, Rust runtime or external service.

Under `odin/s3/multipart/`, subsequent owners supply `Upload.lean`, `upload.qnt`, `replay/`, `implementation.md`, `tests.md` and `review.md`. The coordinator owns task integration, full suite and independent offline loopback verification. This step supplies only `design.md`.

## Frozen public declarations

These are declaration shapes in package `s3`. Existing `Client`, `Error`, `Put_Result` and `put_result_destroy` retain their definitions.

```odin
MIN_MULTIPART_PART_SIZE :: u64(5 << 20)
MAX_MULTIPART_PART_SIZE :: u64(5 << 30)
MAX_MULTIPART_PARTS :: 10_000
Upload_Read :: proc(user: rawptr, dst: []u8) -> (n: int, eof: bool, err: Error)
Upload_Cancel :: proc(user: rawptr) -> bool
Upload_Reader :: struct { user: rawptr, read: Upload_Read }
Upload_Options :: struct {
    part_size, multipart_threshold: u64,
    concurrency: int,
    max_buffer_bytes: u64,
    content_type: Maybe(string),
    cancel: Upload_Cancel,
    cancel_user: rawptr,
}
Upload_Mode :: enum { Single, Multipart, Probe }
Upload_Plan :: struct {
    mode: Upload_Mode,
    part_size: u64,
    part_count: u32,
    workers: int,
    buffer_bytes: u64,
}
Upload_Stage :: enum { Validate, Read, Put, Create, Part, Complete, Abort }
Upload_Effect :: enum { None, Session_Unknown, Commit_Unknown, Committed }
Upload_Abort :: enum { Unneeded, Succeeded, Failed, Unknown }
Upload_Failure :: struct {
    err: Error,
    stage: Upload_Stage,
    part_number: u32,
    status, attempts, retries: int,
    cancelled, source_changed, cleanup_failed: bool,
    effect: Upload_Effect,
    abort: Upload_Abort,
    abort_err: Error,
    abort_status: int,
}
default_upload_options :: proc() -> Upload_Options
plan_upload :: proc(size: Maybe(u64), opts: Upload_Options, max_upload: u64) -> (Upload_Plan, Error)
upload_file :: proc(c: ^Client, bucket, key, path: string, opts: Upload_Options) -> (Put_Result, Upload_Failure)
upload_reader :: proc(c: ^Client, bucket, key: string, reader: Upload_Reader, opts: Upload_Options) -> (Put_Result, Upload_Failure)
```

Defaults are 8 MiB for both sizes, eight send slots, 64 MiB payload budget, absent content type and nil cancellation. Use the constructor. Zero threshold is meaningful. `nil` size means unknown reader length, distinct from a known empty file. `max_upload` is the resolved positive client per-request cap, normally 16 MiB. Calls recompute plans internally. No caller-provided plan can bypass validation.

A zero failure means success. Destroy the owned result once with `put_result_destroy(&result, c.allocator)`. Any failure returns a zero result. Failure is value-only, with the first primary stage, 1-based part number or zero, final HTTP status or zero and counters for that logical operation. Use existing error mapping, with `.Invalid_Input` plus the appropriate flag for cooperative cancellation or detected source change, `.File_Io` for source I/O and `.Limit` for exceeded budgets. Abort details never replace the primary error. Do not retain raw server strings, identifiers, headers, paths or credentials.

## Reviewed invariants

### 1. Authorization precedes source access

Require an initialized signed client, write capability, valid target, safe optional content type, valid callbacks and static options before opening a path, reading or sending. Recheck write on every exchange including abort. Both Rust operations map to `.Write`. DELETE with an upload ID is session cleanup and requires no object-delete capability. Never invoke object DELETE. Use the existing `.Put_Object` operation for the internal write gate with separate upload stages. Reject anonymous mode for these new calls. Bind all requests to the original client, endpoint, region, bucket and key. No credential discovery, cross-client session reuse, redirects or downgrade. Keep TLS policy and explicit loopback-only HTTP opt-in.

### 2. The plan bounds every allocation and part

Let P be configured part size, T threshold, M = 10,000 and B payload budget. Require 5 MiB ≤ P ≤ 5 GiB, 1 ≤ concurrency ≤ 64 and B > 0. Reject invalid values even for an empty input. Require T ≤ 5 GiB and for readers T ≤ P. Use checked u64 operations, platform int conversions and division before multiplication. For positive d, ceil(n/d) is n/d plus one exactly when n%d is nonzero. Never form n+d−1.

* Known S ≤ T selects Single, count zero, one slot and T bytes of capacity for possible growth. Require T ≤ min(B, max_upload). A separate one-byte probe needs no T+1 allocation.
* Known S > T selects Multipart. Set D = max(P, ceil(S/M)), N = ceil(S/D). Reject D > 5 GiB, D > max_upload or N outside 1..M. Allocate at most W = min(concurrency, N) slots. Require D ≤ B/W. Report D, N, W and W×D. For i in 1..N, offset = (i−1)×D and length = min(D, S−offset). Check offset before subtraction. The intervals exactly partition [0,S), all nonfinal lengths equal D and the last is in 1..D. Reject an impossible size before Create.
* Unknown length selects Probe, count zero until EOF, D = P, one slot and D bytes. Require D ≤ min(B, max_upload). Input is bounded by M×D plus at most one excess byte. A full last part needs EOF evidence. No request numbered M+1 exists.

Single reports P in the part-size field. A rejected plan is zero. No implicit reduction of requested parallelism for insufficient memory. B covers live payload capacity including filling, queued and retrying slots. Separately allow one probe byte, fixed read/hash state, W bounded HTTP exchanges with client limits, and O(M) records. Cap retained wire tags in aggregate at `s3xml.MAX_BYTES`, response XML at min(client response cap, codec cap), error responses at `ERROR_BODY_CAP` and serialized completion at min(codec cap, max_upload). Charge escaped size and markup before sending. Reject overflow, oversized targets and allocation failure. Never allocate from an untrusted count or buffer a whole multipart source.

### 3. Each logical byte contributes once

**Files.** Open one regular file, get length from that handle and never reopen by path. For Single read through EOF up to T, probing one more byte at T. Report actual bytes even if shorter or longer than metadata within T. Reject growth beyond T before PUT. For Multipart create first, fill each planned extent exactly, fail on premature EOF, drain workers and probe one extra byte before completion. Recheck handle length for shrinkage after buffering. Close the owned file once before committing, treating a close failure as fatal. A pathname replacement cannot switch the handle. Same-length edits and mutations after the last check cannot be ruled out.

**Readers.** Borrow the reader without closing, seeking or replaying it. Offer nonempty slices of at most 64 KiB and no more than the remaining phase capacity. Accept short reads, consume final bytes returned with EOF, never read again after EOF. Reject negative or excessive counts and zero without EOF. A nonzero error fails the call. Fill to T or EOF. At T probe one byte unless EOF is known. EOF with no extra byte selects Single, including empty at T=0. Otherwise issue Create at exactly T+1 consumed bytes. Append the extra byte if space remains or carry it into the next slot when T=D. Honor EOF attached to carry. Fill, send, acknowledge and reuse one slot. Send no empty part. A short part requires EOF. At M full parts reject pending carry or a positive probe and abort. Never silently truncate.

**Digest and workers.** The producer alone updates incremental SHA-256 and a checked byte count in source order once per accepted payload slice. Include carry once and exclude excess probes. Compute each signed body digest separately. A retry reuses immutable bytes. A slot stays reserved until its attempt chain and response handling finish. Use bounded, joined workers for file parts with a single owner of controller state. Publish acknowledgements by number, reject duplicates or unissued numbers, and assemble ascending contiguous records only after EOF, all successes and zero outstanding work. No per-part hash concatenation.

### 4. Wire identity and completion evidence

Build the object URI once with `build_target` and nil list query. Append only the following fixed query forms. Feed the same escaped URI to signer and HTTP. Reuse `Request_Spec`, `Gate` and a package-private single-attempt bridge to `run` with replay disabled. Expose transport entry separately from attempt count since clock and signing can fail before dispatch. Keep existing callers unchanged. Validate and sign a supplied content type on Single and Create only. Omit it when absent. Sign the exact body SHA-256 including empty bodies, refresh time and scope each attempt and use the client's session token when present.

| Stage | Method and query | Required evidence after full HTTP framing |
| --- | --- | --- |
| Single | PUT without query | 200, existing tolerant PUT tag handling |
| Create | POST `uploads=` | 200 and `s3xml.parse_create_multipart` success with matching Bucket and Key and one usable UploadId |
| Part | PUT `partNumber=i&uploadId=E` | 200 and exactly one case-insensitive ETag header, strong, quoted, nonempty and XML-safe after outer OWS removal |
| Complete | POST `uploadId=E` | 200 and `s3xml.parse_complete_multipart` success with one strong quoted nonempty ETag, matching nonempty bucket/key echoes if supplied |
| Abort | DELETE `uploadId=E` | 204 or 200 with empty body, otherwise record cleanup failure or uncertainty |

Treat the decoded ID as opaque UTF-8. Reject empty, whitespace-only, control-bearing or unusably long values. Preserve meaningful spaces and literal percent sequences. Encode bytes once with `sigv4.encode_into` and slash preservation disabled. Check the longest part target before scheduling. Never use Location or echoed identity for routing. Arm cleanup as soon as a trustworthy ID is obtained, retaining decoded backing through cleanup so later allocation failure cannot discard it. If Create might have succeeded without a trustworthy ID, report Session_Unknown. Never guess an ID.

Keep the complete quoted part header value. Pass ordered `s3xml.Completed_Part` values to `encode_complete_multipart_request` for exactly one layer of XML escaping. The codec does not check ordering or uniqueness. Check those in the controller. Return the final opaque object tag without quotes. Ignore Location. A 200 root Error is a service failure even with an ETag header. A wrong root, missing, empty, duplicate, weak or malformed tag, synthetic codec InvalidResponse, truncated body or unexpected success status cannot establish success.

### 5. Retry, cancellation and cleanup have one owner

The production controller authorizes each read, dispatch, retry, join, completion and cleanup. The I/O driver reports observed outcomes. Terminal states absorb further events. A valid completion requires an armed session, EOF, contiguous acknowledgements, no failure or cancellation and no live worker. A confirmed commit disarms abort immediately, even if local output ownership later fails. Report Committed with that local error. Never claim rollback.

* Use one retry counter per logical request, shared across transport, status and embedded errors. At most R retries after the initial attempt, using client R and `backoff_ms` starting at index zero. No nested retry loops or unchecked R+1 arithmetic. Never retry policy, TLS validation, redirects, authentication denial, 304, 412, validation, cancellation or resource failures.
* Retry Part on transient transport or retryable status/code using exactly the same session, number, bytes and digest. For Create, Single and Complete retry only a definitive, fully received retryable service rejection, including a well-formed 200 Error on Complete with `retryable_code`. A bare gateway failure, disconnect, timeout or unparseable success after dispatch can hide a remote effect. Stop without blind replay. Report Session_Unknown for Create or Commit_Unknown for Single/Complete. A known pre-dispatch local failure has no remote effect. Preserve ambiguity across cleanup.
* Poll cancellation before source access, between reads, before dispatch, around backoff, while draining and before Complete. Stop new work on the first observed fatal outcome. Signal workers to stop retries, join all, and retain the first cause. Resolve an in-flight Create or commit response before deciding cleanup. A proven commit wins over late cancellation. Blocking reads and exchanges must return before cancellation can finish.
* On every unsuccessful path with an armed ID, including uncertain completion, attempt one best-effort signed abort after joining. Ignore caller cancellation for this bounded cleanup. No abort retry, no abort after confirmed commit, no Complete after abort. Record Failed for local failure or explicit rejection and Unknown for lost cleanup evidence. Set cleanup_failed for either or a secondary local cleanup error. Even successful abort cannot disprove a prior commit or guarantee reclamation of remote in-flight parts.

### 6. Ownership and isolation

Caller keeps client, options, strings, reader and hook state live and stable through return. The coordinator alone calls reader and cancellation callbacks. Parallel transport, clock, sleep hooks and the shared allocator must be thread-safe when W > 1. Workers borrow immutable client state, target and slot bytes, own attempt-local gates, responses and failure details, and transfer only copied tags and sanitized outcomes. No global credentials or worker destruction of the client. Release signed heads, HTTP responses, XML outcomes/backings, targets, buffers and worker resources exactly once on every exit. Copy retained values before releasing their backing. Use defer at acquisition and explicit ownership transfer. No work survives return.

### Round 2 amendments (clarifications of invariants 1, 4 and 5; the frozen public declarations are unchanged)

* **Post-commit local failure.** The controller has an explicit `Commit_Local` event for a proven Complete or Single PUT whose local result cannot be retained (allocation). The result is a failure with `effect = Committed`, the local error, `abort = Unneeded`, no abort request and a zero result. `Committed` together with a failure is legal only in that terminal shape.
* **A 200 Create arms the session.** Once a trustworthy id and its cleanup URI exist, any later local problem (for example, the longest part target does not fit) is a local failure of an armed session, cleaned up by one abort. It is never reported as a failure with no remote effect.
* **Every exchange is gated.** The single-attempt bridge rechecks signed mode, credentials and the write capability before the clock, signer or transport on every attempt, including parts, Complete and the abort. Cleanup is only sent for an armed, validated session while the controller is aborting.
* **Cancellation.** The hook is polled before the source is opened, again before any buffer is allocated, between the probe and the first request, before each retry is authorized and after each retry sleep. A cancellation observed while idle (after a definitive rejection) stops before the next attempt for Create, Single **and Complete**; a cancellation recorded while an exchange is pending lets that exchange resolve and only a proven commit wins. A part worker never sends another attempt after the upload has failed or been cancelled, even if it was asleep.
* **Drain before the final source check.** The growth probe and the handle length recheck run after all workers are idle. An I/O error of the handle check is a source I/O failure, not a detected source change.
* **Lost cleanup evidence** (framing, length, limit or allocation failure after the abort was dispatched) is `Unknown`, never `Failed`.
* **Package-private internals.** Only the frozen declarations and what the replay driver imports (`ceil_div`, controller types and procedures) are exported; reduced limits stay private.

### Create-only uploads and progress (additive, off by default)

* `Upload_Options` ends with `create_only`, `progress` and `progress_user`, and `Upload_Failure` with `refusal`. The declarations above are otherwise unchanged. Without `create_only` every request, error and effect is as before.
* **Condition.** The single PUT and Complete carry a signed `if-none-match: *` in every attempt. Create, parts and the abort never do. A complete answer that refuses the condition is final, also a 501 with `NotImplemented`, and leads to the one abort.
* **Effect.** With `create_only` the controller adds up the replies to the committing request with the proved `effect.add`. A temporary error may hide a commit, so a later failure, refusal or idle cancel says `Commit_Unknown`.
* **Progress.** `Ctl.acked_bytes` is the length of all acknowledged parts, each counted once. The coordinator reports it with no lock held and stays silent once a failure or a cancel was seen.

See [the design](../../../docs/migration/soko-create-only-upload.md) for the table of refusals and the limits.

## Verification contract

**Standalone Lean** in `Upload.lean` must prove ceiling division and its minimal upper bound, D and N feasibility through M×5 GiB, rejection above that limit, interval adjacency, exact total, positive final length and nonfinal bounds. Prove W×D ≤ B iff D ≤ B/W for W > 0, and that filling plus a one-byte carry preserves the input prefix and detects excess at M without issuing M+1. Use natural numbers with u64 and int fit obligations, no sorry, admits, new axioms or runtime bindings. Mirror boundary vectors in Odin. This excludes cryptography, XML, scheduling and OS behavior.

**Quint** in `upload.qnt` models small positive capacities, two worker slots, out-of-order replies, retry depletion, EOF/carry, source failure, cancellation, ambiguous exchanges and abort outcomes. Record `op = "init"` initially and all action inputs in each post-state. Define `safe` independently from transition guards using issued and acknowledged sets, byte counts, slot and retry bounds, authorization, ownership and terminal effects from invariants 1–6. Include reachable `single_run`, `carry_run`, `reverse_run`, `cap_run`, `overflow_run`, `denied_run`, `changed_run`, `retry_run`, `exhausted_run`, `cancel_run`, `lost_create_run`, `lost_complete_run` and `abort_failed_run`. Sampling checks finite histories only.

**Replay** in `multipart/replay` imports the same controller used by both public upload paths. Decode initial inputs and subsequent events only. Compare phase, next command, counters, bytes, carry, slot ownership, issued and acknowledged identities, retries, cancellation, session, cleanup, primary cause and effect after initialization and every action. Recompute safety independently. Reject malformed inputs and deliberately corrupted expected states. Copy borrowed trace data before retaining it. Keep seed and ITF under `.raven`, shrink deterministic divergences with the compiled runner and replay before and after correction. Only a confirmed minimized regression belongs under target tests.

## Offline acceptance matrix

| Case | Stimulus and required observation |
| --- | --- |
| Preflight | Denied write, delete-only, anonymous, invalid key, injected header, nil reader, concurrency 0/65, P below minimum or above maximum, T>P for reader, 1 GiB threshold with 8 MiB reader part, insufficient B. No reads or sends. Write alone permits abort. |
| Arithmetic | 0, T±1, T, P±1, 10,000×P and +1, 10,000×5 GiB and +1, max u64, W×D budget ±1, per-request cap, 1/64 slots. Verify auto-growth, exact offsets and rejection without large allocations. |
| Reader | Private reduced limits D=64, M=3 only in tests. T=0/32/64, lengths 0/1/31/32/33/64/65/128/192/193. Verify T+1 at Create, carry, byte-for-byte reconstruction, exact cap success, no fourth PUT and one abort on excess. Repeat with short reads, EOF with data, zero progress and failure at byte 80. |
| File | Empty, shrink or growth within T, growth beyond T, replacement by rename, truncate or append after part 1 with W=1. Assert actual single digest, no multipart completion on detected change, one close and correct abort. |
| Bukko and parallelism | `documents/cc/source.epub`, `application/epub+zip`, T=1024, P=5 MiB, concurrency 2, bytes i mod 253 over P+4097. Require two parts and final opaque tag ending -2. Also 2P+77 with 1/4 slots, force reverse replies and stalled workers. Measure overlap, peak slots, memory, ordered XML, digest and no live workers. |
| Independent signed transport | Exercise public calls with synthetic credentials and fixed clock through `Hooks.transport`. Independently reconstruct canonical requests and HMACs with core primitives or fixed independently derived vectors. Check method, host with port, base path, both addressing modes, binary body hashes, token, region/date across midnight, content type, empty-body hashes and XML bytes. Interleave two clients with distinct scopes. No production signer as oracle. |
| Opaque IDs and XML | Decoded `a+/=%2F& ?#` becomes `a%2B%2F%3D%252F%26%20%3F%23` for every stage. Reject mismatched Create echoes, missing ID and controls. Quoted tag containing ampersand, angle brackets and apostrophe round-trips once. Reject missing, duplicate, weak or malformed tags, oversized XML and invalid ordering. |
| Commit evidence | Valid minimal and full results, leading whitespace, wrong root, empty body, 204, duplicate ETag, unquoted tag, malformed XML, 200 Error with InternalError then success, permanent Error and exhaustion. R=1 gives at most two Complete attempts then one abort on definitive failure. |
| Retry and ambiguity | Part disconnect then 503 then success with identical bytes and fresh signatures. Mixed embedded and HTTP errors share one budget. No replay on TLS, 403, redirect, lost Create, lost PUT or lost Complete. Check separate unknown effects, exact abort target and no false success. |
| Cancellation and lifetime | Cancel before read, during fill, retry sleep, active sends and pending commit. Inject allocation, close, read, signing and abort failures, lost abort and late success. Assert join before DELETE, primary cause retention, no secret echoes, no leaked descriptors or allocations, and output lifetime after response destruction. |
| Coordinator loopback | Independently verify signed Single, Create, Part, Complete and Abort against a foreground synthetic loopback fixture using actual HTTP. Exercise encoded IDs, exact payloads, split/truncated responses and 200 Error. Explicit loopback permission only. |

## Bytes in memory

`upload_bytes` is a third source beside the file and the reader. Its size is known, nothing is read and nothing can change, so the controller has `needs_check = false` and the last dispatch verifies. The slots borrow the caller's memory. See [the design](../../../docs/migration/soko-upload-bytes.md).

## Gaps and deliberate differences

Rust clamps small parts and file concurrency and exposes reduced reader limits. Production rejects invalid settings and keeps reduced limits private. File auto-sizing remains subject to client and memory caps. The new synchronous procedures combine Rust output variants and also report reader digests. Signed-only calls, identity checks, strict quoted tags and conservative retries tighten Rust behavior. In particular the bare `complete` tag in the Rust reader mock must be quoted for positive Odin fixtures. Existing XML decoding collapses absent and empty optional completion echoes. No general schema validation, credential refresh, resume, crash cleanup, atomic file snapshot, immediate interruption of blocking callbacks or exactly-once guarantee. A lost Create can leave a session without a usable ID.

## Planned foreground checks

Run from the repository root with installed tools offline after the corresponding sources exist. Use a fresh evidence directory under `.raven`. For each command redirect combined output to its own complete log and record command, absolute log path and final exit status after process exit. Missing or partial logs are unverified. No background processes.

```sh
mise run test:multipart
mise run test:storage
mise exec -- bin/raven verify odin/s3/multipart
```

The coordinator additionally runs `mise run test` and records the independent loopback command and evidence. No suite run is assigned to this design step.
