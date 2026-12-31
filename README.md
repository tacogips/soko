# Soko

Soko provides an Odin S3 client and a directory-backed object adapter for
macOS with Odin dev-2026-12. The transport uses Odin core networking, TLS,
certificate verification and cryptography. The server-side component is
a library that operates on a trusted directory. It does not bind a port.

## Packages

- [s3](odin/s3) implements bucket health checks, object HEAD, GET, PUT,
  DELETE, streamed and file transfers, uploads in parts, parallel downloads, byte ranges, a
  reader that joins nearby ranges, a directory that keeps answers, SHA-256 checksum headers,
  copy, batch delete and paged ListObjectsV2. It also makes, removes and lists buckets, and
  makes presigned URLs.
- [objectfs](odin/objectfs) reads and writes ordinary files under a scoped
  bucket, stages replacements next to their destination and lists by prefix.
- [sigv4](odin/sigv4), [http](vendor/odin-http-client/odin/http) and [s3xml](odin/s3xml) provide
  signing, transport and message codecs.

See [the storage round trip](tests/storage/main.odin) for an integration
example. Its dummy credentials and plaintext loopback opt-in are test-only.
Use HTTPS and supply credentials at the call site. Do not log signed URLs
or headers.

All tests run on loopback: nothing was ever sent to a real S3 service. The largest
object that they send in parts has 10 MiB and 5 bytes, and the largest that they
download has 20 MiB and 3 bytes. See [what is not
ported](ODIN-MIGRATION.md#not-ported) from the Rust client.

## Cancelling S3 requests

Set `client.cancel = &signal` before using the client, or call
`s3.client_with_cancel(&client, &signal)` and pass the address of that view
for one operation. Any thread can call `s3.cancel_request(&signal)`. Keep
the client and signal alive until the call returns and any reader opened
with them is closed. A signal stays requested, so use a fresh one for
the next operation. Destroying a view clears only the view.

The signal interrupts TCP connect, TLS handshake, blocking response reads
and retry waits. A cancelled request returns `Invalid_Input` with
`cancelled = true`. A completed answer or definitive verdict can stand
if it won the race. DNS lookup, TLS key generation and OS trust evaluation
observe cancellation when they return.

When both a signal and a cancellation callback are set, S3 checks the
signal first. S3 calls callbacks only on the calling thread at polling
points. A callback can interrupt requests on joined workers. Use a signal
to interrupt a request running on the calling thread itself.

A cancelled write may have reached S3. Check the failure's effect before
retrying it yourself. With a known multipart session, S3 sends one abort
using its own signal and connect, request and idle limits of at most five
seconds. Each read can renew the idle deadline. A lost completion answer
can still leave the commit unknown after a successful abort.

## Complete listings

`objectfs.object_list` and `object_list_ids` fail when a directory or entry
cannot be examined. An object that is listed but whose metadata read is
denied is left out and counted: in `List_Page.omitted`, or through the
optional `omitted` parameter of `object_list_ids`. Set `strict` to get
`Access_Denied` instead. A listing is not a snapshot of a changing directory.

`s3.list_all` returns the whole listing or an error with nothing in it. It
stops at four limits of the client: `max_pages`, `max_entries` (objects and
common prefixes together), `max_decoded_bytes` and `max_token_bytes`. Reaching
the page, entry or token limit too early gives `Page_Budget`. An answer larger
than `max_response_bytes`, or than what is left of the decoded bytes, gives
`Limit`, because the client stops reading it. A truncated page without a new
token is an error too. The client trusts the server's statement that a page is
the last one. See the [design and its limits](docs/migration/soko-page-walk.md).

## Parallel downloads

`s3.download_file_parallel` reads the length and ETag of an object with one
HEAD, then fetches it by parts of `part_size` bytes with up to `workers`
threads. Set `range` to fetch only those bytes; the file then holds exactly
the range, and `max_bytes`, `parallel_above` and `expected_sha256` speak
about it. What is not longer than `parallel_above` or one part is fetched by
one GET. The destination changes only after every part has arrived and the
length and the optional digest agree.

An object that changes during `s3.download_file` or `s3.download_file_parallel`
ends the call with `Precondition_Failed`, and the old file stays. Set `restarts`
(up to 100) to let the call begin again with the new object that many times.
Each new round starts with a HEAD and an empty file and decides the range and
the limits again, so a call may transfer up to `restarts + 1` times the size.
The results and `Failure` count the rounds that were needed. See the
[design and its limits](docs/migration/soko-download-restart.md).

Set `resume` to keep the parts of a parallel download that fails or is killed.
They lie in two hidden files beside the destination, `.soko-s3-part-<hash>` and
the same name with `.table`. The next call with the same destination, object,
range and part size reads them again, checks a hash for each part and fetches
only what is missing. `Failure.resumable` says that parts were left, and
`Parallel_Result.reused` how many bytes were not fetched. Call
`s3.download_discard` to give a download up; nothing else removes the files of a
download that is not repeated. If another call is using the files, or they are
not private files of the same user, the call goes on without them. See the
[design and its limits](docs/migration/soko-resume-download.md).

The client's allocator and its hooks must be safe to use from several threads.
The `cancel` callback runs on the calling thread and can stop in-flight
range workers when polled. See the [parallel download design](docs/migration/soko-parallel-download.md).

## Uploads in parts

`s3.upload_file`, `s3.upload_bytes` and `s3.upload_reader` send a small source with
one PUT and a larger one in parts. A file and bytes go up with several parts at the same
time, a reader with one after the other. `upload_bytes` sends pieces of your memory
without a copy, so it ignores `max_buffer_bytes`. Do not change the bytes before it
returns: a change is not detected.

```odin
opts := s3.default_upload_options() // parts of 8 MiB, at most 8 at the same time
opts.create_only = true
r, f := s3.upload_bytes(&c, bucket, key, data, opts)
defer s3.put_result_destroy(&r, c.allocator)
if f.err != .None { report(f.err, f.refusal, f.effect) }
```

See the [design and its limits](docs/migration/soko-upload-bytes.md). Set `create_only` in `Upload_Options` to make an object
only if none is there. The request that makes the object, the PUT or the
completion, then carries `If-None-Match: *`, also when it is repeated.
`Upload_Failure` reports two facts:

- `refusal` says why the server refused: `Exists` (`Precondition_Failed`),
  `Conflict` (another write was in progress) or `Unsupported`.
- `effect` says what this call may have done. `Exists` with `None` means that
  the object is somebody else's. `Exists` with `Commit_Unknown` means that an
  earlier attempt of the same call may have made it: compare the bytes.

The condition is only as good as the server. One that ignores it answers 200
and replaces the object, and the client cannot see that. The former Rust server
of Soko ignores it on the completion. The refusal comes at the end, after all
parts were sent. See the [design and its limits](docs/migration/soko-create-only-upload.md).

## Progress

Set `progress` and `progress_user` in `Upload_Options` or `Parallel_Options`.
The hook gets the bytes that are safe on the other side, and the total, which
is nil until the end of a reader was seen. The count rises from call to call,
also across `restarts`, so there is at most one call for each part. The hook
runs on the thread that made the call, with no lock held. `done == total` is
not success: the completion, the digest check and the rename follow.

## Failed writes

A PUT, a DELETE, a copy, a batch delete or a bucket call can fail after the server
has done the work, for example when only the answer is lost. `s3.Failure.effect` says what the call may
have done to the object: `None` (nothing), `Unknown` (perhaps) or
`Committed` (the server accepted the write, although the call failed).
With `Unknown` or `Committed`, a "precondition failed" or "not found" answer
may be the result of an earlier attempt of the same call.

`put_object_file` refuses a file that changes while it is copied, with
`File_Io` and `Failure.source_changed`, and sends nothing. See the
[design and its limits](docs/migration/soko-write-effect.md).

## Copy and batch delete

`s3.copy_object` copies an object on the server, also between buckets of one
endpoint. It needs the capabilities `Read` and `Write`. Set `source_if_match` to
copy only a known version of the source. The server may answer 200 before the
copy has ended, so only a whole `CopyObjectResult` counts as success. A copy
must end within `request_timeout`, and S3 copies at most 5 GB in one request.

`s3.delete_objects` deletes up to 1000 keys with one request. Its report has one
line for each key, in the order of the call: `Deleted`, `Failed` with a code, or
`Unclear`. The error is `None` only when the server confirmed every key. The
report is there **also when the call returns an error**, whenever the server sent
a list, so always call `s3.delete_report_destroy`. The codes in it are borrowed.
See the [design and its limits](docs/migration/soko-copy-and-batch-delete.md).

## Streaming downloads

`s3.get_object_stream` hands the body to your procedure while it arrives, so an
object of any size needs little memory. `open` is called once, before the first
bytes, with the metadata; `chunk` gets the bytes in order. Both may stop the call,
which then ends with `Invalid_Input` and `Failure.cancelled`.

**Bytes that you got are not yet a success.** Only the return value is: the
connection can break after any byte. The client repeats a request only until you
heard about the object. After that it reports the error, and `Failure.delivered`
says how many bytes you got. To go on, ask for the rest of the same object:

```odin
open :: proc(user: rawptr, head: ^s3.Stream_Head) -> s3.Stream_Action {
	mine := (^Mine)(user)
	delete(mine.quoted) // a second call opens again
	// Copy what you need: head ends with the call. Go on only with a strong ETag.
	mine.first = head.first
	mine.quoted = strings.concatenate({"\"", head.meta.etag, "\""})
	return .Continue
}

r, e := s3.get_object_stream(&c, bucket, key, {&mine, open, chunk}, {}, &f)
if e == .Unavailable && f.delivered > 0 {
	rest := s3.Range_Spec{kind = .Open, first = mine.first + f.delivered}
	tag := strings.clone(mine.quoted) // open replaces the old one
	defer delete(tag)
	r, e = s3.get_object_stream(&c, bucket, key, {&mine, open, chunk}, {range = rest, if_match = tag}, &f)
}
defer s3.stream_result_destroy(&r, c.allocator)
```

If the object was replaced in the meantime, the second call gives
`Precondition_Failed` and no bytes. If the connection broke after the last byte,
it gives `Invalid_Range`, because nothing is left; compare `f.delivered` with
`head.length` first. For a closed range keep its `last`.

Time spent in your procedures counts against `idle_timeout`: a slow one ends the
call with `Unavailable`. A silent connection is not interrupted by `Stop`, which is
seen when bytes arrive. `max_response_bytes` does not apply; set `max_bytes` for a
limit. See the [design and its limits](docs/migration/soko-stream-get.md).

## Reading pieces of an object

`s3.reader_open` sends one HEAD and pins the object that it finds. After that
`read_ranges` gets many small ranges with few requests: ranges that lie close
together share one, and up to `workers` requests run at the same time.

```odin
r: s3.Reader
if s3.reader_open(&r, &c, bucket, key, {}, &f) != .None { return }
defer s3.reader_close(&r)

footer, e := s3.prefetch_tail(&r, 64 << 10, &f) // a view, valid until reader_close
got, re := s3.read_ranges(&r, {{offset = 0, length = 512}, {offset = 4096, length = 100}}, &f)
defer s3.ranges_destroy(&got) // ends every slice of got.data
if e == .None && re == .None { use(footer, got.data[0], got.data[1]) }
```

You get every range whole or an error with nothing in it. If the object was
replaced, a call that needs a request gives `Precondition_Failed`; open a new
reader. A range that does not end inside the object is `Invalid_Range`. The slices
may share bytes, so do not write to them. `read_range` gives one range that you own;
it looks in the kept tail first.

Joining also fetches bytes that you did not ask for. `gap` (64 KiB), `max_span`
(8 MiB) and `max_extra` (256 KiB) limit this. `max_bytes` (64 MiB) limits what one
call fetches; above it the call gives `Limit` and sends nothing. The client must
outlive the reader and stay where it is. With more than one worker its allocator and
hooks must allow concurrent use. A client signal also reaches the HEAD
and the range requests of the reader. See the [pinned reader design](docs/migration/soko-pinned-reader.md).

## Keeping answers in a directory

`s3.get_object_cached` is `get_object_bytes` with a directory. It asks the server on
every call. If the object is still the same, the server sends no body and you get the
bytes from the directory.

```odin
k: s3.Cache
if s3.cache_open(&k, dir, {scope = "covers"}) != .None { return }
defer s3.cache_close(&k) // removes no file

r, e := s3.get_object_cached(&c, &k, bucket, key, {}, &f)
defer s3.cached_result_destroy(&r, c.allocator)
if e == .None { use(r.data, r.hit) }
```

A problem with the directory never makes the call fail. `trouble` tells you about it, and
the bytes come from the server. Without the server you get no bytes, whatever the directory
holds. `meta` of a hit is that of the answer that brought the bytes.

The directory must be yours, and nobody else may write in it; a new one gets mode 0700.
The stored bodies are not encrypted. Only answers with a strong ETag and at most
`max_entry` bytes (64 MiB) are stored. Nothing is ever removed on its own: call
`cache_clear`. Another endpoint, key, range, access key, session token or `scope` has its
own entry, so a new session token starts anew. See the
[design and its limits](docs/migration/soko-local-cache.md).

## A SHA-256 that the server keeps

With `checksum` a PUT also sends the SHA-256 of the bytes as `x-amz-checksum-sha256`. The
server compares it and keeps it with the object. A later read with `checksum` compares the
bytes with it, also in another program that never knew the hash.

```odin
p, e := s3.put_object_file(&c, bucket, key, path, fail = &f, checksum = true)
defer s3.put_result_destroy(&p, c.allocator)
if e == .None && !p.checksum_confirmed { warn("the server did not state the value") }

r, de := s3.download_file(&c, bucket, key, dest, {checksum = true}, &f)
defer s3.download_result_destroy(&r, c.allocator)
if de == .None && r.checksum != .Verified { warn("nothing was compared", r.checksum) }
```

Other bytes than the stated ones are an `Invalid_Response` with `digest_mismatch`: you get no
bytes, and an existing file stays. **A success alone does not mean that something was compared.** Read
`checksum` of the result: `None_Sent` says that the server stated no SHA-256, `Not_Whole` that
its value is not one of the whole object, as after an upload in parts. The option exists for
`put_object_bytes`, `put_object_file`, `get_object_bytes`, `download_file` and
`download_file_parallel`. With a range it does nothing (`Not_Checked`). A file is read once more
before it is published. See the [design and its limits](docs/migration/soko-checksum-headers.md).

## Presigned URLs

`s3.presign_object` returns a URL with which any program can make one kind of
request (`Get`, `Head`, `Put` or `Delete`) for one object, for 1 to 604800
seconds. It sends nothing. The client needs the capability of that operation and
must sign. Release the URL with `delete(url, c.allocator)`.

**The URL is a password.** Whoever has it can use it until it expires. There
is no call to withdraw it. It holds the session token, if there is one, and stops
working when that token expires. Do not write it to a log. A URL for `Put` lets its
holder store any bytes, also over an existing object, because only the host is
signed. Avoid keys with a segment `.` or `..`: most programs shorten such a path,
and the server then refuses the signature.

## Buckets

`s3.create_bucket` and `s3.delete_bucket` need the capability `Admin`, which is
**not** in `ALL_CAPABILITIES`, `default_config` or a nil set. Set `capabilities` to
`s3.ALL_CAPABILITIES + {.Admin}`. `s3.list_buckets` needs `List`.

A bucket that is there already gives `Http_Error` with status 409, also when it is
yours. `Failure.code` says which: `BucketAlreadyOwnedByYou` or
`BucketAlreadyExists`. With `Failure.effect` `Unknown`, an earlier attempt of the
same call may have made it; with `None`, this call did not. In the same way
`Not_Found_Bucket` with `Unknown` may be the result of your own removal. A bucket
with objects gives the code `BucketNotEmpty`.

`create_bucket` sends no location, so Amazon accepts it only in `us-east-1`.
`list_buckets` returns the whole list or an error: a list that the server calls
incomplete is `Page_Budget`. See the
[design and its limits](docs/migration/soko-presign-and-buckets.md).

## Durable file publication

Set `durable = true` on S3 download options or pass it to objectfs
`store_open`. A durable replacement syncs the staged data and ancestor
directories, renames the file, then syncs its parent. S3 reports
`Failure.published` if the rename succeeded before a later error. Objectfs
reports the corresponding `Write_State.Published` through an optional output
parameter. The default uses ordinary atomic publication. See the
[durability contract](docs/migration/soko-durable-publication.md).

## Build the HTTP and S3 packages

Initialize dependencies with `git submodule update --init --recursive`.
Run `mise run build:tls` before invoking Odin directly. When using Soko
as a submodule, run `python3 vendor/soko/vendor/odin-http-client/scripts/prepare_tls.py` with Odin
dev-2026-12 on PATH. The script copies the compiler's core TLS sources
into the HTTP client's `odin/tls` and checks both record I/O loops for zero progress.
This prevents a macOS TCP FIN during a partial record from spinning forever.
The script leaves the installed compiler unchanged and stops if either loop
changes. The generated package is linked into the application.

## Local verification

Install Xcode Command Line Tools and mise. Initialize the pinned Raven
and HTTP client submodules. Run from the project root.

```sh
git submodule update --init --recursive
mise trust
mise install
mise run build:cli
mise exec -- raven veil install
mise run verify:formal
mise run test
```

`mise run test:publish` runs publication tests and replay mutation controls.
`mise run test:storage` runs both native packages and signed loopback
transfers without cloud access. `mise run test:tls` generates ephemeral
certificates with the macOS openssl tool. No test CA is installed.
`mise run parity:signing` compares 768 signatures of Odin and Python with
the recorded answers of the former Rust client. No Rust toolchain is used.
See [the migration plan](ODIN-MIGRATION.md) for coverage and remaining work.

## Raven development tools

Install Veil once per machine and check readiness with
`mise exec -- raven veil install --check`. Use
`mise run verify:formal` for Soko's proofs, models, generated files and replays.
After preparation, run `mise exec -- raven verify --list` to see the inventory
or `mise exec -- raven verify PATH` to check a selection.
`mise run test` adds native tests, loopback fixtures and failure controls.
See the [Raven migration](docs/migration/ravenuse-soko.md) for coverage.
The native commands in ignored `bin/` are on the mise PATH.

## Build output

`mise run builds:prepare` builds the pinned CLI in ignored `bin/` and
runs `raven init` to install the local `quint-odin` import package.

`raven home --create` prints the absolute verification output directory.
The default is `~/.builds/raven/<directory>-<hash>/`. The hash is the first 16
hex digits of SHA-256 of the canonical checkout path. Same-name clones and
worktrees have distinct paths. Set `RAVEN_BUILD_ROOT` to choose another parent.

In an older checkout, stop writers and run `mise run builds:migrate`. The task
moves an old local output directory and calls `raven builds unlink` to remove
the old `.raven` and `_apalache-out` links.

Use `raven builds run -- PROGRAM [ARG...]` for disposable test output.
Write temporary files to the child process’s `RAVEN_RUN_DIR`. Raven keeps
failed runs and removes this directory on success. Keep durable reports
outside the run directory. See `raven skill prompt` for usage. The Lean-specific `RAVEN_LEAN_OUT` and `RAVEN_LEAN_OLEAN` settings
still override their respective defaults.

## Odin build output

Use the `odin` mise task for standalone Odin packages. It sends executables,
test binaries, and libraries to `~/.builds/odin/<package>-<path-hash>/`. The hash
comes from the absolute package path so separate checkouts and same-named
packages get separate directories. Set `ODIN_BUILD_ROOT` to use another root.

```text
mise run odin build replay
mise run odin test path/to/package
mise run odin build path/to/library -build-mode:static
mise run odin build path/to/library -build-mode:shared
```

Use `mise run odin run path/to/package` to run a program, or
`mise run odin -- run path/to/package -- arg1` to pass it an argument.
Odin removes executables from `run` and `test` after they finish unless you pass
`-keep-executable`. Raven writes verification output and traces to the directory that `raven home` prints.

## From Odin to Quint and Lean

Start with a pure Odin package or an explicit state transition. Use the
compiler check and inspect the reported arithmetic obligations.

```text
out="$(raven home --create)"
raven-ir check examples/gate_controller
raven-ir obligations examples/gate_controller
raven-ir extract-quint examples/gate_controller -o "$out/gate.qnt"
raven-quint check "$out/gate.qnt"
raven-ir extract-lean examples/gate_controller -o "$out/Gate.lean"
raven-lean olean "$out/Gate.lean"
```

The extraction is restricted to the supported verification fragment. Keep
independent Quint invariants and Lean proofs in separate files. Use
`raven-ir check-quint SOURCE OUTPUT` and `raven-ir check-lean SOURCE OUTPUT`
to detect stale generated models. Typechecking generated definitions alone
does not establish a property of your implementation.

### Checked array updates

The advanced fragment supports fixed arrays, slices, concrete generic
instances and restricted mutable borrows. Try the grid example with
checked indexing and arithmetic.

```text
out="$(raven home --create)"
raven-ir check --fragment=advanced examples/fixed_arrays
raven-ir extract-quint --fragment=advanced examples/fixed_arrays -o "$out/grid.qnt"
raven-quint check "$out/grid.qnt"
raven-ir extract-lean --fragment=advanced examples/fixed_arrays -o "$out/Grid.lean"
raven-lean olean "$out/Grid.lean"
```

Quint requires finite bounds for loops and recursion. Check
`raven-ir bounds --fragment=advanced PACKAGE` and supply
`--quint-bound PROC=K` where needed. Treat a bound failure as a distinct
outcome and prove the bound separately if the application requires it.

## Quint to Odin

```text
raven-quint check specs/counter.qnt
raven quint verify specs/counter.qnt --invariant safe
raven-quint simulate specs/counter.qnt safe 10 30 42
raven-quint test specs/counter.qnt safe 10 30 42
```

The last three arguments select trace count, step bound and seed. Each run
prints a fresh directory. Use `raven-quint replay PATH.itf.json` to repeat a
trace or `raven-quint shrink PATH.itf.json NEW.itf.json` to save the shortest
failing prefix of a deterministic step mismatch. The original stays intact.

The counter saturates at ten and resets to zero. In replay/main.odin, register
callbacks in a quint-odin Model parameterized by your state type. The selector
names a string field of each ITF state. The first operation must be init.
Callbacks consume inputs from the current row. The comparator checks the
independently computed state on every row. Use q.integer for signed 64-bit
integers including ITF #bigint. Other values are raw Odin JSON unions.
Set RAVEN_RUNNER to select another runner package. Veil checks every reachable state of the finite model. Use
`raven quint refute MODEL NAME` for a witness or a mutation control.
Replay checks only the sampled executions of the implementation.

## Lean to Odin

```text
raven-lean prove proofs/Verified.lean
raven-lean bindings
raven-lean build
raven-lean run
```

The example proves an upper bound and preservation below the limit for UInt32
clamp. Odin calls the compiled function after Lean initialization. The ABI
generator accepts raven_ exports with supported fixed-width scalar C types.
Review generated lean-odin/lean.odin when signatures change. Build rejects
stale bindings. Use relative alphanumeric module paths and a single standalone
Lean module. The local executable uses the project library and pinned Lean
runtime. Rebuild after moving the checkout. The proof covers the Lean function.
The host, compiler, FFI and memory management remain trusted.

Use `raven verify` for the full project inventory in `raven.json`.
Renew checked-in Lean bindings with `raven lean bindings --all` and Quint
adapters with `raven quint codegen --all`.
