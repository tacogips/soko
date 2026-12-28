# Published files survive a crash

Batch 1 of the Soko completion plan.

## Problem

| Place | Today | Risk |
| --- | --- | --- |
| `s3` `stage_promote`, `objectfs` `finish_stage` | plain `fsync` | On macOS the bytes may still be in the drive's cache |
| `s3` `stage_promote`, `objectfs` `commit_stage`, `object_delete` | no directory sync | A reported file, or its deletion, may be gone after a power loss |
| `s3` `mkdir_all`, `objectfs` `prepare_parent` | new directories are not synced | The whole new directory may be gone |
| both | a failure after the rename cannot be told from one before it | The caller believes that the old file is still there |

The setting is off by default. Off means the same system calls in the same order as before.

## Order of the steps

`Sync_Data, Close, Sync_Ancestor*, Rename, Sync_Parent`. Removal is `Unlink, Sync_Parent`.

- Ancestors are synced **before** the rename. A failure there leaves the destination unchanged, and only one step can fail after the name has changed.
- **Every** ancestor is synced, not only the ones this call made. Another writer may have made a directory and not synced it yet, or an earlier call may have failed after `mkdir`. The model run `no_ancestor_sync_run` loses a file that way. A full sync of a clean directory was measured at about 0.01 ms, so this costs little.

## Packages

### `odin/publish` (new, pure, core Raven fragment)

```odin
Op      :: enum u8 {Sync_Data, Close, Sync_Ancestor, Rename, Unlink, Sync_Parent, Stop}
Result  :: enum u8 {Ok, Last, Failed}
Outcome :: enum u8 {Unchanged, Running, Published, Durable}
State   :: struct {op: Op, outcome: Outcome, durable: bool}
begin_replace :: proc(durable: bool) -> State
begin_remove  :: proc(durable: bool) -> State
advance       :: proc(s: ^State, r: Result)
```

| Op | Ok | Last | Failed |
| --- | --- | --- | --- |
| Sync_Data | Close | Stop, Unchanged | Stop, Unchanged |
| Close | Sync_Ancestor if durable, else Rename | Stop, Unchanged | Stop, Unchanged |
| Sync_Ancestor | same op again | Rename | Stop, Unchanged |
| Rename, Unlink | Sync_Parent if durable, else Stop, Published | Stop, Unchanged | Stop, Unchanged |
| Sync_Parent | Stop, Durable | Stop, Published | Stop, Published |
| Stop | no change | no change | no change |

`Last` is returned by an executor that found no further ancestor; that call syncs nothing.
`Published` says that the name has its new state and nothing about the disk.

### `odin/publish/disk` (new, Darwin, separate so that the machine stays extractable)

```odin
Sync_Proc :: #type proc(user: rawptr, fd: c.int) -> c.int // 0, or errno
sync_full :: proc(fd: c.int) -> c.int
Climb     // owns its directory descriptor while active
climb_begin :: proc(parent: c.int) -> (Climb, c.int) // opens "." below parent; parent stays with the caller
climb_up    :: proc(c: ^Climb) -> (step: Climb_Step, errno: c.int) // Up, Boundary, Failed
climb_end   :: proc(c: ^Climb) -> c.int // closes once, may be repeated
```

- `sync_full`: `fcntl(F_FULLFSYNC)`, repeated on `EINTR`. Only for `ENOTSUP`, `ENOTTY` and `EINVAL` it falls back to `fsync` (also repeated on `EINTR`). Every other error, `EIO` above all, is returned: a later `fsync` could succeed and hide the loss.
- `climb_up` opens `..` (`O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC`) relative to its descriptor, so it follows the real directories and allocates nothing. It returns `Boundary` when the directory above has another device or is the same directory (`/`). It closes the lower descriptor only after the upper one is open.

### `odin/s3`

- `Download_Options.durable: bool`, `Parallel_Options.durable: bool`; `Download_Result.durable: bool`, `Parallel_Result.durable: bool`, true exactly for outcome `Durable`.
- `Failure.published: bool`: the call failed, but the destination already has the new content; its durability is not known. The error is `File_Io`. Set it after `set_fail`, which clears the struct. No member of `s3.Error` changes.
- `stage_create(dest, allocator, durable := false, fault: ^Stage_Fault = nil)`; `Stage` gets `pub: publish.State`, `parent_fd`, `climb` and `fault`. With `durable` the parent is opened here, so a refusal is reported before the GET.
- `stage_step(s: ^Stage) -> (publish.Op, publish.Result)` performs `s.pub.op` once and calls `advance`. `stage_promote` is the loop over it and keeps its contract: on failure before the rename the stage stays armed; after the rename it is not armed and everything it owns is released, also when `Sync_Parent` failed. The caller reads `pub.outcome`, which survives the release.
- The durable stage pins the opened parent and uses descriptor-relative creation, rename and cleanup. An ancestor open error fails publication before rename. A directory that already exists can still contain an unsynced entry. The climb ends at the root of the device that contains the destination.
- `prepare_sink` creates the later stages of a retry with the same setting. `download_single` gets the setting as a parameter.
- `Client.stage_fault: ^Stage_Fault`, nil in normal use, borrowed, used on the calling thread only:
  `Stage_Fault :: struct {point: enum {None, Close, Rename, Unlink, Sync}, remaining, skip: int, deny_cleanup: bool, sync: disk.Sync_Proc, on_stage: proc(user: rawptr, s: ^Stage), user: rawptr}`. `Close` really closes and reports a failure. `Rename` and `Unlink` do nothing and report a failure. `on_stage` runs after creation; a test uses it to put a read-only descriptor in the stage's place (`dup2`), so that a real write fails.

### `odin/objectfs`

- `store_open(..., allocator := context.allocator, durable := false)`: the new parameter is last. `Store.durable` holds it. A durable writable open syncs the bucket directory and all directories from there up to and including `base`; a failure closes everything and returns the error.
- `Write_State :: enum {Unchanged, Published, Durable}` and a last parameter `state: ^Write_State = nil` for `object_put_bytes`, `object_put_file`, `object_export` and `object_delete`. It is set to `Unchanged` on entry, before any return. No member of `objectfs.Error` changes; a failed directory sync after the rename returns the mapped errno and `Published`.
- `Stage` gets `pub` and `levels`: the number of path components between the parent and the anchor (store root, or the trusted export directory), anchor included. `climb_up` runs exactly `levels` times; `Boundary` before that is an error here.
- `finish_stage` runs `Sync_Data` (with the final `fstat`) and `Close`. `commit_stage` runs the rest. The mutex covers only the check of the leaf and the rename or unlink, never a sync. An error between `Close` and `Rename` (size, allocation) reports `Failed` for the pending op.
- `object_delete`: an absent leaf, or a directory at the key, counts as an unlink that is done, and a durable store still syncs the parent, because the first try may have failed after its unlink. If the parent directory is absent too, the result is `None` with `Published`.
- `Fault_Point` gets `Unlink`; `Fault` gets `sync: disk.Sync_Proc`, called with `Fault.user`. The point `Sync` keeps its meaning.
- Move stage, commit, delete, put and export from `store.odin` (1649 lines) to `stage.odin` and `write.odin` without other changes. Both files and `store.odin` stay under 1,000 lines.

## Invariants

- I1: outcome `Durable` means that data, close, all ancestors, name and parent succeeded in that order. It survives every crash.
- I2: with the setting on, a crash never shows torn bytes, and an old file whose directories were on the disk is found old or new.
- I3: an ended call owns no stage, or reports `cleanup_failed` (`Cleanup_Failed` and `primary` in objectfs) with the first cause.
- I4: `Unchanged` only if the name was not changed; `Published` or `Durable` only if it was.

### Lean: `odin/publish/proofs`

`Machine.lean` is generated (`raven-ir extract-lean odin/publish -o odin/publish/proofs/Machine.lean`), so the theorems are about the shipped `advance`; `raven verify` fails when it is stale and checks the vectors. `Order.lean` proves, for every list of results `rs`, with `log` the operations performed and their results:

- `durable_replace`: outcome `Durable` implies `d = true` and, for some `n`, the log is `[Sync_Data Ok, Close Ok] ++ n × [Sync_Ancestor Ok] ++ [Sync_Ancestor Last, Rename Ok, Sync_Parent Ok]` (I1).
- `durable_remove`: likewise `[Unlink Ok, Sync_Parent Ok]`.
- `honest`: `Unchanged` implies that the log has no successful `Rename` or `Unlink`; `Published` implies that it has one (I4).
- `plain_replace`: with the setting off the log is `Sync_Data, Close, Rename`, outcome `Published`.

They say nothing about the executors or the disk. A draft of the machine, the proofs and the model has passed `raven verify` in a scratch project.

### Quint: `odin/publish/model/publish.qnt`

State: configuration (setting, replace or remove, old file, two directory entries that are `durable`, `mine` or `foreign`), op, outcome, what a reader sees, what is on the disk, stage, and what is found after a crash. The model has its own table of the order. `safe` is I1 to I4.

| Action | Drives in s3 | Drives in objectfs |
| --- | --- | --- |
| `Sync_Data` … `Sync_Parent` | one `stage_step` | the whole call, compared when the call ends |
| `Unlink` | not applicable | `object_delete` |
| `Cleanup` | `stage_discard` | part of the failed call; `deny_cleanup` for `Failed` |
| `Crash` | stop calling, compute `after` from the recorded syncs | recorded events must begin with the traced steps |

`raven.json`: `{"samples": 1000, "steps": 20, "seed": 12345, "verify": ["--backend", "tlc"]}`; TLC covered the whole draft (3,877 states). The runs `no_data_sync_run`, `no_ancestor_sync_run`, `early_success_run` and `hidden_failure_run` take a wrong step and expect a named invariant to fail; `plain_may_tear_run` shows that the old setting can tear. "Data and names not synced may be lost" is an assumption of the model.

### Replay: `odin/publish/replay` (package main, both executors, a new temporary directory per trace)

- The layout is `T/bucket/p/f`. For s3 `T` is the temporary directory; for objectfs it is the store root, `bucket` the bucket and `p/f` the key. `mine` directories are not created first; `foreign` and `durable` ones are.
- Both `sync` hooks call `disk.sync_full` and record device and inode of the descriptor, and what a reader finds at `f` at that moment. The disk of the runner is built from these records only: it knows which file or directory was really synced and whether that was before the rename. A failed sync is `EIO` from the hook, without a sync.
- Compared after every step for s3: op, outcome, both links, bytes on disk, name seen, name on disk, stage (from the real directory), `cleanupFailed`, and `after` for a crash. For objectfs at the end of the call: the list of synced roles with the name seen at each, error, `Write_State`, name and stage. Never take an actual value from the trace.
- s3 climbs past `T`. The runner repeats `stage_step` for the traced `Last` until the step returns `Last`, at most 64 extra ancestor syncs.
- Checked-in traces under `odin/publish/replay/traces`: the four right runs (`durable_run`, `parent_sync_failed_run`, `remove_run`, `plain_may_tear_run`) and two simulated traces for successful cleanup and a reported remnant. The minimized absent-object unlink failure is in `tests/regression`.
- Register `"odin/publish/replay": {"models": ["odin/publish/model/publish.qnt"]}` under `replays`.

## Tests with expected values

| Test | Expected |
| --- | --- |
| `publish`: all 7 × 3 × 2 cells | the table above; `Stop` never changes |
| `disk`: `sync_full` on a file and a directory; closed descriptor | 0, 0; `EBADF` |
| `disk`: chooser with stub calls: `ENOTSUP`, `ENOTTY`, `EINVAL`; `EIO`; `EINTR` twice | fallback called once; `EIO`, no fallback; third try, 0 |
| `disk`: climb from `T/a/b` | inodes of `a`, `T`, …, then `Boundary`; open descriptors as before |
| s3: durable into `T/bucket/p/f` with new bucket and parent | syncs: stage, bucket, `T`, …, `p` last; the name is visible only at the last; `durable` true |
| s3: same download, setting off | no call of `sync` with a directory; result `durable` false; mode and bytes as before |
| s3: sync 1 fails; sync 2 fails; `Close`; `Rename` | `File_Io`, `published` false, old bytes, no stage left |
| s3: last sync fails | `File_Io`, `published` true, new bytes, no stage left, no leak |
| s3: `Rename` and `Unlink` fail | `File_Io`, `cleanup_failed` true, old bytes, one stage file |
| s3: real write failure through `on_stage` | error, not retried, old bytes, no stage left |
| s3: 503 and then 200, durable | the second stage is durable too |
| s3: a new or existing ancestor that cannot be opened | `File_Io` before rename |
| s3: the rows with syncs, for `download_file_parallel` with 1 and 3 parts | the same |
| objectfs: put bytes, put file and export into new directories | syncs: stage, all ancestors with the anchor, parent; `Durable` |
| objectfs: a plain store makes `p`, then a durable store writes `p/f` | the ancestors of `p` are synced although they existed |
| objectfs: every sync fails in turn, on put, export and delete | `Io`; `Unchanged` before the rename, `Published` after it; the content agrees |
| objectfs: delete fails at the parent sync and is repeated | first `Io`, `Published`; then `None`, `Durable`, one sync |
| objectfs: read-only, invalid key, alias | the old error and `Unchanged`, also when `state` held another value |
| objectfs: durable open with a failing sync | `Io`, no store, no open descriptor |
| both: allocation sweep over a durable stage | no leak, no stage left |

Existing tests stay unchanged; the call sites of Bukko (`store_open` with five arguments, `object_delete(sc, key)`) must compile as they are. Add one test with exactly these forms.

## Mutation controls

`odin/publish/replay/replay_test.odin` runs the checked-in traces with wrong executors and expects a state mismatch in the named field:

1. the hook skips the last sync and returns 0: `nameDisk`;
2. the hook skips an ancestor: `links`;
3. the hook skips the stage: `dataDisk`;
4. s3 begins with the setting off on a durable trace: `dataDisk`;
5. the discard is left out: `stage`;
6. objectfs is opened without `durable` on a durable trace: list of syncs.

Once, in a scratch copy, change `advance` (rename before the ancestors; `Durable` after a failed parent sync) and each executor (sync after the rename; no parent sync), and record in `implementation.md` which check failed.

## Tasks and documents

- New task `test:publish`, also in `depends` of `test`: `odin test` with `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -vet` for `odin/publish`, `odin/publish/disk` and `odin/publish/replay` (`-vet-packages:main`). It depends on `build:port-raven` and `build:tls`.
- `verify:packages` gets one line: `odin/publish/disk` and `odin/publish` with `--forbid` for `odin/s3`, `odin/objectfs` and the HTTP package. The old lines stay.
- Bring up to date: `README.md`, `ODIN-PACKAGES.md`, `ODIN-MIGRATION.md`, `docs/migration/ravenuse-soko.md`, and `design.md`, `implementation.md` and `tests.md` of both packages.

## Not proven

The replay models the loss of unsynced data. The model assumes that a successful full sync is kept by the drive and that a rename is atomic in the file system. Where `F_FULLFSYNC` is not supported, `Durable` is only as strong as `fsync`. Directories made by a call that failed may remain, as before.

Durability assumes stable directory paths during publication and a pre-existing
trusted anchor for objectfs. Concurrent writes to the same destination can
supersede a published value.
