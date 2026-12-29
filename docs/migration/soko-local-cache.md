# Small local cache

Batch 16 of the Soko completion plan.

## Problem

A caller that reads the same object again fetches all its bytes again. `crates/soko-client/src/cache.rs` keeps answers in a directory and asks the server each time whether they are still right. Nothing here does that.

## API

New file `odin/s3/cache.odin`. Additive: no member of `s3.Error` or `Failure` changes, and no present call uses a cache.

```odin
DEFAULT_CACHE_ENTRY :: u64(64 << 20)

Cache_Options :: struct {
	scope:     string, // separates callers that share a directory; part of the name of every entry
	max_entry: u64,    // most body bytes of an entry; zero: default. Above max(int)/2: Invalid_Input
}
Cache :: struct { /* private: owned directory and scope, limit, allocator */ }

Cache_Trouble :: enum u8 { None, Damaged, Read_Failed, Write_Failed, Cleanup_Failed }

Cached_Options :: struct { range: Maybe(Range_Spec), max_bytes: u64 } // as in Get_Options
Cached_Result :: struct {
	using got: Get_Result,    // owned by the client allocator
	hit:       bool,          // the bytes came from the directory
	stored:    bool,          // this call wrote an entry
	trouble:   Cache_Trouble, // the last thing that went wrong with the cache; the bytes are right
}

cache_open        :: proc(k: ^Cache, dir: string, opts: Cache_Options = {}, allocator := context.allocator) -> Error
cache_close       :: proc(k: ^Cache) // also after a failed open, and twice; removes no file
cache_clear       :: proc(k: ^Cache) -> (removed: int, err: Error)
get_object_cached :: proc(c: ^Client, k: ^Cache, bucket, key: string, opts: Cached_Options = {}, fail: ^Failure = nil) -> (Cached_Result, Error)
cached_result_destroy :: proc(r: ^Cached_Result, allocator: mem.Allocator)
```

### Contract

- Every call asks the server. Stored bytes are returned only after a 304 to a request that named their strong ETag. Without a network there are no bytes, whatever the directory holds.
- The cache never makes a GET fail. What goes wrong with it is in `trouble`, and the result is that of the GET. Rust returns an error if it cannot write.
- An entry belongs to one endpoint text, addressing, kind of access, access key id, session token, scope, bucket, key and range as it was asked for. A new session token therefore starts new entries, as in Rust. The secret key is neither written nor hashed. The name of an entry is a hash; no name or token can be read from the directory, but the bodies are there in plain form.
- Stored are 200 and 206 answers with one strong ETag and a body up to `max_entry`. Everything else is returned and not stored, without `trouble`; an older entry stays. Rust also stores weak tags, which do not promise equal bytes.
- `meta` of a hit is that of the answer that brought the bytes. S3 can change the type or the date of an object and keep its ETag; the caller sees that only after a new GET.
- `cache_open` makes the directory (0700) and its parents. An existing one must be a real directory, not a link, of the effective user and not writable for others: `Invalid_Input`. Whoever can write there can forge an entry; the hash finds damage, not malice. Files are 0600.
- There is no limit on the number of entries and no eviction, as in Rust. `cache_clear` removes entries and forgotten stages, by the form of their names, and touches nothing else. It goes on after a failure and then returns `File_Io` with the number that went. Bytes of an object that was deleted or forbidden stay until then.
- After `cache_open` a `Cache` is only read: several threads and programs may use one directory. The last writer wins; every reader sees a whole entry. `cache_close` needs it alone. `cache_clear` during a store makes that store fail with `Write_Failed`, or leaves its entry.
- A call holds the stored body and the new one at once: at most `max_entry` plus the answer cap of the client.

## Implementation

| Place | Change |
| --- | --- |
| `odin/s3/partial` | three rules more: `number_add`, `field_left`, `after_get`. Its comment then says that it holds what a later call may use again |
| `odin/s3/partial_id.odin` | `hash_field` and `eight_bytes` become package private |
| `odin/s3/cache_entry.odin` (new) | private: name, text, reading and writing of one entry |
| `odin/s3/cache.odin` (new) | the calls |
| `get_object_bytes` | its body becomes private `get_bytes`, with one more parameter `other: ^bool`, the note of the gate. The public call passes nil and does not change |
| `odin/s3/gate.odin` | `gate_decide` sees every head. For a 304, if `g.same_tag` is set, it notes whether the answer names another version: there is an ETag and it is not one, or not strongly equal to the tag asked for. No ETag counts as the same |
| `odin/s3/stage.odin` | `mkdir_all` becomes package private |

**Name.** `soko-cache-` and 64 hex digits: the SHA-256 of these fields, each framed as in `partial_id.odin` (length in eight bytes, low byte first, then the bytes): `soko-cache-1`, endpoint as configured, `path` or `host`, `signed` or `anonymous`, access key id, `none` or `token`, token, scope, bucket, key, `whole`, `closed`, `open` or `suffix`, then first, last and count as eight bytes each. Numbers that the form does not use are 0.

**File.** The SHA-256 of all that follows (32 bytes), then two framed fields: the head and the body. The head is these framed fields and nothing after them: `soko-cache-1`, the 32 bytes of the name, status, content length, flags (1 length, 2 type, 4 date), date, type, ETag without quotes. Numbers take eight bytes; the date is the bits of the `i64`. A head above 8192 bytes is not stored.

**Reading.** Open with `O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC`. Not there: no entry, no `trouble`. Take the size from `fstat`, read 40 bytes, and check both lengths with `field_left` before anything is allocated; the second must leave 0. A body above `max_entry`, `max_bytes` or the cap of the client is no entry for this call. Then read head and body, compare the hash, the name and the status (200 or 206), and check the ETag with `parse_etag` on its quoted form, so that a bad one can never reach a header. Anything wrong is `Damaged`; an error of the system, also a link or a missing allocation, is `Read_Failed`. The body is read into the buffer that a hit returns.

**A call.** `authorize`; `k` is open, else `Invalid_Input`; read the entry; `get_bytes` with `if_none_match`; then `after_get`:
- `Give_New`: free the stored body, store the new one, return it.
- `Give_Stored`: `failure_destroy(fail)`, return the stored body.
- `Ask_Plain`: the server answered 304 for another version than the one asked for. Free the entry and call `get_bytes` once more without the condition. It has a budget of its own, so a call sends at most `2 * (retries + 1)` requests.
- `Fail`: the error, with the `Failure` of the last request. A 304 that nobody asked for stays `Not_Modified`.

**Writing.** `stage_create(dir/name, durable = false, c.stage_fault)`, `pwrite_all`, `stage_promote`; on an error `stage_discard`. If that fails because the stage is gone already, nothing is left, and the result is `Write_Failed`. So the order is that of `odin/publish`, and an entry appears by the rename only. Nothing is synced beyond the file: a torn entry after a power loss is `Damaged`, that is, missing.

## Invariants

- C1: calls that differ in any field of the name never share an entry.
- C2: a file is read as exactly the head and body that were written, or refused.
- C3: bytes that are returned are of the version that the last answer spoke about; stored ones only after a 304 for them.
- C4: the cache never turns a GET that succeeds without it into an error.
- C5: a damaged or foreign entry acts like a missing one; its ETag is not sent.
- C6: a store that fails or dies leaves the old entry or the new one, whole.

### Lean: `odin/s3/partial/proofs`

`Partial.lean` is generated again. `Frame.lean` does not change. New `Entry.lean`:

| Theorem | Statement |
| --- | --- |
| `number_exact`, `eight_number`, `number_eight` | the loop over `number_add` gives the number of the eight bytes; writing and reading undo each other, both ways |
| `field_left_exact` | a field fits if and only if 8 + n <= size over the natural numbers, and the rest is exact, for all inputs |
| `take_frame`, `take_only` | the reader returns the field that was framed and the text behind it; it accepts only such a text (C2) |
| `name_injective` | equal hashed texts have equal fields (C1) |
| `stored_exact`, `plain_is_last` | `Give_Stored` exactly for a 304 that was asked for and names no other version; no second round without a condition; a new body is always given (C3, C4) |

`number`, `take` and `Name.fields` in Lean are the loops and the list of `cache_entry.odin`, written a second time: models, compared by the tests below. That SHA-256 has no collisions is assumed.

### Quint: `odin/s3/specs/cache.qnt`

One trace is a series of calls for one object and one directory. Waits between repeats are the subject of `s3.qnt`.

| Action | What the runner does | Drives |
| --- | --- | --- |
| `call` | begins `get_object_cached` | reading the entry, the condition |
| `answer(how)` | `serve`: 304 if the named version is the present one, else 200; `weak`: 200 with `W/`; `deaf`: 200 whatever was asked; `other`: 304 with the ETag of the present version, another was asked for; `blank`: a right 304 without ETag; `odd`: a 304 nobody asked for; `busy` 503; `lost`: no answer; `gone` 404; `denied` 403 | the gate, `after_get`, the repeats |
| `store(how)` | `ok`; `sync`, `close`, `rename`: that step fails; `jammed`: the rename and the removal fail; `killed_early`: the same files as `jammed`; `killed_late`: as `ok`; after both the runner throws the result away | the stage, `trouble` |
| `damage(how)` | `flip` one byte, `cut` the file, `alien`: the entry of another key, renamed; `remove` | the checks when reading |
| `replace` | the server holds the next version, also between two answers | what the next answer is |

`safe` is `confirmed` (C3), `damage_unused` (C5), `harmless` (C4), `old_or_new` (C6) and `bounded`.

### Replay: `odin/s3/replay_cache`

Same form as `replay_reader`: strict decoding, exit 0, 1 or 2, a scripted clock, sleep and transport, a private temporary directory. It takes from a trace only `last` and `retries`, and looks ahead to the `store` of a call to set the fault. Compared:
- each request: method, target, `If-None-Match` with the tag of `asked` or none, no other condition, and that none comes where the trace has none;
- after each call: `err`, `Failure.attempts` with `tries`, the number of requests with `sends`, the bytes with `out`, `hit`, `stored`, `trouble`, and that an empty `Failure` follows success;
- the directory: the entry is there or not, ends in the text of `disk.v` if it is good, and `left` stages lie beside it, nothing else;
- no allocation is left.

A trace may end inside a call: the next exchange answers `Tls_Validation`, which is final, and a store that the trace does not hold is not compared.

Checked in: the 19 right runs. The test demands every action and kind and replays every prefix. `raven.json`: `{"samples": 1000, "traces": 300, "steps": 14, "seed": 12345, "runs": "^(hit|changed|during|damaged|cut|alien|removed|other|other_fails|blank|odd|weak|deaf|denied|spent|write|jammed|killed_early|killed_late)_run$", "verify": ["--backend", "tlc"]}`, then `{"samples": 1, "steps": 14, "seed": 12345, "runs": "^wrong_(trusts|offline|unchecked|gives_up|in_place)_run$"}`, and the runner under `replays`.

## Tests with expected values

| Test | Expected |
| --- | --- |
| name of `http://127.0.0.1:9`, path, signed `EXAMPLE`, no token, scope `scope`, `example-bucket`, `object`, whole | `eebeb0f4acce84ea2426c566a04ff04f44e3578e1041023a2baecf4976e9e259` |
| the same with token `T`, empty scope, closed 2 to 5 | `e241247b47647fcd7def745f4a66ffbf1712881f4dd225a2efe79a7fbeb0c187` |
| file under the first name: 200, length 7, flags 3, date 784111777, `text/plain`, `v1`, body `abc` | 203 bytes, head 152, SHA-256 of the file `4c72169d9cad7a3bd73bece4b0369a4b0e03edb45e1961e99712b8867a2b9313` |
| change one field of the name at a time, move a byte from one field to the next, token absent or present, the four forms with equal numbers | all names differ |
| that file with each byte flipped, cut to each length, one byte longer; its two lengths set to `max(u64)` | `Damaged`, a GET without condition, no large allocation |
| whole hash over a wrong head: another name, status 304, a tag with a quote, a field too few or too many | `Damaged` |
| second GET of an unchanged object; whole, closed, open, suffix; empty object | one request with `If-None-Match`; equal `meta` and bytes; `hit`; no body sent |
| object replaced; 304 with another tag; doubled ETag in a 304 | new bytes and `stored`; the last two after a second request without condition |
| weak tag; no tag; body of `max_entry` and one more; head above 8192 | returned, `stored` only for the exact limit, no `trouble` |
| `max_bytes` below the stored body; 404, 403, 416, 503 three times with an entry | the error of the GET (`Limit` first); entry unchanged |
| no `Read`; closed `Cache`; `first` above `last`; bad bucket | the error of `get_object_bytes`, or `Invalid_Input`; no request, no file |
| directory: relative, missing parents, a file, a link, mode 0777, empty path, NUL | the first two are made, the leaf 0700; `Invalid_Input` for all others |
| place of the entry: a link to a good entry, a directory, a FIFO, mode 0 | the right bytes, at once; `stored` with `Read_Failed`, but `Write_Failed` for the directory, which a rename cannot replace |
| directory removed or read only after the open | right bytes; `Write_Failed` for read only |
| `cache_clear` with entries, stages, `soko-cache-x`, a foreign file and a directory with the name of an entry | the first two go; `File_Io` for the directory, the rest stays |
| 8 threads read and store two versions while one clears | each result is whole and of a version that the server held |
| allocation sweep over open, store, hit and clear | right bytes or `Allocation`, no leak, no torn entry |

Loopback, `tests/cache/main.odin` with `tests/signing/cache.py`, signed requests, an object of 1,000,003 bytes:

| Case | Expected |
| --- | --- |
| two programs one after the other | 200, then 304; equal bytes; the second reports a hit |
| other token, other scope, a range | a 200 or 206 each, three more entries |
| object replaced between them | 200 and the new bytes |
| program killed while its stage is there (it stops in `on_stage`) | the old entry works, one stage is left, `cache_clear` removes both |
| server stopped | `Unavailable`, no bytes |
| search of the directory for secret key, token, key and bucket | nothing found |

## Mutation controls

In `replay_test.odin`, with the field that must differ: the server sends 304 for `serve` after a replacement without a tag (`changed`: out); ignores the condition (`hit`: hit); the runner skips `flip` (`damaged`: the condition), skips the fault (`jammed`: stored, `killed_early`: left), leaves out `replace` (`changed`: out), asks for another key (`hit`: request). Changed values (a byte of the text, `err`, `hit`, `stored`, `trouble`, `tries`, `sends`, `left`) and damaged traces must be caught or refused.

Once, in a scratch copy, each program with a time limit that also kills it, a few at a time; record in `implementation.md` what caught each:
- `partial`: `number_add` with 255, or without the byte; `field_left` without either test, `>=` for `>`, not taking the 8; `after_get` without each of its three tests. These must also fail in Lean.
- entry: a field left out of the name (each one); hash not compared, or over the body only; name, status or tag not checked; the rest not compared with 0; body allocated before the lengths are checked.
- call: 304 with another tag trusted; the second round with the condition; stored bytes after an error; `Failure` kept after a hit; a store failure returned as an error; weak tag stored; written in place without a stage; stage not discarded.

## Tasks and documents

- New task `test:cache`, in `depends` of `test`: `odin test` of `odin/s3/partial` and `odin/s3/replay_cache` (the flags of `test:reader`), then the loopback program.
- The native cache tests, `replay_cache` and the loopback program once under the address and once under the thread sanitizer.
- `README.md` (a section with an example), `ODIN-MIGRATION.md` (a row), `ODIN-PACKAGES.md` (what `odin/s3/partial` is for), `docs/migration/ravenuse-soko.md` (a row), and `design.md`, `implementation.md`, `tests.md` of `odin/s3`.

## Not covered

- Eviction, a limit for the whole directory, and use without the server. Rust has none of them.
- Encryption of the stored bodies, and a directory that somebody else can write to.
- Streams, downloads to a file and the pinned reader do not use the cache.
- Two writers at once are not in the model; the test with threads covers them. No request goes to a real S3 service.
