# Local object storage for Bukko

Design review against the local Rust snapshots. The invariants below are implementation and test obligations. No implementation, proof or model run is claimed.

## Scope and sources

Build a synchronous local package for macOS with Odin dev-2026-12, Odin core and OS APIs only. Support byte and file puts, head, byte and file gets, inclusive ranges, delete and paged prefix listing. Keep the backend local. Exclude networking, curl, Rust runtime, database, packed storage, multipart, mount registry, cache management and key minting.

| Reviewed source under `.raven/` | Decision |
| --- | --- |
| `soko-baseline/crates/soko-adapters/src/{local_dir,lib}.rs` and `tests/local_dir_adapter.rs` in that crate | Preserve regular files, staging, metadata, ranges and sorted pagination. Replace path re-resolution with descriptor-relative operations. |
| `soko-baseline/crates/soko-s3-core/src/types.rs` and `bukko-storage/src/domain/object.rs` | Apply Bukko's bucket and managed key constraints before filesystem access. |
| `bukko-storage/src/storage/{mod,local_soko,keys}.rs` including local store tests | Expose Bukko absence semantics, normalized metadata and exact persisted IDs. Restrict listing to prefix and cursor. Delimiter grouping is outside this interface. |

## Reviewed invariants

### 1. Identity and scope

One store owns a root. One scope selects one validated bucket. The only managed layout is `<root>/<bucket>/<key segments>`, with raw file contents and no sidecars. For example, a seeded `bukko-library/documents/aa/source.pdf` remains readable in place. A configured prefix is already part of the key. Never prepend it again, decode escapes, trim names or normalize away unsafe segments.

* Bucket names contain 3–63 ASCII bytes from lowercase letters, digits, dots and hyphens. Both ends are alphanumeric. Reject IPv4 literals (exactly Rust `Ipv4Addr::from_str`: four decimal octets 0..=255 without leading zeros, so `999.999.999.999` is accepted and `1.2.3.4` rejected) and adjacent pairs `..`, `-.`, `.-`.
* Keys contain 1–1024 UTF-8 bytes of XML 1.0 characters. Split only on slash. Reject empty components, dot, dot-dot, backslash and NUL. Reserve components starting with `.soko-tmp-` for staging, including filesystem aliases. This tightens Rust direct access to match its listing exclusions.
* On case- or normalization-insensitive volumes, reject alternate spellings of existing entries by checking directory entry bytes under the parent. Serialize conflicting creates within the store so aliases cannot overwrite another ID. Fail closed if exact spelling cannot be established. Never silently truncate to filesystem limits.

Writable initialization prepares the root and default bucket. Open existing other buckets lazily and create absent ones only for puts. Read-only mode requires existing directories and rejects puts and deletes before any mutation. A missing bucket lists empty. Missing bucket or object yields absent head, successful delete and `NotFound` for either get. A directory at a read key is absent and cannot be overwritten or removed. Keep invalid input, read-only, denied access, unsatisfiable range and I/O failure distinct. Never turn permission or symlink errors into absence.

### 2. Directory authority

Pin the root by walking from an explicit trusted directory descriptor (or filesystem root), one component per `openat` with `O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`. Refuse symlinks including root ancestors and bucket. Use the same walk for key parents. On allowed creation use `mkdirat` and reopen with the same flags even after `EEXIST`. No joined path is passed back to the OS. Keep the final parent open through cleanup.

Inspect leaves with `fstatat(AT_SYMLINK_NOFOLLOW)`. Only absence permits a new leaf. Reject links, devices, sockets and FIFOs. For reads open with no-follow, close-on-exec and nonblocking flags and verify regular type by `fstat` on that descriptor. Use that same handle for metadata, hashing and data. Delete only a checked regular leaf with `unlinkat` without directory removal. List via independent directory streams and descend only through checked directory descriptors.

Caller file locations are separate trusted import/export directories outside managed storage. Walk relative components there with the same no-follow rules. Require an existing regular source. Prepare missing export parents as Bukko does, then stage beside the requested destination. A key never selects an external path.

The deployment owns the directory trees and excludes hostile directory relocation, hard-link injection, mount changes and foreign writers during operations. Coordinate mutations through one store. A pinned directory survives path replacement. A final name check and rename or unlink are separate operations, so no-follow prevents redirecting through a substituted link but cannot guarantee rejection of every concurrent substitution by another process.

### 3. Publication and streaming

For byte put, file put and file export, create a private sibling `.soko-tmp-<16 random hex digits>` using exclusive no-follow creation and mode 0600. Retry collisions with fresh randomness. Never clean up a colliding name. Stream file transfers with a bounded 64 KiB buffer. Handle interrupted calls and short writes, fail on zero write progress, and count and hash exactly the bytes successfully copied from one source open. A changing import source may yield mixed bytes, but the returned digest must describe the published file.

Sync the staged file, capture its final stat, prepare owned results and check close before committing. Recheck destination type and spelling under the mutation lock. A same-parent `renameat` is the sole publication point. Readers see complete old or new files. Derive put metadata from the staged inode so another replacement cannot change the answer. A successful delete takes effect at unlink.

On precommit failure close handles and unlink only this operation's stage via its parent. Preserve the prior destination, report cleanup failures and allow empty created parents to remain. Disarm cleanup after commit. Never sweep another writer's stage. Atomic visibility does not guarantee directory persistence after power loss. Crash remnants stay hidden.

### 4. Read and metadata agreement

For size `n` and inclusive unsigned bounds `a,b`, accept exactly `a <= b && a < n`. Then copy `min(b,n-1)-a+1` bytes from offset `a`. Check before subtraction. Never compute `b+1`. An unrestricted empty read succeeds. Use the same selection for byte and streamed output. Short EOF is an error. Return full object metadata even for a range or export.

* Put returns ID, exact u64 size, lowercase SHA-256 of the payload, ETag and trimmed content type with blank mapped to `application/octet-stream`. Reads have no stored SHA-256. Infer MIME from the final extension using Soko's ASCII-insensitive table and binary fallback. Last modified is Unix seconds as i64, zero if unavailable or before epoch.
* Through 4 MiB inclusive use lowercase MD5 over the whole object. Above that use the first 32 lowercase hex digits of SHA-256 over decimal ASCII `inode:size:mtime_ns` with epoch nanoseconds or zero. Use wide checked timestamp arithmetic. Soko quotes tags and Bukko exposes them unquoted. Use the latter at this boundary. Hash small objects before repositioning for a range. Export reports the source identity.

### 5. Listing and progress

Walk only the selected bucket. Skip links, special files, invalid managed names and staging subtrees. Skip an entry that vanished and stop on any other error of the walk. Match the literal UTF-8 byte prefix, including empty, partial and trailing-slash prefixes. Prefix and cursor are comparisons only, never paths. Sort unique matching keys by unsigned byte order. Take keys strictly greater than the nonempty continuation token, falling back to nonempty start-after when supplied.

Default to 1000 entries and cap a u32 request at 1000. Zero returns an empty terminal page. Otherwise inspect one extra eligible key to determine truncation. Emit the last chosen key as token only if more remain, also when its object vanished. Count chosen objects whose metadata read is denied, or fail when the request is strict. A Bukko list drains pages into IDs. For stable contents this yields every match exactly once. Concurrent changes have no snapshot guarantee.

## Ownership and verification boundaries

The caller owns the store until all operations finish and closes it once. Scopes borrow the store. Calls borrow inputs for their duration. Each call owns its scratch space, directory streams, file handles and stage until transfer or cleanup. Use deferred release on every exit. Returned bytes, IDs, strings, page entries and tokens use the caller's allocator and have explicit destruction, independent of scratch and store lifetime. Release partial results on failure. Check conversions to signed OS offsets and Odin allocation lengths, and reject counter overflow before publication.

Future standalone Lean proofs should establish safe segment decomposition and reconstruction, range validity and exact bounded length through u64 maximum, and strict progress plus lossless page concatenation for sorted distinct keys and positive limits. Use pure definitions without admits, new axioms or runtime bindings. Compare Odin boundary vectors against those definitions. OS behavior, digest implementations and allocator correctness need native tests. The range arithmetic is proved on the shipped code in `odin/decimal`.

Future Quint model state consists of scoped committed contents, read-only flag, private pending writes, export targets and last operation inputs and outputs. Start with `op = "init"`. Exercise begin, copy, sync, commit, fail, cleanup, read, head, list and delete with two buckets and competing writes. Check isolation, unchanged committed state before rename, no partial reads, cleanup and absence semantics. Replay from inputs alone and compare all observables at initialization and after each step. Retain seed and failing trace under `.raven`, minimize and replay before promoting a regression. Bounded exploration cannot establish Darwin syscall behavior.

## Acceptance test matrix

| Area | Cases | Required observation |
| --- | --- | --- |
| Layout and scope | Seed a prefixed PDF, reopen, use identical keys in two buckets, probe absent bucket | Exact bytes in place, no prefix duplication, independent deletion, no read-created directories |
| Validation | Bucket limits, IPv4, XML controls, multibyte 1024/1025 bytes, absolute, repeated and trailing slash, dot segments, NUL, backslash, reserved names, case aliases | Invalid input causes no mutation. Distinct spellings never replace an existing ID |
| Confinement | Link at root, bucket, parent, leaf, import and export, dangling link, FIFO, parent swap after open | No outside sentinel read or changed, no blocking, listing skips unsafe entries |
| Absence and permissions | Missing head, both gets, repeated delete, read-only mutations, denied parent | Exact status per operation, existing export preserved, no stage created |
| Byte and file parity | Empty, binary, 64 KiB ±1, 300000 bytes, changed import path during copy, nested existing export | Same bytes and SHA-256 as stored, single source handle, bounded transfer memory |
| Metadata | 4 MiB and one byte above, blank type, uppercase JSON, unknown extension, range and export | Independent digest/stat vectors agree across put, head, get and list, full size retained |
| Ranges | Empty, reversed, start at EOF, first and last byte, oversized end including u64 max, short EOF | Exact slice or specified failure, no overflow or partial export |
| Pagination | 1105 matching keys plus one unrelated, empty/partial/absent prefix, limits 0/1/1000/1001, exact final page, deleted cursor, foreign files | Pages of 1000 and 105 for matching prefix at default, 1106 total, strict progress, terminal token absent |
| Atomicity | Inject stage collision, short write, interruption, copy/sync/close/rename failure and cleanup denial on put and export | Retry recoverable events, retain old bytes on failure, remove owned stage or report cleanup error, preserve unrelated files |
| Concurrency and lifetime | 24 puts sharing a new parent, concurrent replacement and reads, repeated failed operations, destroy results after close | All distinct keys survive, each read matches one complete version, no leaked handles or allocations |

Run future native tests offline from the repository root with isolated per-test trees under `.raven`, including import, export and outside sentinels. Use `mise exec -- odin test odin/objectfs -out:.raven/objectfs-tests` in the foreground. Record the final exit status and complete log path separately for native tests, standalone Lean and Quint. Keep generated outputs under `.raven`. The coordinator owns task integration and the full suite.

## Durable writes

Pass `durable = true` to `store_open` to opt into directory persistence.
A writable open syncs the bucket through the trusted base. Put and export
full-sync the stage, close it, sync ancestors through the operation's anchor,
rename and sync the destination parent. Delete syncs the parent after unlink.
The optional per-call `Write_State` records whether publication occurred,
including after a sync error. See the [shared contract](../../docs/migration/soko-durable-publication.md).
