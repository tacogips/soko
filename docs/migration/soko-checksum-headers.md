# SHA-256 checksum headers

Batch 17 of the Soko completion plan.

## Problem

S3 can keep a SHA-256 with an object and state it on a read. The client neither sends nor reads it, so a reader cannot tell damaged bytes from right ones unless it knows the hash from elsewhere. The Rust client has nothing like it either. A signed PUT already protects the way to the server; new is that the value stays with the object.

## API

Additive and off until asked for. No member of `s3.Error` or `Failure` changes.

```odin
// Zero: the option was not set, or a range was asked for.
Checksum_Seen :: enum u8 { Not_Checked, Verified, None_Sent, Not_Whole }

put_object_bytes / put_object_file: one more last parameter, checksum := false
Put_Result.checksum_confirmed: bool // the server stated the same value in its answer

Get_Options.checksum, Download_Options.checksum, Parallel_Options.checksum: bool       // last field
Get_Result.checksum, Download_Result.checksum, Parallel_Result.checksum: Checksum_Seen // last field
```

`Verified`: the bytes have the SHA-256 that the server stated for the whole object. `None_Sent`: it stated none. `Not_Whole`: it stated a value that is not the hash of the object, for example of one uploaded in parts.

### Contract

**PUT.** With the option every attempt carries the signed header `x-amz-checksum-sha256`, the Base64 form of the hash in `Put_Result.sha256`.
- A server that finds other bytes refuses, usually with 400 `BadDigest`: `Http_Error` with that code, effect `None`, not repeated.
- The same value in the answer sets `checksum_confirmed`. A missing, unreadable or partial one leaves it false: the object is written, and an old server may ignore the header.
- Another readable value for the whole object is `Invalid_Response` with `digest_mismatch` and effect `Committed`: the server holds other bytes than were sent.

**Reads.** With the option and without a range, one request carries the signed header `x-amz-checksum-mode: ENABLED`: the GET of `get_object_bytes`, the HEAD of a file download. The HEAD is enough, because each GET is pinned to its ETag.

| What the server states | Result |
| --- | --- |
| nothing | success, `None_Sent` |
| one digest; type absent or `FULL_OBJECT`; equal | success, `Verified` |
| the same, but other bytes | `Invalid_Response`, `digest_mismatch`; nothing is given or published, nothing is repeated |
| a digest, `-` and a number, or a digest with another type | success, `Not_Whole` |
| two values, two types, or a text of another form | `Invalid_Response`, without `digest_mismatch`; for files before a stage exists |

- A success does not promise a check: read `checksum`. The client cannot demand a value, because many objects have none.
- With a range the option sends nothing and gives `Not_Checked`. Without the option these headers are ignored, whatever they hold.
- A mismatch does not begin a new round of `restarts`. A new round takes the value of its own HEAD.
- `expected_sha256` and `Parallel_Result.verified` keep their meaning. With both, the file is hashed once and must fit both.
- With `resume` a mismatch removes the kept parts, as for `expected_sha256`.
- A checked file download reads its stage once more. `cancel` is asked during that, as today.

## Implementation

| Place | Change |
| --- | --- |
| `odin/s3/checksum` (new, pure) | `letter`, `bits`, `split`, `merge`: Base64 for one letter and one group. `hear`: what the headers state. `judge`: what the reader is told |
| `odin/s3/stated_sha256.odin` (new) | `sha256_text(Digest) -> [44]u8`; `sha256_read(string) -> (Digest, bool)`; `stated_sha256([]Header_Pair) -> Stated` with `said` and `digest`, all by value |
| `client.odin` | the two PUTs; `get_bytes`; `head_object_info` gets a parameter `stated: ^Stated` (nil: not asked); `download_file_round` |
| `parallel.odin` | the round passes `Stated` on; `verify_download_stage` takes the stated digest as well |

- `sha256_read` takes exactly 44 letters: ten groups of four, then three letters and `=`, whose two unused bits must be 0. `stated_sha256` trims blanks, takes 44 letters as `Digest`, 44 letters with `-` and one to five digits as `Parts`, all else as `Broken`. Types compare without case.
- `download_file` calls `download_single` with `check = nil`. `verify_download_stage` must accept that; `download_cancelled(nil)` is false already.
- The value is read after the whole exchange. A header is borrowed from the answer: `Stated` holds no string.
- `client.odin` has 864 lines and stays under 1,000.

## Invariants

- X1: `Verified` means that the bytes have the hash that the server stated for the whole object, for the version that they belong to.
- X2: other bytes are never given or published, and end the call at once.
- X3: the caller learns why nothing was compared. A value that cannot be read never counts as a missing one.
- X4: after an error the old file is there, and no stage is left.

### Lean: `odin/s3/checksum/proofs`

`Checksum.lean` is generated from `checksum.odin`. `Text.lean`:

| Theorem | Statement |
| --- | --- |
| `bits_letter`, `letter_bits` | a letter gives its six bits; only the 64 letters can be read |
| `split_small`, `merge_split`, `split_merge`, `split_two` | three bytes and four times six bits are the same, both ways; the last two bytes leave the fourth letter 0 |
| `text_length` | 32 bytes give 44 letters |
| `read_text`, `read_only` | what is written is read again, and nothing else is read: each accepted text is the one text of its bytes |
| `text_injective` | two digests with one text are equal |
| `hear_whole`, `hear_nothing` | a value counts exactly if it is the only one, readable, not of parts, with at most one type that is not foreign; silence is only silence (X3) |
| `verified_iff`, `differs_iff` | `Verified` exactly for such a value and equal hashes (X1); `Differs` exactly for such a value and unequal ones (X2) |
| `told_why` | `None_Sent`, `Not_Whole` and `Unreadable` each have exactly one cause (X3) |

`text` and `read` in Lean are the loops of `stated_sha256.odin`, written a second time: models, compared by the tests below. The scan of the headers is tested only. That SHA-256 has no collisions is assumed.

### Quint: `odin/s3/specs/checksum.qnt`

One read while others replace the object and the network damages bytes. A hash is modelled by the text it belongs to.

| Action | What the runner does | Drives |
| --- | --- | --- |
| `init` | `how`: `get_object_bytes`, `download_file` or `download_file_parallel` (parts of one unit, one worker); `ask`: `off`, `whole`, `range` | the option |
| `pin` | answers the HEAD with the headers for `says0` or `says1` | `head_object_info`, `stated_sha256` |
| `answer(ok)`, `answer(damaged)` | the bytes, or the last byte of the piece changed with the right length | `judge`, the check of the stage |
| `answer(cut)`, `answer(changed)` | the connection breaks after half the piece; 412 | the repeats and restarts around it |
| `change` | the server holds the other version | whose value counts |

What the server states: `none`, `right`, `wrong` (the hash of another text), `parts` (`…-2`, type `COMPOSITE`), `bad` (43 letters and `!`). It states this also when it was not asked. `safe` is `verified_is_true` (X1), `mismatch_is_final` (X2), `honest` (X3) and `kept` (X4).

### Replay: `odin/s3/replay_checksum`

Same form as `replay_restart`: strict decoding, exit 0, 1 or 2, a scripted clock, sleep and transport, a private directory; each trace runs with and without `Failure`. From a trace it takes `cfg` and `last`. The hashes of its two objects are constants from Python, not from the client: `verify:packages` allows the core hash in tests only. Compared:
- each request: method, target, range, and that `x-amz-checksum-mode` is there exactly on the HEAD of a file or the GET of bytes when `ask` is `whole`;
- the result: `err`, `checksum` with `seen`, `digest_mismatch` with `differs`, the bytes or the file with `dest`, restarts with `left`;
- that no request comes where the trace has none, no stage is left, and no allocation.

A trace may end inside a call: the next exchange answers `Tls_Validation`, which is final.

Checked in: the 18 right runs. The test demands every action, kind, `how` and `says`, and replays every prefix. `raven.json`: `{"samples": 1000, "traces": 300, "steps": 16, "seed": 12345, "runs": "^(bytes|file|parts|damaged_bytes|damaged_file|damaged_part|wrong_value|none|composite|composite_file|bad_head|bad_bytes|off|range|changed|spent|during|lost)_run$", "verify": ["--backend", "tlc"]}`, then `{"samples": 1, "steps": 16, "seed": 12345, "runs": "^wrong_(stale|unchecked|trusting|deaf|again)_run$"}`, and the runner under `replays`.

## Tests with expected values

| Test | Expected |
| --- | --- |
| text of the hash of the empty text | `47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=` |
| of `abc` | `ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0=` |
| 32 bytes 0; 32 bytes 255; bytes 0 to 31 | 43 `A` and `=`; 42 `/` and `8=`; `AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=` |
| every byte value at each of the 32 places | equal to `core:encoding/base64`, and read again |
| every byte value at each of the 44 places of a text; lengths 0 to 50 | read exactly if the strict text of some digest, judged by a table in the test |
| header scan: names and types in any case, blanks around, two values, two types, `-1`, `-10000`, `-`, `-x`, `-123456`, type `COMPOSITE`, type of another word, type without value | as the table of the contract; the last is `None_Sent` |
| PUT of bytes and of a file, with and without the option | the exact header, signed, on every attempt; no header without the option |
| PUT answer: same value, none, broken, composite, another; allocation failure | confirmed; false three times; `Invalid_Response`, `Committed`, `digest_mismatch`; no leak |
| PUT refused with 400 `BadDigest`; 503 and then 200 | `Http_Error`, one attempt, effect `None`; two attempts, both with the header |
| each read call for each row of the contract, also for an empty object | as in the contract; one GET for each piece; destination untouched after an error |
| right bytes; one byte changed at the start, in the middle and at the end | `Verified`; `digest_mismatch` each time |
| read with a range; without the option but with a broken value | `Not_Checked`, no header sent |
| `expected_sha256` right and stated wrong; the reverse; both right | `digest_mismatch` twice; `verified` and `Verified` |
| `resume` and a wrong value | `digest_mismatch`, `resumable` false, no kept file |
| `restarts` 1, object replaced by one with another value, or with none | `Verified`; `None_Sent` |
| `cancel` while the stage is hashed, only a stated value given | `Invalid_Input`, `cancelled`, no file |
| allocation sweep over the three reads and the two PUTs | right result or `Allocation`, no leak |

Loopback, `tests/checksum/main.odin` with `tests/signing/checksum.py`: the server checks each signature, hashes with `hashlib` and keeps the stated value with the object. An object of 20,000,003 bytes, so that the parallel download with `part_size` 8 MiB and `parallel_above` 1 has three parts.

| Case | Expected |
| --- | --- |
| PUT with the option, then the three reads | confirmed; `Verified` three times; equal bytes |
| PUT without it, then a read with it | `None_Sent` |
| the server flips one byte of the kept object | `digest_mismatch` three times, no file |
| a value of parts; a broken one | `Not_Whole`; `Invalid_Response` |
| the server compares a PUT with a damaged copy | 400 `BadDigest`, nothing kept |

## Mutation controls

In `replay_test.odin`, with the field that must differ: the server sends right bytes for `damaged` (`damaged_file`: err), the value of the other version after a change (`changed`: err), no value (`file`: seen), a full value for `parts` (`composite`: seen); the runner sets the option for `off` (`off`: request) and leaves it out for `whole` (`bytes`: request). Changed values of `err`, `seen`, `differs`, `dest`, `left` and damaged traces must be caught or refused.

Once, in a scratch copy, each program with a time limit that also kills it, a few at a time; record in `implementation.md` what caught each:
- `checksum`: `letter` with each border moved by one; `bits` accepting `-` or `_`; `split` and `merge` with two fields swapped; `hear` without each of its tests; `judge` ignoring `same`, or giving `None_Sent` for `Unreadable`. These must also fail in Lean.
- client: spare bits not checked; the check after the rename; the value of the first round kept; a mismatch repeated; the header sent with a range; the option ignored on one of the calls; `digest_mismatch` not set; the answer of a PUT not compared; the ETag not freed on that path.

## Tasks and documents

- New task `test:checksum`, in `depends` of `test`: `odin test` of `odin/s3/checksum` and `odin/s3/replay_checksum` (the flags of `test:cache`), then the loopback program.
- The new native tests, the replay and the loopback program once under the address and once under the thread sanitizer.
- `README.md` (a section with an example), `ODIN-MIGRATION.md` (a row, and the one on Bukko's adoption), `ODIN-PACKAGES.md` (the package and its line of forbidden imports), `docs/migration/ravenuse-soko.md` (a row), the last list of `docs/migration/port-soko-s3.md`, which names checksum headers as open, and `design.md`, `implementation.md`, `tests.md` of `odin/s3`.

## Not covered

- Uploads by `upload_file` and `upload_reader`: create, parts and completion would have to agree, and S3 then keeps only the hash of hashes. This also holds for their single PUT.
- CRC and SHA-1 values, values in trailers, and values of single parts or ranges.
- `get_object_stream`, `get_object_cached` and the pinned reader do not ask for a value.
- No request goes to a real S3 service. A server can state a wrong value for wrong bytes; the client sees only that the two differ.
