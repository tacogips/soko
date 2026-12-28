# odin/s3 implementation notes

Round 3 passed independent review. The full suite validated 23 signed loopback requests.
Run `mise run test:s3-replay` to check seven driver tests, three hand-authored traces,
eight deterministic Quint witnesses and 100 generated traces. These compare the
Odin request state machine with Quint. Live S3 and the TLS transport are outside
the replay driver. See [review.md](review.md) for the independent audit.

## Round 3: remaining round-2 findings

* **R2-F1 (`idle_timeout`).** Already resolved in the tree when round 3 started: `client.odin` sets `lim.idle = c.idle_to if c.idle_to > 0 else lim.request`, `types.odin` documents `10 s / 60 s / request`, and `test_timeouts_reach_http` asserts `request_timeout = 7 s, idle_timeout = 0` gives `idle == 7 s`. Round 3 only re-read it; no edit.
* **R2-F2 (Quint ITF replay).** New package `odin/s3/replay` (`package main`, darwin):
  * `main.odin` binds the public `vendor/raven/quint-odin` `Driver` to `m_init` / `m_step` / `m_safe` of `machine.odin`. The trace supplies only the action (`lastOp`, `lastTok`, `lastTr`, plus the nondeterministic `kind` at init). The whole implementation state (all 19 fields of `st`, cursor history included) is recomputed by `m_step` and compared with the traced `st`; nothing is copied from the expected values. `m_safe` is also evaluated on the implementation state after every step, independently of the model. Unknown operations, `init` after the first state, a first state that is not `init`, bad `kind`, a nonzero token or truncation flag at init, and operations the machine does not enable are `ACTION_REJECTED`. Exit codes 0/1/2/3 follow `run_cli` (3 is a leak or bad free under the tracking allocator).
  * `adapter.odin` is the strict hand-written decoder (exact variable set, exact `st` fields, typed integers and a list for `history`), in the shape of `odin/sigv4/replay/adapter.odin`; `raven-quint codegen` could not be run.
  * `traces/*.itf.json` are three **hand-derived** traces (`bytes_retry`, `file_orphan`, `list_cycle`), computed from the rules in `s3.qnt`, not from `m_step`, so they are an independent oracle. They are not real Quint output; real traces are produced into `.raven/s3-replay/` (commands in `main.odin`) and are not checked in.
  * `replay_test.odin` renders baseline traces from `m_step` in the shape `quint run --out-itf` writes and requires rejection of: each of ten state fields corrupted at every step of four scenarios (kind `STATE_MISMATCH`, failing step equal to the corrupted step, diff naming the field); unknown, disabled, restarting and out-of-range-token actions; malformed, truncated, extra-variable, missing-field, extra-field, wrong-type and empty traces; and a machine that has left `m_safe` while agreeing with the model. All offline and in memory.
  * **Scope limit, stated plainly.** `machine.odin` is a pure transition function; `client.odin` does not call it. The replay proves the model and that machine agree. The link from the machine to the real client remains the scripted-client tests in `client_test.odin`. A stronger link would drive the real client and map its observable steps to `M_Op`; that is not done.
  * Not done: guarded `any { ... }` alternatives in `s3.qnt` `step` to deepen random traces (`neverCycle` still needs more samples). Changing the model blind risked `test:storage-proofs`, and the hand-derived `list_cycle` trace plus the exhaustive Odin search already cover that outcome.
* **R2-F3 (hygiene).** Stale status text updated. Dead `allow_v4` parameter and dotted-tail branch removed from `groups_of` in `endpoint.odin`; behavior is unchanged because `parse_ipv6` always passed `false` (a group containing `.` fails the hex test). Not done: `head_object_info` for attempt bookkeeping inside `download_file` (low), extra Lean lemmas (optional polish), the remaining acceptance-matrix tests listed in `tests.md`, and the streaming SHA-256 helper outside `odin/s3`.

### Round 3 verification

Commands, from the repository root, offline, foreground, one log per command under `.raven/s3/`:

```sh
mkdir -p .raven/s3 .raven/s3-replay
export MISE_OFFLINE=1
mise exec -- odin check odin/s3 -no-entry-point -vet
mise exec -- odin test odin/s3 -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -keep-executable -out:.raven/s3/s3-tests
mise exec -- odin test odin/s3/replay -vet -vet-packages:main -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/s3/replay-tests
mise exec -- odin build odin/s3/replay -vet -vet-packages:main -out:.raven/s3/replay-bin
.raven/s3/replay-bin odin/s3/replay/traces/*.itf.json
# real Quint traces (run inside the output directory, see main.odin)
RAVEN_RUNNER=odin/s3/replay .raven/raven quint test odin/s3/specs/s3.qnt safe 100 60 12345
mise run test:storage
```

Likeliest first-build problems: `-vet-packages` flags on the new package, the `#+build darwin` tag on test files, `strings.replace` return arity, and field-by-field `check_field` type inference. The hand-derived traces are the most likely source of a replay mismatch; if one diverges, compare against `s3.qnt` before changing `machine.odin`.

`mise.toml` is not edited (coordinator): add the replay package to `test:storage-proofs` next to the objectfs replay lines, for example `odin test odin/s3/replay ...`, `odin build odin/s3/replay ...`, then the binary on `odin/s3/replay/traces/*.itf.json` and the `RAVEN_RUNNER=odin/s3/replay` line above.

## Round 2: review findings and resolutions

| # | Finding | Resolution |
| --- | --- | --- |
| 1 | PUT conditional headers missing; content type unvalidated; validation after file I/O and skipped when anonymous | New `Put_Conditions{if_match, if_none_match}` (trailing parameter on `put_object_bytes/file`, so existing callers keep compiling). `put_headers` trims OWS on the content type, defaults blank to `application/octet-stream`, rejects CR, LF, NUL, controls and DEL via `sigv4.valid_field_value`, and validates both ETag-or-`*` conditions. It runs before `build_target`, before `snapshot_file`, in both auth modes. `build_fields` also applies `valid_field_value` to every header in Anonymous mode. |
| 2 | `fallback_code` gave `UnknownError` for 403 and 304 | 403 -> `AccessDenied`, 304 -> `NotModified`; test updated, HEAD 403/304 tests added. |
| 3 | OOM stage leaks, unchecked allocations, slice `delete` size mismatch | `Stage` holds `path_c` and `dest_c` C-strings allocated before the stage file exists; `stage_discard` and `stage_promote` allocate nothing and `fsync` retries `EINTR`. `snapshot_file` checks `concatenate` and `unlink` (a named scratch file that cannot be unlinked is closed and reported). Every `make`/`append`/`concatenate` in `client.odin` and `page.odin` is checked. `list_all` frees its dynamic buffers with their real capacity and returns exact-size slices (empty results are nil). |
| 4 | `{}` capabilities promoted to all; mapped IPv6 accepted; late validation | `Config.capabilities` is `Maybe(Capabilities)`: nil selects all (Rust builder default), an explicit empty set is deny-all. `default_config` sets all explicitly. `parse_ipv6` rejects every dotted tail like `odin/http/uri.odin`. `download_file` validates range, destination (`valid_dest`) and condition before the HEAD. `get_object_bytes` resolves range against `pin_total` locally (`Invalid_Range`, nothing sent). |
| 5 | Cleanup failure lost the cause; retries and attempts not recorded; request id dropped | `run` takes a `Run_Info` and records attempts, retries and the last clock reading on every path. A retry-time cleanup failure reports the previous retryable cause (error, status, code, request id) and sets `Failure.cleanup_failed`. Post-run failures use `info.attempts/retries`. `list_page` keeps a validated request id from the header, else from the XML. `current_year` no longer consumes a second clock tick. |
| 6 | Timeouts, extra CA, negative limits, token wiping | `Config.connect_timeout/request_timeout/idle_timeout` (zero = HTTP defaults, negative = `Invalid_Input`), `ca_cert_pem/ca_cert_path` (optional supplemental trust, validated during `client_init`), negative `max_pages/max_entries` rejected in `client_init` and `walk_init`, session token zeroed before free. |
| 7 | Missing tests | See `tests.md`. Added: capability defaults, config validation, timeout plumbing, conditional PUT, injection before I/O in both modes, anonymous unsigned requests, 403/304 codes, failure bookkeeping, request id on 200 `<Error>`, local range/destination validation, stage lifecycle with failed rename and failed unlink, empty upload/download, retry cleanup keeping the cause, and allocation-fault sweeps for `stage_create`, `client_init` and `list_all`. |
| 8 | Hygiene | Stack buffer for the virtual-host name check, leading-zero ports rejected (also in the smoke parser), `validate_received` guards `last == max(u64)`, layout `#assert`s for `Header_Pair` vs `http.Field`. `error_details` now uses `s3xml.parse_error` (the sibling added it). |

Still open from the review, deliberately: Quint ITF trace replay and guarded `step` alternatives in `s3.qnt`, the extra Lean theorems (`foldDigits_none`, nonempty wrapper, `resolve_open_exact`), a streaming SHA-256 in `sigv4` (still `core:crypto/sha2` in `files.odin`), a loopback test that drives `put_object_file`/`download_file` through the real `http.perform`, and the 1 MiB / 1 MiB + 1 error-body cap, mixed-case duplicate header, and Bukko 3/3/1 + 8 list fixture tests. `tests/storage` and `tests/signing/loopback.py` exercise the real transport paths.

## Files

| File | Contents |
| --- | --- |
| `types.odin` | `Error` (typed, input-free `error_string`), `Config`, `Credentials`, `Auth_Mode`, `Capabilities`, `Object_Meta`, `Failure`. |
| `endpoint.odin` | `parse_endpoint` (invariant 1), `check_trust`, bucket/key validation (invariant 2), `build_target` (path vs virtual-host addressing, exact percent encoding, ListObjectsV2 query order; invariants 3 and 4). Uses `sigv4.encode_into` for escaping. |
| `meta.odin` | Strict read metadata (`parse_object_meta`), ETag, `parse_u64_dec`, the three HTTP date formats with calendar and weekday checks, tolerant `put_etag`, Bukko content-type default. |
| `status.odin` | `map_status`, `fallback_code`, retry predicate (`should_retry`), `backoff_ms` (50 ms * 2^min(i,6)), `Retry_Budget`, `max_exchanges`. |
| `range.odin` | `resolve_range` (closed, open, suffix), `Range:` formatting, `parse_content_range`, `validate_range_head` (gate before any write), `validate_received`. |
| `page.odin` | `Walk`: page, entry, decoded-byte and token-byte budgets, cycle and missing-token rejection, `budget_ok`. |
| `client.odin` | `Client`, `client_init/destroy`, injectable `Hooks` (clock, sleep, transport), the per-attempt sign/exchange/retry loop, and the operations below. |
| `effect/`, `write_effect.odin` | The proved evidence rule for failed writes, and its translation from HTTP failures and answers. |
| `files.odin`, `sys_darwin.odin` | Upload snapshot with change detection, stage verification reads and Darwin file bindings. |
| `stage.odin` | Stage ownership and execution of the shared publication machine. |
| `machine.odin` | Pure transition function mirroring `specs/s3.qnt`. |
| `proofs/Verified.lean`, `specs/s3.qnt` | Standalone proofs and the Quint model. |
| `core_test.odin`, `client_test.odin` | Pure-core tests and scripted-transport tests. |
| `smoke/main.odin` | Coordinator smoke executable. |

## Operations

`head_bucket`, `head_object` (optional If-None-Match, 304 gives `Not_Modified`), `put_object_bytes`, `put_object_file`, `get_object_bytes` (optional range, If-Match, If-None-Match, pinned total, byte cap), `download_file` (HEAD, resolve range, stage, GET with If-Match and a closed range, validated flush/close/rename), `delete_object`, `list_page` (one decoded page, unchanged) and `list_all` (bounded walk). Every operation takes an optional `^Failure` carrying status, validated S3 code, first `x-amz-request-id`, attempt count and `cleanup_failed`.

Opt-in `download_file_parallel` and per-client supplemental CA trust pass
`verify:soko-s3`. See [the slice design](../../docs/migration/port-soko-s3.md)
for their invariants and remaining integration gaps. Multipart scheduling has
a separate implementation record in [multipart/implementation.md](multipart/implementation.md).
Resume, caching, copy, batch delete and presign remain open.

## Decisions worth reviewing

* **No silent downgrade.** `Auth_Mode.Signed` with missing credentials fails `client_init` (`Invalid_Credentials`). `Anonymous` is explicit and rejects supplied credentials. Plain HTTP needs `allow_plain_http` and a literal 127/8 or `::1`; `http` re-checks the peer. `client_init` dry-runs the real signer, so unsafe signing inputs fail before any I/O.
* **Capability and input checks come first.** Capability is checked before files are opened. Bucket, key, header and range validation run before signing or sending.
* **Fresh head per attempt.** Each attempt reads the injected clock, signs a new head and calls the transport. Retries never reuse a signature.
* **Retry** follows the design: transport faults, 408, 429, 5xx and the listed S3 codes. 304, 412, redirects, TLS validation, policy and local failures are never retried. A list response with HTTP 200 and a root Error is mapped to `Unavailable` or `Http_Error` and is not retried (conservative).
* **Failed sinks are discarded before replay** (`prepare_sink` replaces the stage for each attempt). Cleanup failure sets `Failure.cleanup_failed` and never replaces the original cause.
* **Pagination** counts every accepted page, including empty ones. Decoded-byte accounting uses `len(page.backing)`. `max-keys=1000`, and the empty prefix is omitted.
* **Error documents** are decoded only for non-HEAD responses. Codes and request ids are kept only when they are short printable tokens. Messages are never retained.

## Integration points and gaps for the coordinator

Re-read of sibling APIs happened at about 23:40. Used as found:

* `http.perform(Request, allocator) -> (Response, Failure)`, `http.Decision`/`Decide_Proc`, `File_Region`, `Head.fields`, `response_destroy`, `method_name`, `default_limits`.
* `sigv4.sign_request`, `payload_exact_digest`, `signed_head_destroy`, `sha256`, `digest_hex`, `encode_into`, `Buf`.
* `s3xml.parse_list_objects_v2`, `destroy_list_objects_v2`, `destroy_outcome`.

Gaps (nothing duplicated locally except where stated):

1. ~~No error-document decoder in `s3xml`.~~ Resolved in round 2: `error_details` calls `s3xml.parse_error`.
2. **No incremental SHA-256 in `sigv4`.** `files.odin` hashes the upload snapshot with `core:crypto/sha2` directly and passes the hex via `payload_exact_digest`. A shared streaming digest would remove that.
3. **`http` must invoke `Decide_Proc` for non-2xx heads too.** The gate returns a bounded memory decision for them. This matches `http/exchange.odin` as read.
4. **`sys_darwin.odin` re-declares a few libSystem bindings** that `objectfs` also declares privately. Move to a shared package if one appears.
5. **Dotted-bucket virtual-host over TLS** relies on `http` hostname verification against the final host.
6. The smoke and tests need `odin/http`, `odin/sigv4` and `odin/s3xml` to compile. At last read `odin/s3xml` had no test or proof files yet.

## Verification status

The round-2 edits were verified by the independent review (see Status). The commands below are the historical round-2 set and stay valid. Run first, from the repository root: `mise run test:storage` (covers `odin test odin/s3 -vet`, `tests/storage` and the loopback fixture). `tests/storage` builds `s3.Config{...}` as a literal without `capabilities`; with the new `Maybe(Capabilities)` nil default it keeps full access, so it needs no change. Exact commands (offline, one log per command under `.raven/s3/`, record exit status and absolute log path):

```sh
mkdir -p .raven/s3
export MISE_OFFLINE=1
mise exec -- lean odin/s3/proofs/Verified.lean
mise exec -- raven-quint check odin/s3/specs/s3.qnt
mise exec -- quint typecheck odin/s3/specs/s3.qnt
mise exec -- quint run odin/s3/specs/s3.qnt --invariant=safe --seed=42 --max-samples=1000 --max-steps=80
mise exec -- odin test odin/s3 -out:.raven/s3/s3-tests
mise exec -- odin build odin/s3/smoke -out:.raven/s3/smoke
python3 -B tests/signing/loopback.py .raven/s3/smoke
```

Witness runs for reachability (each should report a violation): `--invariant=neverPublished`, `neverExhausted`, `neverRejected`, `neverCycle`, `neverOrphaned`, `neverListSuccess`, `neverBytesSuccess`, `neverDenied`.

Scope of what was verified in round 2 (Lean 75 theorems with standard axioms only; Quint typecheck, check and safety run; Odin 52/52; smoke loopback) and what is not:

* **Lean.** Scope: range resolution, budget guard, decimal digit step and fold, and the `P * (R+1)` exchange bound. Signing, parsing and OS behavior are out of scope.
* **Quint.** Mirrors `machine.odin` action for action. The Odin exhaustive search `test_machine_exhaustive_safety` explores the same bounds, independently of Quint. ITF replay is written in round 3 (`replay/`) and is unrun; see Round 3.
* **Tests that touch the filesystem** write under `.raven/s3/test-files/`.
* **Not covered by tests:** allocation-failure injection at each ownership transfer, failed `close`/`rename`/`unlink` injection (the model covers them, the Odin code paths do not have injection tests), real TLS, and real HTTP timeouts.

Model coverage and proof scope are separate: the proofs cover only the four pure algorithms above; the Quint model covers control flow with opaque digests; neither covers lexical parsing, TLS or file-system behavior.

## Durable downloads

Both download paths pass the requested durability setting to stage creation.
A retry gets a fresh stage with the same setting. Durable staging pins the
destination parent descriptor for creation, cleanup and rename. Publication
starts only after transfer validation and, for ranged workers, after all
workers join. The transfer reports the shared machine's outcome through
`result.durable` on success or `Failure.published` after a post-rename error.

## Effect of a failed write

`run` adds one reply to `Run_Info.effect` after every return of the transport
for `Put_Object` and `Delete_Object`, before it decides about a retry. One
`defer` copies the effect into `Failure` on every error return, including
clock, signing and allocation failures before a later attempt.
`fail_after_write` does the same when the result of an accepted PUT cannot be
built. An answer that the retry policy would repeat counts as unknown, also
when no retry is left. `run_once` and multipart uploads are not changed:
`Upload_Failure` keeps its own report.

`snapshot_file` probes for one byte past the first size and compares size and
modification time with a second `fstat`. A rewrite that keeps both is not
seen; the bytes sent still match the reported digest.
`Client.snapshot_fault` is a test hook and nil in normal use.
