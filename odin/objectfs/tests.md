# objectfs test report

## Rounds 2 and 3 status (supersedes the round 1 text below)

Round 2 evidence (`review.md`, logs `.raven/objectfs-review2-*`): 66/66 native tests under
`-vet` with memory tracking and 0 leaks, Quint check, simulation and exhaustive TLC, and replay
of 3 checked-in plus 30 generated traces all passed. The coordinator verified 55 theorems and
runs 100 generated replays in `mise run test:storage-proofs`.

Round 3 added, **not compiled or run** (the session could not execute `odin`/`mise`/`raven`;
the commands are in `implementation.md`):
`test_allocation_failure_store_open_and_large_object_etag` (`round2_test.odin`; sweeps
`store_open` and the above-4 MiB stat ETag path through `head`) and `replay/same_keys_test.odin`
(`test_same_keys_is_symmetric_set_equality`, `test_same_keys_rejects_duplicates_on_either_side`;
run with `odin test odin/objectfs/replay`). The `fstat` `EINTR` retry in `open_object` has no
test because Darwin does not return `EINTR` there.

New tests (`round2_test.odin` unless noted):

| Test | Finding |
| --- | --- |
| `test_regular_file_at_bucket_is_access_denied_on_every_path` | 1 |
| `test_list_max_keys_zero_validates_the_bucket` | 3 |
| `test_concurrent_cleanup_failures_report_their_own_primary_error`, `test_primary_error_is_per_call_and_reset` | 2 |
| `test_allocation_failure_put_bytes_never_publishes_partial_results`, `..._put_file_...`, `..._reads_release_everything`, `..._export_keeps_the_old_destination` | 4 |
| `test_listing_releases_duplicate_directory_entries`, `test_sort_unique_keys_releases_dropped_duplicates` (`names_test.odin`) | 4 |
| `test_bucket_ipv4_matches_rust_parse` (`names_test.odin`) | 5 |
| `store_test.odin` import-directory expectation now `Invalid_Input` | 7 |
| `integration_test.odin` read-only root below a regular file now `Access_Denied` | 1 |
| hook state via `Fault.user`; grow test asserts append and `size == 75000`; independent ETag vector | 10 |

Executable replay and model: `replay/main.odin` with `replay/traces/*.itf.json` (see
`implementation.md` for the build and run commands and the list of what is compared).
Lean additions: `joinAll_splitSlash`, `ValidSplit` rejections, `effLimit_*`, `pickCursor_*`,
`after_after`, `token_feed`.

Known remaining gaps: the differential test still models single-bucket byte puts; parent-swap
confinement is exercised only during `put_file`.

## Listing (`listing_test.odin`)

| Test | Check |
| --- | --- |
| `test_walk_denied_during_lookup` | A mode change during the walk makes the first or the second `lstat` fail: the listing reports `Access_Denied`. |
| `test_walk_stat_fault` | An I/O error at each entry in turn fails both list calls. |
| `test_listing_omitted_and_strict` | Counts, tokens and limits with one denied object, the strict form, and the old calls. |
| `test_listing_omitted_across_pages` | 1001 objects, first and last denied: 999 ids and a count of 2. |
| `test_listing_vanishing_names_and_token` | Files and directories that vanish during the walk or before the metadata read. The token still moves on. |
| `test_listing_replaced_by_link` | A link put in place of a directory or object is not followed; the object counts as omitted. |
| `test_page_bounds_exhaustive` | Counts 0 to 9, every cursor position, limits -1 to 11 against a linear filter. |
| `test_listing_denied_allocation_sweep` | Every allocation fails in turn, with and without `strict`: no leak. |

Tests that rely on file modes return early for a user that modes do not bind. The replay runners
have mutation controls in `replay/mutation_test.odin` and `replay_listing/mutation_test.odin`.
Changes between the two `lstat` calls of one walk are covered here, not by the model.

## Status (round 1 text, kept for history; superseded by the section above)

**The tests added in this pass had not been compiled or run when this was written.** In that session every command
that runs `odin` or `mise` (including `odin version`) was refused for lack of approval, and the
Odin install directory is outside the readable workspace. No result below is a pass claim for
the new files. Static review of the code and the new tests is all that was done here.

| Check | Status | Log |
| --- | --- | --- |
| Native `odin test` including the new files | **not run** | none |
| Standalone Lean (`proofs/ObjectFs.lean`) | not run here | see "Earlier evidence" |
| Quint check / verify (`model/objectfs.qnt`) | not run here | none |

### Earlier evidence from other processes (not produced by me)

These logs exist under `.raven` and were written before the new test files and before my one
implementation edit. They cover only the original 32 tests.

* `.raven/objectfs-integration.log` (23:48): 32 tests, 3 failed (cleanup denial reported `Io`,
  `count_stages` returned -1, `seen` was 5 not 6 in the pagination test).
* `.raven/fs-coord.log` (23:51): 32 tests, all passed, 10 runner threads. This shows the original
  package compiles on Odin dev-2026-12 and that the runner executes tests in parallel.
* `.raven/fs-proof.log` (23:52) shows Lean errors from deprecated `if_pos`/`if_neg`, and
  `.raven/fs-proof2.log` (23:52) reports `axiom audit ok ... 27 theorems`, written after the
  proof file's last edit at 23:52:22. I did not re-run either.

### Commands to run (repository root, foreground, record each exit status and log)

```sh
mkdir -p .raven
mise exec -- odin test odin/objectfs -out:.raven/objectfs-test-bin > .raven/objectfs-native.log 2>&1; echo "native exit=$?"
mise exec -- raven-lean prove odin/objectfs/proofs/ObjectFs.lean > .raven/objectfs-lean.log 2>&1; echo "lean exit=$?"
mise exec -- raven-quint check odin/objectfs/model/objectfs.qnt > .raven/objectfs-quint-check.log 2>&1; echo "quint check exit=$?"
mise exec -- raven-quint verify odin/objectfs/model/objectfs.qnt --backend tlc --invariant safe > .raven/objectfs-quint-verify.log 2>&1; echo "quint verify exit=$?"
```

`design.md` names `-out:.raven/objectfs-tests`, but that path is currently a directory of old
fixtures, so the binary is written to `.raven/objectfs-test-bin` instead. Fixtures live in
`.raven/objectfs-fixtures/<test>/`, which is recreated per test. Run from the repository root;
paths are relative to it. To run one new file's tests, use
`-define:ODIN_TEST_NAMES=objectfs.<test name>,...`.

## Implementation change

One edit in scope, `store.odin` `each_entry`: `errno` is now cleared before every `readdir`
call, not once before the loop. `readdir` returns nil for both end-of-stream and failure and
only `errno` tells them apart. Visitors such as `collect_name` allocate, and an allocator call
that leaves `errno` set would have turned a clean end of directory into a spurious `.Io`.
This is untested like the rest of this pass.

## What was added

Four new files, all `#+build darwin`, reusing the fixtures and helpers in `store_test.odin`.
Every fixture name is unique, because the runner is parallel.

### `differential_test.odin`: oracles that share no code with the implementation

| Test | Oracle |
| --- | --- |
| `test_diff_range_select_against_byte_scan` | Visits every index and keeps those inside `[a,b]`. Sizes 0 to 8 against bounds including `u64` max and max-1, plus closed-form checks for sizes and bounds up to `u64` max. The arithmetic is proved in `odin/decimal`. |
| `test_diff_sort_and_pagination_against_naive_model` | Hand-written unsigned byte comparison, insertion sort with dedupe, and filter-then-take paging. 300 seeded rounds with cursors that exist, are random or are absent, limits 0 to 5, and a drain with limits 1 to 4. Keys include `/`, `.`, `é`, byte `0xff`, and capital `A`. |
| `test_diff_rust_invalid_key_table_on_every_operation` | The 11 invalid keys from the Rust adapter's `path_traversal_and_invalid_keys_rejected`, against head, get, delete, put, put_file, stream and export. Nothing may be created in the bucket, import or outside directories. |
| `test_diff_store_against_in_memory_model` | 300 seeded random put, delete, get, head and list operations against a plain map, with a pool of 11 keys that never prefix one another. Checkpoints cover head size and MD5 ETag, bytes, and listings for 9 prefixes at limits 1 to 4 and 1000. It then reopens writable and read-only and re-verifies. Each object must be a raw file at `<root>/<bucket>/<key>`. No stage may remain. |

Seeds are fixed in the source (`0x50C00B1E`, `0xB0CC0`), so a failure reproduces exactly.

### `boundary_test.odin`

| Test | Boundary |
| --- | --- |
| `test_boundary_digest_vectors_beyond_one_block` | MD5 and SHA-256 of one million `a`, the two-block FIPS message, the RFC 1321 alphabet strings, and hex edge bytes. |
| `test_boundary_chunk_edge_sizes_agree_across_paths` | Sizes 0, 1, 65535, 65536, 65537, 131071, 131072, 131073 through put bytes, put file, head, get, stream (chunk at most 64 KiB) and export. SHA-256 and MD5 are checked against the one-shot digest functions. |
| `test_boundary_ranges_across_chunk_edges` | Ten satisfiable ranges across the 64 KiB seam and to `u64` max, through get, stream and export. Five unsatisfiable ones, including exactly at EOF and reversed. Full-object metadata is retained. |
| `test_boundary_key_length_limits_at_the_store` | Keys of exactly 1024 bytes (ASCII, and multibyte) are stored, listed, read and deleted. 1025 is refused by every operation and creates nothing. A 255-byte name works. A 256-byte name, or directory name, is `Invalid_Input`, not `Io` and not absence. |
| `test_boundary_page_size_edges_999_1000_1001` | 999, 1000 and 1001 matching files (seeded with plain writes) at the default limit. Exact final page with no token, truncated page with the last key as token, and the one-key tail. Also a limit above the cap, limit 0, and limit 1. |
| `test_boundary_cursor_precedence_and_prefix_edges` | 18 table rows: token beats start-after, absent cursor, cursor equal to the last key, partial-component and trailing-slash prefixes, case-sensitive prefix, cursor outside the prefix, exact final page, and a deleted cursor. |
| `test_boundary_listing_skips_foreign_entries_but_keeps_dot_names` | Upper-case staging alias, staging-named subtree, backslash and control-character names are skipped and unaddressable. `.hidden` and `..x` are valid keys. A directory at a key is absent, cannot be overwritten, and survives a delete. |
| `test_boundary_nested_import_export_paths_and_malformed_locations` | Nested import and export locations, replacing export with a range, and eight malformed locations on both import and export. |
| `test_boundary_parent_swapped_for_a_link_during_put_stays_pinned` | Fills the "parent swap after open" gap. During the copy the destination parent is renamed away and a link to an outside directory takes its place. The put must land in the original directory, leave the outside directory and its sentinel untouched, and later operations through the link must be `Access_Denied`. |
| `test_boundary_growing_import_source_digest_describes_published_file` and the shrinking twin | Fills the "source changes during copy" gap with one hook after the first chunk: append 5000 bytes, or truncate to 1000 bytes. Size, SHA-256 and ETag must describe the published file exactly. |

### `alloc_test.odin`: allocation and handle behaviour

All public calls take an explicit allocator and use it for scratch as well as results, so a
tracking allocator passed to a call sees the call's whole footprint.

| Test | Check |
| --- | --- |
| `test_alloc_every_result_is_released_with_its_own_allocator` | Every operation (including range, stream, export, paging, list ids, and absent or invalid requests) leaves nothing live and causes no bad free after results are destroyed. |
| `test_alloc_injected_failures_release_everything_and_keep_old_bytes` | Every fault point (write, read, sync, close, rename) crossed with put bytes, put file, export, get, stream, list and head. Nothing leaks. The object and an existing export target hold exactly the last successful write. No stage remains. A denied cleanup yields `Cleanup_Failed` and one hidden stage. |
| `test_alloc_transfer_memory_is_bounded_for_multi_megabyte_objects` | A 3 MiB object streamed, imported, exported, put from bytes and headed. Peak tracked memory stays at or below 256 KiB (4 transfer chunks), and nothing leaks. |
| `test_alloc_repeated_operations_leak_neither_memory_nor_descriptors` | 400 iterations of about 14 operations each, successes plus expected failures plus an injected rename fault every tenth. Zero unexpected errors and zero live allocations. A descriptor leak of one per operation would exhaust the default 256 limit and show as errors. Descriptors are not counted directly, because tests run in parallel threads. |

### `integration_test.odin`

* `test_integration_session_across_reopen_and_modes`: opens a missing nested root, imports from
  a nested location, checks put and head content types (blank kept as binary, explicit type
  trimmed, `.PDF` inferred), list ids, and the exact on-disk layout with no sidecars. Reopens
  read-only (reads and exports work, put, delete and put_file return `Read_Only`, no mutation),
  then writable with a second independent bucket.
* `test_integration_store_open_edge_cases`: malformed roots and buckets fail before touching the
  filesystem, read-only never creates, a regular file or dangling link in the root path is
  refused, a file at the bucket path is refused, `store_close(nil)` is safe, repeated reopen.
* `test_integration_competing_writers_to_one_key`: 8 threads put different payloads to one new
  key. Exactly one complete version survives, the ETag matches it, and no stage remains.

There is no network service in this package, so no loopback listener exists to test.

## Acceptance matrix coverage

| Design row | Covered by |
| --- | --- |
| Layout and scope | original layout test, integration session, model layout oracle |
| Validation | original validation tests, Rust key table, key-length limits |
| Confinement | original link and FIFO tests, parent swap, root and bucket edge cases |
| Absence and permissions | original tests, read-only integration, directory-at-key |
| Byte and file parity | chunk-edge sizes, growing and shrinking sources, 3 MiB bounded memory |
| Metadata | chunk-edge digests, integration content types, original 4 MiB test |
| Ranges | exhaustive scan oracle, chunk-seam ranges, `u64` max |
| Pagination | 999/1000/1001, cursor table, model listings, naive paging oracle |
| Atomicity | injected faults across all write paths with leak and old-bytes checks |
| Concurrency and lifetime | competing writers, original concurrency tests, tracking allocator |

## Likeliest first-run failures

Because nothing was compiled, expect to fix these first. Each is a place where I relied on
something I could not check.

* **Compile:** `strings.concatenate`/`strings.clone` used as single-value calls (the production
  code does the same), `inject_at`, `delete_key`, `Tracking_Allocator.peak_memory_allocated` and
  `.bad_free_array` (the sibling package `odin/sigv4` uses `bad_free_array`), `t_open` called with
  two arguments through a `#c_vararg` declaration, and `Maybe(u32)` fields set from `max(u32)`.
  Test loop variables are named to avoid shadowing the `c` package.
* **Behaviour assumed from reading the code, to be confirmed by the run:**
  a 256-byte name returns `Invalid_Input` (`ENAMETOOLONG` through `map_errno`); a dangling-link
  root fails with some error but never creates its target; the parent-swap link target
  `../../outside` resolves from the bucket directory; the first source read returns a full
  64 KiB so the grow and shrink hooks fire between chunks; head on a 3 MiB object allocates only
  one transfer buffer at a time.
* **Time:** the page-edge test lists three trees of about 1000 files and the model test does 300
  fsynced puts. Each should take seconds, but I have no timing.

## Limitations that remain

* No test runs on `amd64` (`$INODE64` link names are unexercised) or on a case-sensitive volume;
  the alias tests only observe a difference on the default case-insensitive APFS.
* Parent swap is tested for put only. There is no hook inside export to substitute a
  directory mid-operation. Listing has one, `Fault.on_list`.
* Several stores over one root are outside the design's contract (mutations are serialized by
  one store's mutex), so concurrent creation across independent stores is not asserted.
* Permission-denied tests do nothing observable when run with privileges that bypass modes.
* Digest checks use published vectors and split-invariance. There is no second MD5 or SHA-256
  implementation to compare against, because I could not confirm a `core:` import path.
* The ETag of objects above 4 MiB has no independent vector. It is checked only against the same
  stat-derived helper (original 4 MiB test).
* `odin test odin/objectfs` does not check the Lean proofs and Quint models. `raven verify` does,
  and it replays their traces on the real store.

## Durable writes

`durable_test.odin` exercises open syncs through the trusted base, new and
existing parents, byte and file puts, exports, each staged sync failure,
unlink failure, idempotent deletion and allocation failure. The shared Quint
replay drives real puts and deletes, records which descriptor was synced and
checks the terminal publication state and stage cleanup.
