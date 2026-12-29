# S3 client: extra certificate authorities and parallel downloads

Status: implemented. `mise run --jobs 2 verify:soko-s3` runs the native tests of
`odin/s3` and four loopback TLS cases. This is the plan of that slice: the baseline and
the instructions describe the code before it. [implementation.md](../../odin/s3/implementation.md)
describes the present code.

## Baseline at the start of the slice

| Fact | Where |
|---|---|
| A non-empty CA setting is refused as `Unsupported`; the two config fields exist. | `odin/s3/client.odin:93`, `odin/s3/types.odin:176-179` |
| The HTTP client already takes a trust store: `net_dialer(store)` with `perform_with`. | `vendor/odin-http-client/odin/http/net_dialer.odin`, `perform.odin` |
| A store **replaces** the system roots; nil means system. Passing the bundle as the store would drop them. | `core:crypto/cert_store` (`verify`, `doc.odin`) |
| `download_file` is one HEAD plus one GET with If-Match, stage file, fsync, rename. | `odin/s3/client.odin` "GET file", `files.odin` |
| `run_once` makes one attempt but refuses anonymous clients. | `odin/s3/client.odin`, `run_once` |
| A file sink cannot be cancelled; a stream sink can (`Stream_Action.Stop`). | `http/types.odin`, `exchange.odin` |
| Bukko refuses `custom_ca_path` and `parallel_ranges`, calls `download_file` with `{}`, and has an exhaustive `switch` over `s3.Error`. | Bukko `odin/storage/store.odin:251`, `:405`, `:893` |

The last row means that a new `Error` member would break Bukko. **No enum member is added.**
The Rust client (`download.rs`, `transport.rs` before `6d85972`) used 4 MiB parts, parallel above 8 MiB, 8 workers (1 to 64), system roots plus the PEM. It restarted when the ETag changed; here a change ends the transfer unless the caller allows [restarts](soko-download-restart.md).

## User journey
A user with a private S3 server names its CA file; the reader connects, and public servers still work. A large book arrives over several connections. The old file stays until the new one is complete. Cancel, a changed object or a wrong digest leaves the old file and no stage file.

## Part 1: extra trust
`Config.ca_cert_pem` and `ca_cert_path` become `Maybe(string)` (assigning a string still compiles). nil is "not set"; a set but empty value is a broken bundle.
- Both set: `Invalid_Input`. Path unreadable or not a regular file: `File_Io`. Above `CA_BUNDLE_MAX` (4 MiB): `Limit`. No memory: `Allocation`.
- Broken bundle: `Invalid_Input`. Every block must be a `CERTIFICATE` that decodes and parses, there must be at least one, and the text must hold exactly as many `-----BEGIN ` and as many `-----END ` as decoded blocks. The count is needed because `pem.decode` skips a damaged BEGIN line. Text between blocks is allowed.
- A refused bundle leaves the client zero. Nothing is sent.
- Each connection is accepted by one complete verification (chain, dates, host name): against the bundle, or against the system. `trust_dial` dials with the bundle first. Only on `.Tls_Validation` in phase `.Handshake` does it dial again with the system roots (nil store). Any other failure is returned. No request byte is sent on a refused connection. Certificate checks are never skipped.
- Both dials share one budget: the second gets what is left of `connect` and `request`, and its `Conn.start` is set to the first start. Nothing left: `.Timeout`.
- Known limit: a public endpoint costs an extra handshake when a bundle is set. A certificate the system rejects is accepted if it chains to the bundle; that is what the user asked for.

```odin
CA_BUNDLE_MAX :: 4 << 20
// Lets a caller name the bundle as the cause before client_init. Retains nothing.
ca_bundle_check :: proc(pem, path: Maybe(string), allocator := context.allocator) -> Error
```

`Client.trust: ^Trust` (new last field) is heap allocated by `client_init`, immutable afterwards, shared by worker threads, freed by
`client_destroy`. A pointer keeps its address stable when a `Client` value moves. An injected `Hooks.transport` bypasses it, but the bundle is still checked.

## Part 2: parallel download

```odin
DEFAULT_PART_SIZE :: u64(4 << 20);  MIN_PART_SIZE :: u64(64 << 10);  MAX_PART_SIZE :: u64(1 << 30)
DEFAULT_PARALLEL_ABOVE :: u64(8 << 20);  DEFAULT_DOWNLOAD_WORKERS :: 8;  MAX_DOWNLOAD_WORKERS :: 64

Parallel_Options :: struct {
	if_none_match:   Maybe(string),
	max_bytes:       u64, // zero: no cap
	part_size:       u64, // zero: default
	parallel_above:  u64, // zero: default; longer objects use parts
	workers:         int, // zero: default
	expected_sha256: Maybe(string), // 64 lowercase hex digits
	cancel:          Upload_Cancel, // called only on the calling thread
	cancel_user:     rawptr,
}
Parallel_Result :: struct {
	meta:       Object_Meta, // owned by the client allocator
	downloaded: u64,
	parts:      u64, // zero: single GET
	verified:   bool, // expected_sha256 was given and agreed
}
parallel_result_destroy :: proc(r: ^Parallel_Result, allocator: mem.Allocator)
download_file_parallel :: proc(c: ^Client, bucket, key, dest: string, opts: Parallel_Options = {}, fail: ^Failure = nil) -> (Parallel_Result, Error)
```

`Failure` gains, after `allocator`: `cancelled: bool`, `digest_mismatch: bool`, `part_number: u64` (1-based, zero when none).

1. Validate capability, options, destination, digest text and condition. A bad value is `Invalid_Input` (a bad condition `Invalid_Header`) and sends nothing. Poll cancel.
2. HEAD through `head_object`. A 304 gives `Not_Modified`. A missing length, missing ETag or weak ETag gives `Invalid_Response`, as today.
3. Apply `max_bytes` and the `i64` offset limit (`Limit`). Parts are used when `length > parallel_above && length > part_size`. Otherwise the present single GET runs, with the same requests on the wire.
4. Part `i` of `ceil(length / part_size)` covers `[i*part_size, min((i+1)*part_size, length))`. At most `min(workers, parts)` threads take the next index under a mutex, so each index is given out once.
5. Each part is a signed GET with `Range` and `If-Match`. The head must be 206 with the exact bounds, the pinned total and one strong equal ETag before a byte is written. The body goes to `pwrite` at the part's own offset. A retry writes the same range again.
6. Each part has its own retry budget (`Client.retries`), using `should_retry` and `backoff_ms`. The backoff sleeps in 50 ms slices and stops early.
7. The first failure or cancel is recorded once and stops all workers. The caller joins every thread before it returns or touches the stage.
8. Publish only if no failure or cancel is recorded, all parts are done, the received sum equals `length`, `fstat` gives `length`, and the digest agrees when one was given. Poll cancel a last time, then `stage_promote` (fsync, close, rename).

| End | `Error` | Extra |
|---|---|---|
| Object changed (412, other ETag) | `Precondition_Failed`; the request is never retried, the download only if `restarts` allows it | `part_number` |
| Object deleted / range refused | `Not_Found_Object` / `Invalid_Range` | `part_number` |
| Server ignores Range (200) | `Invalid_Response`; the caller may use `download_file` | `part_number` |
| Cancel | `Invalid_Input` | `cancelled` |
| Digest differs | `Invalid_Response` | `digest_mismatch` |
| Disk write fails | `File_Io` | `part_number` |
| No thread could start | `Allocation` | |

If only some threads start, those do the work. A failed stage removal sets `cleanup_failed` and keeps the first cause.

**Cancel delay.** The coordinator checks cancel about every 5 ms while workers are live. A worker observes stop at its next body chunk or backoff slice. Connect, TLS, silent reads and positional writes rely on the underlying call returning. The single GET checks cancel before each attempt and before publishing. An interruptible socket needs a vendor API.

**Ownership.** The group lives on the caller's stack until all threads are joined. Workers never touch `fail`; they copy code and request ID into fixed buffers. The stage has one owner, the caller. Client, strings and options are borrowed for the call.
**Callers must** give the client a thread-safe allocator and thread-safe hooks, as for `upload_file`, and pass a `Failure` to tell cancel from bad input.

## Boundaries and proof scope
The production code stays in the S3 package with its existing dependencies. Only POSIX file calls are added, so no Gekko gap. This slice had no Lean or Quint file. Since
then the partition and the scheduler are the proved package `odin/s3/parts`; see [parallel downloads](soko-parallel-download.md). No duplication between Emaki and Bukko was seen in this slice.

## Files
New: `trust.odin`, `parallel_plan.odin` (pure), `parallel.odin`, `trust_test.odin`, `parallel_test.odin` in `odin/s3/`; `tests/s3_tls/main.odin`, `tests/s3_tls/check.py`.
Changed in `odin/s3/`: `client.odin`, `types.odin`, `files.odin`, `sys_darwin.odin`, `client_test.odin`, `design.md`, `implementation.md`, `tests.md`.

## Instructions of the slice
1. Run `typecheck.py` using the prepared TLS sources before building. The slice task builds and runs its S3 package tests and fixture. The integration gate runs the existing cross-package checks.
2. `types.odin`: the two `Maybe(string)` fields with the new comment, and the three `Failure` fields.
3. `sys_darwin.odin`: add `sys_pwrite` and `O_NONBLOCK` (0x0004). `files.odin`: open the stage `O_RDWR` (the digest reads it back); add `stage_length`, `stage_sha256` (pread, 64 KiB buffer, EINTR, poll cancel every 1 MiB), `pwrite_all` and `read_bounded_file` (nonblocking open, regular file, size cap).
4. `trust.odin`: `Trust{store, allocator, dial}`, where `dial` is `http.net_dial` and tests replace it; `trust_create`, `trust_destroy`, `trust_dial`, `ca_bundle_check`. Use `pem.decode` and `cert_store.append_der` per block, not `append_pem`, which stops without telling skipped lines. A plain HTTP target goes straight to `dial(nil, ...)`.
5. `client.odin`, trust: replace line 93 by building `c.trust` as the last step of `client_init`, calling `client_destroy` on failure. `do_transport` uses `http.perform_with(req, http.Dialer{user = c.trust, dial = trust_dial}, c.allocator)` when `trust != nil`.
6. `client.odin`, one attempt: move the body of `run_once` below its signed check into `attempt_once`; `run_once` keeps that check and calls it. Add `rid`/`rid_n` to `Attempt_Info`. Add `max_response: u64` to `Request_Spec` (zero: client cap), so a part may exceed the memory cap as a file does today.
7. `client.odin`, gate: add `part: ^Part_Sink` to `Gate`. When set, compare the ETag before the total, so a changed object is always `Precondition_Failed`, and return `.Stream` with `limit = expected = length`. `classify_http` maps `http.Error.Cancelled` to `gate.reason` with kind `.Local`; today it would count as a retryable transport error.
8. `client.odin`, single GET: move steps 2 to 4 of `download_file` into package-private `download_single` with an optional check (digest, cancel). `download_file` passes none. Make `authorize`, `set_fail` and `condition_ok` package private.
9. `parallel_plan.odin`: `resolve_parallel_options`, `use_parts`. The partition is now `count` and `part` in `parts/parts.odin`.
10. `parallel.odin`: group, worker, coordinator (the worker and the join are in `part_group.odin` now). Start with `thread.create_and_start_with_poly_data` with a value job borrowing the coordinator’s group, a `// lifetime:` comment and a nil check. The stop flag is atomic everywhere; the rest is under the mutex. Add a package-private variant without the 64 KiB minimum for tests.
11. Tests as below. `test_config_validation` now expects `Invalid_Input` for the cut PEM; use a missing path inside the test directory for `File_Io`.
12. `odin/s3/design.md` invariant 1: replace "unsupported extra CA configuration" and state that bundle and system roots together are the fixed trust of a client.
13. Run the safety checker against the base commit. Put the mise lines, the vendor requests and the Bukko steps into the notes.

## Tests
The scripted server is mutex protected and serves a computed byte pattern by parsing `Range`. The expected file is computed from the pattern, not from the plan.
- Bundle: one and two certificates load; `""`, spaces, text only, cut block, bad base64, bad DER, damaged BEGIN before a good block, private key block and both fields set are refused; failing allocator at every step without a leak.
- `trust_dial` with a fake dialer: bundle accepted gives one dial; validation failure gives a second dial with nil store; timeout gives one dial; both refused gives `Tls_Validation`; the second budget is smaller and `start` is the first.
- TLS fixture (`tests/s3_tls`, loopback, certificates made by the helper in `tests/tls/check.py`): refused without bundle, accepted with it, refused with another CA, refused for a wrong host. The server asserts that refused cases carry no request.
- Bounds (now in `parts/parts_test.odin`), length 10, part 4: exactly `0-3`, `4-7`, `8-9`. Lengths 1 to 40 with parts 1 to 12 cover each byte once.
- Transfer: equal file, `If-Match` on every part, never more than `workers` requests at once, reversed completion order, anonymous client.
- Small object: two requests, no `Range`. `download_file` tests stay unchanged.
- One 503 and one cut body: only that part repeats. Exhausted retries, 412, other ETag with another total, 200, 404, wrong digest, cancel during a part and during backoff: old file kept, directory holds one entry, correct `Failure`.

Mutation controls, each applied alone to a private copy; the named test must fail:
- M1 drop the second dial in `trust_dial`: "second dial with nil store".
- M2 count any PEM result as valid when no block was found: "text only".
- M3 omit `If-Match` on parts: "`If-Match` on every part".
- M4 publish without the all-parts check, after one part failed: "exhausted retries".
- M5 write each part at offset 0: "equal file".

## Mise task
```toml
[tasks."verify:soko-s3"]
depends = ["build:port-raven", "build:tls"]
run = "python -B scripts/check-soko-s3.py"
```
`[tasks.test]` depends on `verify:soko-s3`. The task runs the package tests
with fatal memory diagnostics and the loopback probe concurrently. It selects
optimization modes through `scripts/check_modes.py`.

## Left open
- Vendor requests: a cancel handle on `http.Request` that shuts the socket down; a dialer that checks extra and system roots in one handshake; an error that separates an unknown authority from other certificate failures.
- Bukko adoption: map `custom_ca_path` and `parallel_ranges` in `store_open_s3`, with `ca_bundle_check` for a clear cause.
- Connection reuse, which needs the vendor's HTTP client too.

Done since: [checksum headers](soko-checksum-headers.md), and `client.odin` was split; the request machine is `machine.odin`.
