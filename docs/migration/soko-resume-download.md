# Downloads that a later call can go on with

Batch 8 of the Soko completion plan. Status: implemented. Where the code had to differ from the first design, this text says so.

## Problem

A failed or killed `download_file_parallel` loses every part it has fetched. The Rust client has nothing for this either; the feature is new. No defect of the present code is known.

## API

Additive only. Zero means the behaviour of today.

```odin
Parallel_Options.resume:   bool // new last field
Parallel_Result.reused:    u64  // bytes taken from an earlier call or round
Parallel_Result.leftover:  bool // published, but a file of `resume` could not be removed
Failure.resumable:         bool // this call left parts: the same call can go on, or discard them

// Removes what a failed call with `resume` left for dest. None if there is nothing;
// Cleanup_Failed if a call is using it or it cannot be removed.
download_discard :: proc(dest: string, allocator := context.allocator) -> Error
```

- With `resume` every object or range that is not empty goes by parts, whatever `parallel_above` says. An empty one is one GET as today.
- Beside `dest` lie `.soko-s3-part-<h>` (the data, length of the span) and `.soko-s3-part-<h>.table` (32 bytes for each part); `h` is the first 32 hex digits of the SHA-256 of the last component of `dest` (`book`: `92719fe0cf8cd51592af31ee8a5736d7`). The caller chooses no name, so a mistake cannot overwrite one of its files. The mode is 0600.
- Every call sends the HEAD and pins the ETag as today. What is on the disk never replaces a request for the state of the object.
- If the two files cannot be used, the call goes on with a private stage as today and `resumable` is false. Reasons: another call holds them; one is not a regular file, has a second link, belongs to another user or can be read or written by others (a published file is private, as today); no lock on this file system. A foreign file is not changed or removed. Only a failed allocation, or a parent directory that cannot be made, is an error.
- `restarts` works as before. A new round has a new identity and uses the same files. If the last round ends before it takes the files, `resumable` still reports the parts of an earlier round; if it succeeds without them, because the object is empty now, they are removed.

## Identity and entries

There is no header, no version check and no order of writes to respect. An entry says for itself what it belongs to:

- `frame(d)` = length of `d` in 8 bytes, low byte first, then `d`.
- `identity` = SHA-256 of the frames of: `soko-download-1`, `Client.endpoint`, `path` or `host`, bucket, key, ETag without quotes, and four numbers of 8 bytes each: object length, first byte, wanted length, part size.
- `entry(i)` = SHA-256 of `identity`, `i` in 8 bytes, and the bytes of part i.

A part is taken from the disk only if the entry computed from the bytes **read from the data file** equals the entry in the table. A torn write, an old object, another range or part size, and a damaged table all give a difference, and then the part is fetched. The credentials are not part of the identity: the ETag was just confirmed to this client.

**Departure from the plan.** The plan wanted a sync of the data before each entry, and a record that is read at the start. The check above makes the order irrelevant, so nothing is synced before publication: a power loss costs a new fetch, never a wrong byte. A killed process loses nothing that was written. Publication syncs as today.

## Code

**`odin/s3/partial`** (new, pure, extracted): `entry_offset`, `length_byte`, `leave`. The draft is accepted by `raven ir check`.

**`odin/s3/partial_id.odin`** (new): `download_identity` and `Entry_Hash` (init with identity and index, update, final), written around `length_byte`.

**`odin/s3/resume.odin`** (new, Darwin): the files. `Resume` owns the descriptor and path of the table, a descriptor of the parent when `durable`, and the inodes of both files; the data file itself is a `Stage`, so `stage_promote` publishes it with the present order.

1. Take the destination, directories and parent descriptor from `stage_prepare`, which is cut out of `stage_create` without a change.
2. Open the table: `O_RDWR|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC`, and with `O_CREAT|O_EXCL`, 0600, if it does not exist, so that the call knows what it has created. `flock(LOCK_EX|LOCK_NB)`. Then `fstat`: regular, one link, own user, `mode & 0o077 == 0`; and the path still names this inode. If it names another or none, the holder has just ended: close, try again, at most 8 times.
3. Open the data file in the same way, without a lock of its own.
4. `ftruncate` the data file to the wanted length.

On a failure in 2 to 4, close everything, remove what this call has created, and use `stage_create`. `flock` needs a binding in `sys_darwin.odin`.

**Departure from the first design.** That one locked the data file and kept a duplicate descriptor over the rename. Then a second call could create a new data file right after the rename, open the old table and lose it when the first call removed it. The table is never renamed and is removed last, so one lock on it covers everything and needs no duplicate.

**`parallel.odin`**: a worker that has claimed a part first tries `reuse_part`: read the entry; if it is missing (short or all zero) fetch; else hash the part from the file in blocks, looking at `group.stop` between them. Equal: `Finish`, no request. Any difference or read error: fetch as today. During a fetch each accepted chunk also goes into the `Entry_Hash` of this attempt. After the last byte the worker writes the entry, then sends `Finish`. An entry that cannot be written is ignored: that part is fetched again some day. `parts` does not change; a reused part is claimed and finished like any other, so its theorems still hold. The bytes reused are counted in the group under its mutex.

**End of a round**, all workers joined, by `partial.leave(published, mismatch)`:

- `Data` (published): remove the table, then close it. A failed removal sets `leftover`; the call is a success. When publication succeeded and a later sync failed, the table goes too, and a failed removal sets `cleanup_failed`.
- `None` (`digest_mismatch`): every part agrees with its entry, so later calls would fail in the same way for ever. Truncate the table through its descriptor, then remove the data file and the table. A failed removal sets `cleanup_failed`.
- `Both` (every other failure or cancel): close, keep the files, set `resumable` if both paths still name them.

Set `resumable` after the last `set_fail`, which clears the struct. Just before `stage_promote`, check again that both paths name the inodes that were opened; if not, the error is `File_Io` and nothing is removed.

**Ownership**: `download_parts` owns `Resume` and the stage until every worker is joined. Workers borrow the descriptors and use `pread` and `pwrite` on separate places only.

## Invariants

- Z1: a part is reused only if the file holds the bytes that the server would send for the pinned object, range and part.
- Z2: whatever a call or a power loss leaves, a later call publishes the right file or fails as today; whole parts of the same download are not fetched again.
- Z3: the destination changes only by the rename of a whole file, and nobody else writes to that file afterwards.
- Z4: with `resume` false nothing on the wire, on the disk or in a reported value differs from before.

### Lean: `odin/s3/partial/proofs`

`Partial.lean` is extracted (`bin/raven ir extract-lean odin/s3/partial -o odin/s3/partial/proofs/Partial.lean`). `Frame.lean` proves:

- `length_byte_exact`, `eight_injective`: the extracted function gives digit i to the base 256, and eight of them fix the number.
- `identity_injective`: equal hashed texts have equal fields, for every number of fields and every content (Z1).
- `entry_injective`: the text of an entry fixes identity, part and bytes (Z1).
- `entries_apart`: entries do not overlap and no place wraps, for indexes below 2^58.
- `leave_exact`: which files stay (Z2).

`eight` and `frame` are written in Lean around the extracted `length_byte`; that `partial_id.odin` builds the same text is shown by the vectors below, not proved. SHA-256 is assumed to have no collisions.

### Quint: `odin/s3/specs/resume.qnt` (new)

One trace is up to three calls for one destination, with one worker. Three versions of 3, 3 and 2 units; a range may start at unit 1. `safe` is `exact` (Z1, Z3), `sound` (Z1), `thrifty` and `clean` (Z2) and `counted`.

| Action | Drives |
| --- | --- |
| `change(v)` | the scripted server now holds version v |
| `call(first, digest)` | HEAD, opening of the files, `reuse_part` up to the first part that must be fetched |
| `answer("ok")` | write, entry, `Finish`, then `reuse_part` for the next parts |
| `answer("cut")`, `answer("changed")` | half a unit then a lost connection; 412. The call fails and keeps its files |
| `die` | the open GET ends with an error that is never repeated |
| `settle("")`, `settle("left")`, `settle("fault")` | digest, `stage_promote`, `leave`; the second with a table that cannot be removed, the third with a failed rename. Without the third no trace could reuse the last part |
| `lose(p, data)` | the runner damages the bytes or the entry of a part written since the last loss |

Four wrong rules break the named invariant: `wrong_blind_run` (bytes not read), `wrong_nameless_run` (no identity), `wrong_stuck_run` (parts kept after a wrong digest), `wrong_forgets_run`.

## Replay: `odin/s3/replay_resume` (new, package main, `quint-odin`)

Same form as `replay_restart`: strict decoding, exit 0, 1 or 2, a mismatch in the form that `raven quint shrink` reads. The trace supplies `last`; everything else is compared.

- One unit is one part of 65,536 bytes; `retries` 0, one worker, `parallel_above` as by default. `first` 1 is the range `Open 1 unit`. Byte i of version v is computed from both, with no period that divides a unit. A wrong digest is that of other bytes.
- One temporary directory for the whole trace, one client, one real call for each `call`. A GET must be for part `at`: compare method, URI, `If-Match` and `Range` with the runner's own numbers.
- After each call compare: error, `part_number`, `digest_mismatch`, `resumable`, the GETs with `gets`, `reused` with `kept`, `leftover`, the destination with `dest`, and which files exist. Compare the length of the data file, and each part that `data` calls whole. A damaged part claims nothing; whether it is used is seen in the requests.
- `settle("left")` uses `Stage_Fault.deny_cleanup`, which also covers the table; `settle("fault")` the rename fault.
- `lose` changes a byte in the second half of the part, or of its entry, between two calls.
- If the trace ends while a call runs, its next GET fails like `die`.

Checked-in traces: the 11 right runs. The test checks that they cover every action and kind, a reused first, middle and last part, and a success after 0, 1 and 2 failed calls. Every prefix agrees too.

`raven.json`, for `resume.qnt`: `{"samples": 1000, "traces": 300, "steps": 20, "seed": 12345, "runs": "^(again|dead|lost_bytes|lost_entry|changed|shorter|back|range|digest|left|fault)_run$", "verify": ["--backend", "tlc"]}` and `{"samples": 1, "steps": 20, "seed": 12345, "runs": "^wrong_(blind|nameless|stuck|forgets)_run$"}`; under `replays`, `odin/s3/replay_resume` with `resume.qnt`. Check with `raven verify --list` that 11 and 4 runs are selected.

## Tests with expected values

`odin/s3/partial/partial_test.odin`: the three procedures against a table, with 0, 1, 255, 256 and the largest number. New `odin/s3/resume_test.odin`:

| Test | Expected |
| --- | --- |
| identity of `http://127.0.0.1:9`, `path`, `example-bucket`, `本/a b`, `v1`, 10, 1, 9, 4 | `b698980bdfc5d562c85c73de4c61afd0a05a4d2004e098c6bddb28088b774559` |
| its entry for the bytes 1 2 3 4, part 0; part 258 | `6e1a0c4699bc3e4106648eb478be606ec6fda2ac1d50a2a5d1033318591412ec`; `fba97eca46198aff9952c6b8246e18fb4e21c59b373a6f404d2ba5d6909698ed` |
| each field changed alone; bucket `example-bucketa`, key `b` against `example-bucket`, `ab` | all identities differ |
| `resume` false, a failure and a success | no new file; the same requests and values as today |
| 10 bytes by 4 with 4 workers, part 2 fails, then again | 1 or 2 parts kept; the second call sends only the missing GETs; `reused` is the sum of the others; nothing is left |
| everything is there, only publication failed (rename fault) | second call: one HEAD, no GET, `reused` 10 |
| `durable`; close, sync and rename fault; a sync fault after the rename | files kept and `resumable`; the last one `published`, not `resumable`, no table |
| 412 with `restarts` 1 | success, `reused` 0, the new object |
| cancel during a fetch and while a part is read from the disk | `cancelled`, `resumable`; no further question |
| wrong digest, then the right one | `digest_mismatch`, no files; then all GETs |
| wrong digest and `deny_cleanup` | `cleanup_failed`; the next call fetches every part |
| the files are held by an open call | the second call succeeds with a private stage, `reused` 0; the first still succeeds |
| a second call starts when the first has closed its descriptor and not yet renamed | it does not get the files; the published file is right (fails if the lock ends before the rename) |
| the data path is a symlink, a directory, a FIFO, a file with two links, one with mode 0666 or 0644; the same for the table | success with a private stage; the foreign file is unchanged |
| the table is opened, then its holder ends before the lock | the call tries again and holds a table that has a name |
| the data path or the table path is replaced or removed during the call | `File_Io`, old file, not `resumable`; what lies there now is unchanged |
| a table that is short, long, or full of other bytes; a data file that is short or long | all needed parts are fetched, right file |
| an entry that cannot be written | success |
| an empty object with `resume` | one GET, no files |
| `download_discard`: nothing there, files there, files held, a bad `dest` | `None`; `None` and gone; `Cleanup_Failed`; `Invalid_Input` |
| allocation sweep over a resumed call and over `download_discard` | `Allocation` and the old file, or success; no leak, no open descriptor |

**Real HTTP and a real kill:** `tests/resume/main.odin` with `tests/signing/resume.py` (threaded server, signed requests, 1,000,003 bytes, part size 65,536, 4 workers). The server holds its answers after eight whole parts; the script kills the client with SIGKILL and starts it again: right file, digest agreed, fewer than 16 GETs in the second run, each range that was not reused fetched once, no file left. A second case replaces the object between the runs: 16 GETs and the new bytes.

## Mutation controls

`replay_test.odin` runs checked-in traces with a wrong executor and expects the named field:

| Wrong executor | Trace | Field |
| --- | --- | --- |
| `lose` damages nothing | `lost_bytes_run`, `lost_entry_run` | request |
| the data file is damaged although the trace does not say so | `again_run` | request |
| the server keeps the tag of version 0 for version 1 | `changed_run` | request |
| the files are removed between two calls | `dead_run` | request |
| `deny_cleanup` is not set | `left_run` | leftover |
| the rename fault is not set | `fault_run` | error |

Changed expectations and damaged traces must be caught or refused, as in `replay_restart`.

Once, in a scratch copy, change the shipped code and record in `implementation.md` which check caught each: the bytes not read; the identity without each of its fields; the entry without the index; `leave` that keeps or drops in the wrong case; a lock that ends before the rename; no lock; no look at the path after the lock, or before publication; no check of links, user or mode; the entry written before the last byte was accepted; the hash not begun again for a repeated attempt; `reused` or `resumable` not set; the stop not seen while a part is read. A change that no check catches because another guard covers it is written down as such.

## Tasks and documents

- New task `test:resume`, in the dependencies of `test`: `odin test` of `odin/s3/partial` and of `odin/s3/replay_resume` (this one with `-vet-packages:main`), `-o:none -vet`, bad memory fatal; then `tests/resume` with its script.
- `verify:packages` and `ODIN-PACKAGES.md` get the line for `odin/s3/partial` with the `--forbid` list of `odin/s3/parts`.
- The new native tests and the replay run once under the thread sanitizer and once under the address sanitizer.
- Bring up to date: `ODIN-PACKAGES.md`, `ODIN-MIGRATION.md` (a row, and Bukko's adoption), `README.md` (parallel downloads), `docs/migration/ravenuse-soko.md`, the "later run cannot resume" lines of `soko-parallel-download.md` and `soko-download-restart.md`, and `design.md`, `implementation.md`, `tests.md` of `odin/s3`.

## Not covered

- Whoever can write the caller's files can forge parts; only `expected_sha256` protects against that. Removing the files by hand during a call is noticed before the rename, except in the moment between that check and the rename.
- Files of a download that nobody repeats stay until `download_discard`. A later call that ends with 304, or finds an empty object, does not remove them. A repeated download with another range, object or part size takes them over.
- The check for another owner of the files has no test, because that needs a second user. Access lists are not looked at.
- If a copy of this process is made while a call runs, the lock lasts until the copy has closed the table too; a call in that time uses a stage of its own.
- The model has one worker, no allocation failure and no second caller; the tests above cover those. A real power loss is not tested.
