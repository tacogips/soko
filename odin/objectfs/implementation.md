# objectfs implementation notes

Odin port of the simple local directory adapter (`local_dir.rs`) and Bukko's local object
store, built from `design.md`. macOS only. Odin core and libSystem only: no curl, no Rust
runtime, no network, no database.

## Checks

```sh
mise run test:storage          # the native tests of this package and tests/storage, among others
mise run test:storage-proofs   # the tests of both replay runners, with their controls
mise exec -- bin/raven verify odin/objectfs   # proofs, models with TLC, generated and checked-in traces
```

The native tests need the repository root as the working directory. Fixtures live under
`${RAVEN_OUTPUT_DIR}/objectfs-fixtures/<test>/{store,io,outside}` and are made anew for each test.

Allocation fault injection (`round2_test.odin`): `Fail_Alloc` wraps a tracking allocator and
fails exactly the N-th allocation; `alloc_sweep` repeats an operation with N = 1, 2, ... until
a run completes without the injected failure. For `put_bytes`, `put_file`, `head`, `get`,
`stream`, `list`, `list_ids` and `export` every run must leak nothing, report
`Out_Of_Memory` exactly when an allocation failed, and leave the object either entirely old
or entirely new with no stage left beside it (export: the old destination survives).

## Files

| File | Purpose |
| --- | --- |
| `names.odin` | Pure code: bucket/key validation, slash splitting, `range_select`, `page_bounds`, sorting, MIME table, ETag source text. No OS calls. |
| `paging/paging.odin` | Pure search and window arithmetic of one page, without strings, so that Raven can extract it. |
| `digest.odin` | MD5 (own implementation, RFC 1321), SHA-256 via `core:crypto/sha2`, hex, running `Digests` with overflow-checked byte count. |
| `sys_darwin.odin` | libSystem declarations (`openat`, `fstatat`, `mkdirat`, `unlinkat`, `renameat`, `pread`, `fdopendir`, ...), errno, `Stat`, `Dirent`. |
| `store.odin` | `Store`, `Scope`, directory-relative walking, reads and streams. |
| `stage.odin` | Staged writes, cleanup and execution of the shared publication machine. |
| `write.odin` | Put, export, delete and their per-call publication state. |
| `listing.odin` | `object_list` (paged) and `object_list_ids` (Bukko `list_prefix`). |
| `names_test.odin`, `store_test.odin`, `boundary_test.odin`, `integration_test.odin`, `differential_test.odin`, `alloc_test.odin` | Native tests. |
| `durable_test.odin` | Order and failures of the syncs. |
| `round2_test.odin` | Regressions for the findings of the second review: non-directory bucket, `max_keys = 0`, concurrent failure reporting, allocation fault injection. |
| `listing_test.odin` | Walk errors, denied and vanished objects, strict listing, exhaustive `page_bounds`, allocation sweep. |
| `replay_listing/` | Replay of `model/listing.qnt`: paged listings while files change, with mutation controls. |
| `replay/main.odin`, `replay/traces/*.itf.json` | Executable ITF replay of the Quint model against a real isolated store, and checked-in regression traces. |
| `proofs/ObjectFs.lean` | Standalone Lean 4 proofs about a model of the algorithms. |
| `paging/proofs/` | `Paging.lean`, extracted from the shipped package, and theorems about it in `Page.lean`. |
| `model/objectfs.qnt`, `model/listing.qnt` | Quint models of object replacement and of paged listing. |
| `design.md` | Reviewed invariants. |

## Public API (package `objectfs`)

```odin
trusted_dir_open(path) -> (Trusted_Dir, Error)      // the only place a symlink is followed
trusted_dir_close(^Trusted_Dir)
store_open(base, root_rel, default_bucket, read_only := false, allocator, durable := false) -> (^Store, Error)
store_close(^Store)
store_scope(store, bucket) -> (Scope, Error);  store_default_scope(store) -> Scope

object_put_bytes(scope, key, data, content_type, allocator, primary: ^Error = nil, state: ^Write_State = nil) -> (Put_Result, Error)
object_put_file(scope, key, src_dir, src_rel, content_type, allocator, primary = nil, state = nil) -> (Put_Result, Error)
object_head(scope, key, allocator) -> (Object_Meta, found: bool, Error)
object_get(scope, key, rng: Maybe(Range), allocator) -> (Object_Meta, []u8, Error)
object_stream(scope, key, rng, sink, user, allocator) -> (Object_Meta, Error)
object_export(scope, key, rng, dest_dir, dest_rel, allocator, primary = nil, state = nil) -> (Object_Meta, Error)
object_delete(scope, key, state = nil) -> Error
object_bucket_remnants(scope) -> (int, Error)       // hidden stages left by Cleanup_Failed (diagnostics, replay)
object_list(scope, List_Request, allocator) -> (List_Page, Error)
object_list_ids(scope, prefix, allocator, strict := false, omitted: ^int = nil) -> ([]Object_Id, Error)
```

`*_destroy` procedures release results with the allocator they were created with; results do
not depend on the store, so they may outlive `store_close`.

### Error mapping (matches the Rust contract)

| Situation | Result |
| --- | --- |
| Missing bucket/object, `head` | `found = false`, no error |
| Missing bucket/object, `get`/`stream`/`export` | `Not_Found` |
| `delete` of a missing object, bucket or a directory at the key | success, nothing removed |
| Directory at a read key | absent; at a write key `Access_Denied` |
| Regular file at the root, a root component or a bucket (any operation, either open mode) | `Access_Denied` (never absence) |
| Regular file as a key *parent segment* inside a bucket | absent on reads/delete, `Access_Denied` on writes |
| Directory as an import source (`object_put_file`) | `Invalid_Input` |
| Allocation failure | `Out_Of_Memory`, nothing published, nothing leaked |
| Symlink, FIFO, socket, device (leaf, parent, bucket, root, import, export) | `Access_Denied` |
| `EACCES`/`EPERM` | `Access_Denied`, never absence |
| `put`/`delete` on a read-only store | `Read_Only`, before any mutation |
| Invalid bucket/key/relative path, filesystem name too long | `Invalid_Input` |
| Unsatisfiable range | `Range_Not_Satisfiable` |
| Case/normalization alias of an existing entry | `Alias_Conflict` |
| Failed operation whose own stage could not be removed | `Cleanup_Failed` (the cause is written through the call's own `primary` out-parameter) |
| Everything else | `Io` |

## How the design invariants are implemented

1. **Identity and scope.** Layout `<root>/<bucket>/<key>`, raw bytes, no sidecars; keys are
   used verbatim (a seeded `documents/aa/source.pdf` is read in place, no prefix added).
   Validation is in `names.odin` and runs before any filesystem access. Bucket: 3-63 bytes of
   `[a-z0-9.-]`, alphanumeric ends, no `..`/`-.`/`.-`, and not a Rust `Ipv4Addr::from_str` literal (four decimal octets 0..=255,
   1-3 digits, no leading zeros: `1.2.3.4` is refused, `999.999.999.999` and `01.2.3.4` are
   accepted). Key:
   1-1024 bytes, valid UTF-8 of XML 1.0 characters, no empty/`.`/`..` component, no
   backslash, no NUL, no component with the ASCII-case-insensitive prefix `.soko-tmp-`.
2. **Directory authority.** `walk_dirs` opens one component per `openat(O_DIRECTORY |
   O_NOFOLLOW | O_CLOEXEC)`, creates with `mkdirat` and reopens with the same flags (also
   after `EEXIST`). No joined path reaches the OS. Leaves are inspected with
   `fstatat(AT_SYMLINK_NOFOLLOW)`; reads open `O_NOFOLLOW | O_NONBLOCK` and re-verify the type
   with `fstat` on that descriptor, which then serves metadata, hashing and data. Delete is a
   checked `unlinkat(flag 0)`. Listing uses a fresh directory stream per directory
   (`openat(".")` + `fdopendir`) and descends only through checked descriptors.
   Import/export use the same walker under a caller-supplied `Trusted_Dir`; a key never
   selects an external path. The store root is pinned below a trusted base directory
   (`store_open(base, root_rel, ...)`): every component of `root_rel`, the bucket included, is
   walked without following links.
3. **Publication.** Byte put, file put and export stage `.soko-tmp-<16 hex>` (mode 0600,
   `O_CREAT|O_EXCL|O_NOFOLLOW`) beside the destination, retry collisions with fresh
   randomness without touching the colliding file, stream through a 64 KiB heap buffer
   (EINTR, short writes, zero progress = failure), `fsync`, `fstat` the staged inode, close
   (checked), prepare all owned results, then under `Store.mu` recheck the destination and
   publish with one same-parent `renameat`. Failures before the rename close handles, unlink
   only this operation's stage via the parent descriptor, preserve the old destination and
   report cleanup failures. A source that changes during copy yields mixed bytes but the
   returned size and SHA-256 describe exactly what was written (single source handle).
4. **Reads and metadata.** `range_select` accepts exactly `start <= end && start < size`,
   length `min(end, size-1) - start + 1`, never `end + 1`. Bytes and streams share it; short EOF
   is `Io`. Metadata always describes the whole object. Put returns the SHA-256 of the payload;
   ETags are unquoted: lowercase MD5 through 4 MiB, otherwise the first 32 hex digits of
   SHA-256 over decimal `inode:size:mtime_ns` (128-bit epoch nanoseconds, 0 before the epoch).
   Put derives it from the staged inode, export reports the source identity.
5. **Listing.** One walk collects eligible keys (skips links, special files, staging names,
   non-UTF-8 and otherwise invalid managed names; an entry that vanished is skipped, any
   other error of the walk ends the listing),
   sorts them in unsigned byte order, then `page_bounds` applies the cursor (nonempty token,
   else nonempty `start_after`) and the limit (default 1000, cap 1000, 0 = empty terminal
   page). Metadata is read only for the returned page; entries that vanish meanwhile are
   skipped. A denied metadata read is counted in `omitted`, or ends the call with
   `Access_Denied` when `strict` is set. The next token is the last chosen key, whether or not
   its entry was returned, and only present when truncated.

### Deliberate choices and deviations

* **Alias detection** scans the parent directory for an entry with exactly the requested bytes
  whenever lookup finds one (existing directory components, existing leaves; reads, writes,
  deletes). A miss is rescanned once to tolerate concurrent rename-over. This is O(entries in
  the parent) per existing component, and needs no volume probing. New names (lookup says
  absent) are not scanned.
* **Staging reservation** is enforced for keys and export destinations; listing skips the
  same names, including a whole directory named like a stage.
* **Exports** create missing parent directories (like Bukko's `create_dir_all`) and the
  published file keeps mode 0600 from the stage. Exports accept an optional range.
* **MD5** is implemented in `digest.odin` and checked against RFC 1321 vectors in the tests.
* **libSystem** is bound directly in `sys_darwin.odin`, not through `core:sys/posix`. The layouts
  of `Stat` and `Dirent` follow the 64-bit-inode Darwin ABI, and an `#assert` fixes the size of
  `Stat`. The `$INODE64` link names for amd64 are untested.
* **The mutation lock** (`Store.mu`) serializes directory creation, the commit recheck+rename
  and delete within one store. It does not coordinate separate processes (design: the
  deployment excludes foreign writers).
* **Out of scope** as in the design: delimiter grouping, multipart, packed storage, mount
  registry, cache management and key minting.

## Tests in `names_test.odin` and `store_test.odin`

Pure: bucket/key limits including multibyte 1024/1025, XML controls, surrogates, reserved
names; segment round trip; `range_select` boundaries up to `u64` max; pagination bounds and
lossless drain; sorting in byte order; MIME table; MD5/SHA-256 vectors; chunked vs one-shot
digests and counter overflow; ETag source text and 128-bit epoch math.

Filesystem (isolated trees under `${RAVEN_OUTPUT_DIR}/objectfs-fixtures`), mapped to the design matrix:

| Matrix row | Tests |
| --- | --- |
| Layout and scope | `test_seeded_layout_and_scopes`, `test_bytes_roundtrip_head_delete` |
| Validation | `test_validation_causes_no_mutation` |
| Confinement | `test_symlinks_and_special_files_are_rejected`, `test_import_and_export_confinement` |
| Absence and permissions | `test_read_only_mode`, `test_denied_parent_is_not_absence` |
| Byte/file parity | `test_byte_and_file_parity` (0, 1, 64 KiB +-1, 300000), `test_import_uses_a_single_source_handle` |
| Metadata | `test_etag_boundary_at_4_mib` (4 MiB vs +1, put/head/get/list agreement) |
| Ranges | `test_ranges`, `test_streaming_is_bounded_and_abortable` |
| Pagination | `test_pagination_over_1105_keys` (1000 + 105, 1106 total, limits, deleted cursor, foreign files) |
| Atomicity | `test_failed_puts_keep_old_bytes_and_clean_up`, `test_cleanup_denial_is_reported_and_stage_stays_hidden`, `test_stage_collision_is_retried_without_touching_the_other_file`, `test_failed_exports_preserve_existing_destination` |
| Concurrency and lifetime | `test_24_concurrent_puts_share_a_new_parent`, `test_concurrent_replacement_never_exposes_partial_files`, `test_results_outlive_the_store` |
| Aliases | `test_case_alias_never_replaces_another_id` (passes on case-sensitive and -insensitive volumes) |

Fault injection (`Store.fault`, zero in production): failure at write/read/sync/close/rename,
skip counts, short writes, simulated `EINTR`, zero-progress write, staging-name collision,
cleanup denial, and a hook after each source chunk (used to swap the import path mid-copy).

[tests.md](tests.md) describes the other test files and lists what is not covered.

## Proofs and model

`proofs/ObjectFs.lean` (no `sorry`, admits, axioms or bindings): `rangeSelect` rejection and
acceptance, exact bounded length, u64 non-overflow (`rangeSelect_fits_u64`); `splitSlash` /
`join1` decomposition and reconstruction (`split_join`, `join_injective`); pagination
(`page_continues`: keys after the token are exactly the remainder; `page_progress`;
`page_lossless`; `drain_eq`: concatenated pages equal the list). Scope is arithmetic and list
structure only and concerns a model. `paging/proofs/Page.lean` proves the extracted page
arithmetic: the search equals a linear filter and a truncated page moves the cursor forward.
`odin/decimal/proofs/Reading.lean` proves the arithmetic of `range_select` on the extracted code. Odin boundary vectors in the tests are the bridge; OS behaviour, digests and
allocation are not proved.

`model/objectfs.qnt` models two buckets with the same key, two values and two
competing writers: begin, sync, commit, fail_clean, fail_remnant (Cleanup_Failed with primary
`io`), read, head, list, delete, export and reopen; starts from empty or populated stores with
`op = "init"` and records the operation, all inputs (`in_writer`, `in_value`, `in_dest`, the
id) and all outputs in the post-state. Invariant `safe`: committed contents of the named id
change only at commit/delete (`stable_state`), no other id ever changes (`others_untouched`),
no partial bytes are readable or exported, read/head/list/export/delete semantics,
read-only rejection, well-formed stages, failure reports. TLC visits every
state within `raven verify`.

`model/listing.qnt` models one bucket with three keys, denied files and a blocked directory,
with one outside change between two pages or between the walk and the metadata read. Its
invariants say that a finished listing returned every steady key once or counts an omission,
that strict listings omit nothing, and that the cursor moves forward. `replay_listing/` drives
the real store with its traces, uses the token that the store returned, and reads the files
back from the disk. It needs an ordinary user, because it relies on file modes.

`replay/main.odin` is the executable replay of `objectfs.qnt`: it decodes ITF traces, seeds a real store under
a private `objectfs-replay-*` temporary directory, performs the public call named by each step from the traced
inputs alone, and compares outputs, the full committed contents of both buckets, hidden
remnant counts, exported files and the read-only flag with the traced state, plus an
independent non-interference check against its own snapshots. Three hand-authored traces are
checked in under `replay/traces/` (put/read/list/export/delete; Cleanup_Failed with a hidden
remnant and read-only reopen; read-only seeded store). Minimize a failing generated trace with
`raven quint shrink` and move it into `replay/traces/` as a regression case.

## Durable publication

Writable durable open syncs the default bucket and its ancestors through the
trusted base. Each put syncs the stage and walks from the destination parent
to the store root. Exports use the trusted export directory as their anchor.
The store mutex covers the destination recheck and the rename or unlink.
Syncs run outside the mutex. The caller owns the optional `Write_State`.
A sync failure after rename or unlink preserves `Published` and returns the
mapped error. A later delete of an absent leaf syncs the parent again, when
the parent exists.

## History: findings of the second review

[review.md](review.md) is the dated record of the third review, which found these resolved. The table says what was decided and which test holds it.

| # | Finding | Resolution |
| --- | --- | --- |
| 1 | Non-directory root/bucket read as absence | `walk_dirs(..., required)`: root components, the default bucket and every scoped bucket map `Not_Directory` to `Access_Denied` in all modes (open read-only/writable, head, get, stream, export, delete, list). Only a *key parent segment* inside a bucket stays `Not_Found`. Tests: `test_regular_file_at_bucket_is_access_denied_on_every_path`, updated `integration_test.odin`. |
| 2 | `Store.last_failure` data race | The field is gone. `object_put_bytes`/`object_put_file`/`object_export` take a trailing optional `primary: ^Error = nil`; on `Cleanup_Failed` the call writes its own cause through it (and sets it to `None` otherwise). `Store.fault` counters are now guarded by `Store.fault_mu` so fault injection is safe under threads. Tests: `test_concurrent_cleanup_failures_report_their_own_primary_error` (two threads, distinct causes `Io` and `Access_Denied`), `test_primary_error_is_per_call_and_reset`. |
| 3 | `max_keys = 0` skipped the bucket check | `object_list` opens and validates the bucket first, then returns the empty terminal page. Test: `test_list_max_keys_zero_validates_the_bucket` (file, symlink, denied, absent, healthy). |
| 4 | Unchecked allocation / duplicate leak | Every allocation in results, metadata, ETags, listing and transfer buffers is checked and mapped to `Out_Of_Memory` before publication (`clone_checked`, `hex_checked`, `stat_etag` now uses a stack buffer and returns an error). `sort_unique_keys(keys, free_dups, allocator)` releases dropped duplicates; the listing passes `true`. Tests: allocation fault-injection sweeps (below). |
| 5 | `looks_like_ipv4` over-rejected | Exactly Rust `Ipv4Addr::from_str`: four octets, 0..=255, 1-3 digits, no leading zeros. `999.999.999.999`, `256.0.0.1`, `01.2.3.4` are valid bucket names, `1.2.3.4` is not. Test: `test_bucket_ipv4_matches_rust_parse`. |
| 6 | Quint model | Small domain (2 buckets, same key, 2 values, 2 writers), `prev`/`history` replaced by `others`/`prior` (functions of committed state, so no state-space blow-up), non-empty initial states, `reopen`, `do_export`, `fail_clean`, `fail_remnant` (Cleanup_Failed with primary `io`), `bytes: partial` stages, strengthened non-interference, plus the executable `replay/` driver. |
| 7 | `put_file` of a directory returned `Not_Found` | `open_object` takes the directory error; `object_put_file` passes `Invalid_Input` (Rust: "source path is not a regular file"). Test updated in `store_test.odin`. |
| 8 | Syscall hardening | `fsync`/`fstat` of the stage loop on `EINTR`; `open_object` and `finish_stage` reject negative `st_size` with `Io` so every later `u64(st.size)` is safe; `open_dir_at` retries when an `ELOOP`/`ENOTDIR` entry turns out to be a directory (concurrent link replacement). |
| 9 | Lean correspondence | Added `joinAll_splitSlash` (right inverse), `ValidSplit` (the exact `split_slash` acceptance predicate: nonempty, no empty component, at most `MAX_SEGMENTS`) with rejection of empty input, empty components and a leading slash, `effLimit_*` (cap 1000, zero, default), `pickCursor_*`, and `after_after` / `token_feed` (feeding the emitted token back as the next cursor over the *whole* list yields the remainder). The binary search in `page_bounds` is proved on the extracted code in `paging/proofs`. |
| 10 | Test hygiene | Hook state moved from file-level globals to `Fault.user` structs; the growing-source test asserts the append happened and `res.size == 75000`; the shrinking test asserts the truncate happened; the ETag above 4 MiB is recomputed with `fmt` + the FIPS-pinned `sha256_hex`, independent of the package's helper. |
