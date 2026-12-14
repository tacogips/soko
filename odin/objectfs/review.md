# objectfs independent review (Round 3)

## Verdict

**Approved.**

All Round 2 findings — the **High** Lean proof blocker and both **Low** documentation and hygiene findings — are resolved and independently verified in the foreground with complete logs under `.raven/`:

- **High finding #1 independently rechecked and verified:** `odin/objectfs/proofs/ObjectFs.lean:363-364` uses `simp [hm, hc, ih]` without unused `List.filter_cons` arguments. `mise exec -- .raven/raven lean prove odin/objectfs/proofs/ObjectFs.lean` exits `0` with `axiom audit ok: odin/objectfs/proofs/ObjectFs.lean (87 declarations, 55 theorems, only propext/Classical.choice/Quot.sound)`. Every theorem corresponds faithfully to `odin/objectfs/names.odin`.
- **Native checks and tests (`-vet`) pass:** `odin check` passes for both `odin/objectfs` and `tests/storage`; all **67/67** native tests in `odin/objectfs` pass under `-vet` with memory tracking enabled and 0 leaks (including the new `test_allocation_failure_store_open_and_large_object_etag` sweep covering `store_open` and the `> 4 MiB` `stat_etag` path); all **2/2** unit tests in `odin/objectfs/replay/same_keys_test.odin` pass under `-vet` with 0 leaks.
- **No external runtime dependencies:** `otool -L` confirms both the test binary and replay binary link strictly `/usr/lib/libSystem.B.dylib` and `Foundation.framework` (no curl, no Rust runtime).
- **Model, replay, and coordinator proof suite preserved and verified:** `mise run test:storage-proofs` exits `0` in 37.10s, verifying Lean proofs (`ObjectFs.lean`: 55 theorems), `raven quint check`, 1000-sample `quint run`, and **100/100** real generated 61-state replays against isolated stores via `RAVEN_RUNNER=odin/objectfs/replay`. The documented Quint 0.35.0 trace-generation command in `implementation.md` and `replay/main.odin` executes with exit `0`, generating 30 traces that all replay cleanly alongside all 3 checked-in ITF traces. `model/objectfs.qnt` is unchanged from Round 2's exhaustive TLC verification (1,141,248 distinct states, depth 20, 0 violations).
- **Scope and compatibility preserved:** `tests/storage` compiles unchanged; coordinator stage-cleanup fixes are preserved; `mise.toml` is untouched; generated artifacts stay under `.raven/`.

No blocking or actionable code/proof findings remain.

---

## Verification evidence

All commands were executed in the foreground from the repository root (`/Users/taco/gits/tacogips/soko`) on macOS arm64 with Odin `dev-2026-12`, Quint `0.35.0`, and Lean `4.36.0`. Complete logs are preserved under `.raven/`.

| Check | Command | Exit | Result | Log |
| --- | --- | --- | --- | --- |
| Package check (`-vet`) | `mise exec -- odin check odin/objectfs -no-entry-point -vet` | `0` | Pass, no warnings or errors | `.raven/objectfs-review3-check.log` |
| Caller compatibility (`tests/storage`) | `mise exec -- odin check tests/storage -no-entry-point -vet` | `0` | Pass, existing callers compile unchanged | `.raven/objectfs-review3-storage-check.log` |
| Native tests (`-vet`, kept exe) | `mise exec -- odin test odin/objectfs -vet -keep-executable -out:.raven/objectfs-review3-tests` | `0` | 67/67 passed in 8.70s (10 threads, memory tracking enabled, 0 leaks) | `.raven/objectfs-review3-test.log` |
| Replay unit tests (`-vet`) | `mise exec -- odin test odin/objectfs/replay -vet -out:.raven/objectfs-review3-replay-test` | `0` | 2/2 passed in 459µs (memory tracking enabled, 0 leaks) | `.raven/objectfs-review3-replay-test.log` |
| Replay build (`-vet`) | `mise exec -- odin build odin/objectfs/replay -vet -out:.raven/objectfs-review3-replay-bin` | `0` | Pass | `.raven/objectfs-review3-replay-build.log` |
| Binary linkage | `otool -L .raven/objectfs-review3-tests` & `otool -L .raven/objectfs-review3-replay-bin` | `0` | Both link only `/usr/lib/libSystem.B.dylib` and `Foundation.framework` | `.raven/objectfs-review3-otool-test.log`, `.raven/objectfs-review3-otool-replay.log` |
| Standalone Lean proofs (High #1 recheck) | `mise exec -- .raven/raven lean prove odin/objectfs/proofs/ObjectFs.lean` | `0` | `axiom audit ok: odin/objectfs/proofs/ObjectFs.lean (87 declarations, 55 theorems, only propext/Classical.choice/Quot.sound)` | `.raven/objectfs-review3-lean.log` |
| Replay checked-in traces | `.raven/objectfs-review3-replay-bin odin/objectfs/replay/traces/*.itf.json` | `0` | 3/3 passed (`failure_remnant`: 11 states, `happy_path`: 11 states, `readonly_seeded`: 7 states) | `.raven/objectfs-review3-replay-checked.log` |
| Documented trace-gen command | `(cd .raven/objectfs-review3-replay && mise exec -- quint run ../../odin/objectfs/model/objectfs.qnt --invariant=safe --max-samples=30 --n-traces=30 --max-steps=14 --seed=12345 --out-itf=gen.itf.json)` | `0` | `[ok] No violation found` (70ms); 30 traces (`gen0.itf.json`..`gen29.itf.json`) generated cleanly | `.raven/objectfs-review3-replay-gen.log` |
| Replay documented-gen traces | `.raven/objectfs-review3-replay-bin .raven/objectfs-review3-replay/gen*.itf.json` | `0` | 30/30 traces passed (15 states each) | `.raven/objectfs-review3-replay-generated.log` |
| Storage proof & 100-replay suite | `mise run test:storage-proofs` | `0` | Passed in 37.10s: `ObjectFs.lean` (55 theorems), `raven quint check`, 1000-sample `quint run`, and **100/100** 61-state replays via `RAVEN_RUNNER=odin/objectfs/replay` | `.raven/objectfs-review3-storage-proofs.log` |

*(Exhaustive TLC verification of unchanged `model/objectfs.qnt` was completed in Round 2 with exit `0`: 18,079,944 states generated, 1,141,248 distinct states, 0 queued, depth 20, 0 violations, `.raven/objectfs-review2-quint-verify.log`.)*

---

## Round 2 findings disposition

| Round 2 # | Severity | Finding | Round 3 Status | Independent Verification |
| --- | --- | --- | --- | --- |
| 1 | High | `proofs/ObjectFs.lean` failed `raven lean prove` on unused `List.filter_cons` in `after_after` | **Resolved** | `after_after` (`ObjectFs.lean:363-364`) now uses `simp [hm, hc, ih]`. Verified via both direct `raven lean prove` and `mise run test:storage-proofs` (exit `0`, 87 declarations, 55 theorems, standard axioms only, 0 `sorry`). Correspondence checked against `names.odin` (`range_select`, `split_slash` / `ValidSplit`, `effective_limit`, `pick_cursor`, pagination/token feedback). |
| 2 | Low | Documented Quint trace-generation command failed on Quint 0.35.0; stale Round 2 docs & IPv4 wording | **Resolved** | Fixed command (`--max-samples=30`, dot-free `--out-itf=gen.itf.json` from inside output dir) in `implementation.md:46-50` and `replay/main.odin:6-12` verified end-to-end (exit `0`, 30/30 traces replayed). Exact Rust `Ipv4Addr::from_str` wording aligned across `design.md:21` and `implementation.md:161-163`. Top status sections in `implementation.md` and `tests.md` updated. *(See non-blocking note below regarding older historical paragraphs in `implementation.md`.)* |
| 3 | Low | Minor hygiene: `same_keys` duplicate asymmetry, `open_object` `fstat` `EINTR`, OOM sweep gaps (`store_open`, `> 4 MiB` `stat_etag`) | **Resolved** | `same_keys` (`replay/main.odin:450-485`) enforces duplicate-free symmetric set equality with 2 passing tests in `replay/same_keys_test.odin`; `open_object` (`store.odin:465-472`) retries `sys_fstat` on `EINTR` matching `finish_stage`; `test_allocation_failure_store_open_and_large_object_etag` (`round2_test.odin:459-495`) sweeps `store_open` and `head` on a `MD5_ETAG_MAX_BYTES + 1` object with 0 leaks and 0 bad frees. |

---

## Actionable findings

None.

### Non-blocking documentation note (Informational)

- **Where:** `odin/objectfs/implementation.md:19-21, 81-94, 247-251, 261-262, 271-273, 284-293` and `odin/objectfs/tests.md:10-16`.
- **Observation:** Because the Round 3 implementation and test turns were blocked from executing shell commands, `implementation.md:19-21` and `tests.md:10-16` accurately note that Round 3 edits had not yet been run (now verified by this review). In addition, several lower Round 1/2 paragraphs in `implementation.md` (`:81-94`, `:247-251`, `:261-262`, `:271-273`, `:284-293`) still retain outdated pre-verification remarks (e.g., claiming parent-swap/growing-source/independent-ETag tests, Lean/TLC runs, or `mise` task integration have not happened) without a "kept for history" divider like `tests.md:41`. These do not affect runtime behavior, proofs, or test coverage and do not block sign-off; if docs are touched later, those superseded paragraphs can be pruned or marked historical.

---

## Parity & invariant summary

| Area | Status | Notes |
| --- | --- | --- |
| Layout `<root>/<bucket>/<key>`, raw bytes, no sidecars, no prefix duplication | Pass | Unchanged from Round 2; verified across native tests and 133 total replay runs (3 checked-in + 30 documented-gen + 100 `test:storage-proofs`). |
| Bucket & key validation | Pass | Exact parity with `soko-s3-core` `BucketName` (including Rust `Ipv4Addr::from_str`) and Bukko managed key rules; docs aligned across `design.md` and `implementation.md`. |
| Directory authority (`*at` + `O_NOFOLLOW`, no joined paths, FIFO non-blocking, alias detection) | Pass | Root, bucket, parent, leaf, import, and export confinement verified; `open_object` now also retries `fstat` on `EINTR`. |
| Staging, 64 KiB streaming, `fsync`, `renameat` publication, cleanup | Pass | Per-call `primary: ^Error = nil` eliminates `Store.last_failure` race; coordinator stage-cleanup fixes and `tests/storage` callers preserved. |
| Reads, inclusive ranges, metadata, MIME table, unquoted ETags | Pass | Exact 37-entry MIME table and 4 MiB MD5 / stat-SHA256 ETag parity; `> 4 MiB` `stat_etag` path now also covered by OOM fault-injection sweep. |
| Prefix listing & pagination | Pass | Validates bucket at `max_keys = 0`; byte-order sort, cursor precedence, 1000 cap, foreign/staging exclusion, and duplicate-drop deallocation verified. |
| Ownership & memory safety | Pass | 67/67 package tests and 2/2 replay tests pass Odin memory tracking with 0 leaks; exhaustive OOM sweeps now cover all 10 public paths including `store_open` and large-object `stat_etag`. |
| Standalone Lean proofs | Pass | 87 declarations, 55 theorems verified by `raven lean prove` (`ObjectFs.lean`) with standard axioms only (`propext`, `Classical.choice`, `Quot.sound`); faithful correspondence with `names.odin`. |
| Quint model & executable replay | Pass | `raven quint check`, 1000-sample simulation, Round 2 exhaustive TLC (1.14M distinct states, depth 20, 0 violations), 3/3 checked-in traces, 30/30 documented-command traces, and 100/100 `mise run test:storage-proofs` 61-state replays all pass; `same_keys` hardened and unit-tested. |
