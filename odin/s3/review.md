# Independent Review of `odin/s3` (Round 3)

**Verdict: Approved**

Because the Round 3 implementation and test turns were blocked by the approval gate, this review independently compiled, tested, and verified the final Round 3 tree—including `odin/s3`, `odin/s3/replay`, `odin/s3/specs/s3.qnt`, `odin/s3/proofs/Verified.lean`, `odin/s3/smoke`, `tests/storage`, and the integrated `mise` tasks—offline (`MISE_OFFLINE=1`) in the foreground.

- **All Round 3 deliverables pass with zero leaks, zero bad frees, and no external network or live credentials:**
  - `odin/s3/replay` implements a strict ITF replay driver over the public `vendor/raven/quint-odin` `Driver` / `run_cli` interface against `machine.odin` (`m_init`, `m_step`, `m_safe`), never copying expected state into the machine and checking all 19 state fields (including `history`) plus `m_safe` independently at every step.
  - `odin test odin/s3/replay` passes `7/7` (including corruption of 10 fields at every step across 4 scenarios, unknown/disabled/restarting/out-of-range actions, malformed traces, and independent `m_safe` checks), the compiled replay binary passes all 3 hand-derived oracle traces (`3/3`), and `RAVEN_RUNNER=odin/s3/replay .raven/raven quint test odin/s3/specs/s3.qnt safe 100 60 12345` replays `100/100` real Quint-generated traces with `leaks=0 bad_frees=0`.
  - `quint test odin/s3/specs/s3.qnt` passes `8/8` deterministic witness runs (`publishedTest`, `exhaustedTest`, `rejectedTest`, `cycleTest`, `orphanedTest`, `listSuccessTest`, `bytesSuccessTest`, `deniedTest`), and `mise run test:s3-replay`, `mise run test:storage`, and `mise run test:storage-proofs` all exit `0`.
  - `otool -L` confirms both `.raven/s3/review3-replay-bin` and `.raven/s3/review3-s3-tests` link only macOS system libraries (`libSystem.B.dylib`, `CoreFoundation`, `Foundation`, `Security`; no curl or Rust runtime).
- **Note on coordinator hot-fixes observed during verification:** On the initial unedited Round 3 test run, `odin test odin/s3/replay` failed `5/7` tests because `replay_test.odin` used unescaped `{`/`}` inside `fmt.sbprintf` format strings and kept `good` in `context.temp_allocator` across `quint_odin`'s per-step `free_all(context.temp_allocator)`. Those two defects were fixed in `odin/s3/replay/replay_test.odin` (`{{`/`}}` escapes + heap-cloned `good` with `defer delete(good)`), `odin/s3/specs/s3.qnt` gained 8 witness `run` tests, and `mise.toml` gained `[tasks."test:s3-replay"]`. All checks below were run against the final on-disk state and passed.
- **No blocking findings remain.** Only minor Low-severity documentation/test polish items and an explicitly disclosed scope boundary (`machine.odin` vs live `Client` replay) remain tracked below.

---

## Independent Verification Evidence

All commands ran offline (`MISE_OFFLINE=1`) in the foreground from `/Users/taco/gits/tacogips/soko` (Odin `dev-2026-12`, Lean `4.36.0`, Quint `0.35.0`):

| Check | Command | Exit | Complete Log | Result |
| --- | --- | --- | --- | --- |
| Odin check (`-vet`) | `MISE_OFFLINE=1 mise exec -- odin check odin/s3 -no-entry-point -vet` | `0` | `/Users/taco/gits/tacogips/soko/.raven/s3/review3-check.log` | Clean (no diagnostics) |
| Odin `s3` tests (`-vet`, memory tracking) | `MISE_OFFLINE=1 mise exec -- odin test odin/s3 -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -keep-executable -out:.raven/s3/review3-s3-tests` | `0` | `/Users/taco/gits/tacogips/soko/.raven/s3/review3-s3-test.log` | 52/52 passed, tracking allocator clean |
| Odin `s3/replay` tests (`-vet`, memory tracking) | `MISE_OFFLINE=1 mise exec -- odin test odin/s3/replay -vet -vet-packages:main -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/s3/review3-replay-tests` | `0` | `/Users/taco/gits/tacogips/soko/.raven/s3/review3-replay-test.log` | 7/7 passed, tracking allocator clean |
| Replay binary build (`-vet`) | `MISE_OFFLINE=1 mise exec -- odin build odin/s3/replay -vet -vet-packages:main -out:.raven/s3/review3-replay-bin` | `0` | `/Users/taco/gits/tacogips/soko/.raven/s3/review3-replay-build.log` | Clean |
| Replay hand-derived fixtures | `.raven/s3/review3-replay-bin odin/s3/replay/traces/*.itf.json` | `0` | `/Users/taco/gits/tacogips/soko/.raven/s3/review3-replay-fixtures.log` | `Replayed 3 traces (s3) leaks=0 bad_frees=0` |
| Replay 100 real Quint traces | `MISE_OFFLINE=1 RAVEN_RUNNER=odin/s3/replay mise exec -- .raven/raven quint test odin/s3/specs/s3.qnt safe 100 60 12345` | `0` | `/Users/taco/gits/tacogips/soko/.raven/s3/review3-raven-quint-test.log` | `[ok] No violation found`; `Replayed 100 traces (s3) leaks=0 bad_frees=0` |
| Quint witness tests | `MISE_OFFLINE=1 mise exec -- quint test odin/s3/specs/s3.qnt` | `0` | `/Users/taco/gits/tacogips/soko/.raven/s3/review3-quint-test.log` | `8 passing` (all 8 witness `run` tests) |
| Linked libraries | `otool -L .raven/s3/review3-replay-bin .raven/s3/review3-s3-tests` | `0` | `/Users/taco/gits/tacogips/soko/.raven/s3/review3-otool.log` | Only `libSystem.B.dylib`, `CoreFoundation`, `Foundation`, `Security` |
| Official `test:s3-replay` task | `MISE_OFFLINE=1 mise run test:s3-replay` | `0` | `/Users/taco/gits/tacogips/soko/.raven/s3/review3-test-s3-replay.log` | `7/7` replay tests, `3/3` fixture traces, `100/100` Quint traces (`leaks=0 bad_frees=0`) |
| Official `test:storage` task | `MISE_OFFLINE=1 mise run test:storage` | `0` | `/Users/taco/gits/tacogips/soko/.raven/s3/review3-test-storage.log` | `objectfs` 68/68, `s3` 52/52, `tests/storage` loopback (11 signed requests), `smoke` loopback (12 signed requests) |
| Official `test:storage-proofs` task | `MISE_OFFLINE=1 mise run test:storage-proofs` | `0` | `/Users/taco/gits/tacogips/soko/.raven/s3/review3-test-storage-proofs.log` | `s3` Lean (75 theorems, standard axioms only), `objectfs` Lean (55 theorems), `objectfs` Quint + 100 replay traces, `s3` Quint check + 1000-sample `safe` run |

---

## Round 2 Finding Resolution Status

| Round 2 Finding | Status | Notes |
| --- | --- | --- |
| **R2-F1 (Medium):** Unset `idle_timeout` (`0`) stayed `60s` instead of inheriting `request_timeout` | **Resolved** | `client.odin:553` sets `lim.idle = c.idle_to if c.idle_to > 0 else lim.request`; `client_test.odin:778-783` verifies `request_timeout = 7s, idle_timeout = 0 -> idle == 7s`. Only the doc comment at `types.odin:171` still says `60 s` (see `R3-F1`). |
| **R2-F2 (Medium):** Quint ITF trace replay and remaining acceptance-matrix tests | **Core Resolved (Scope Notes Tracked)** | Real ITF replay of `odin/s3/specs/s3.qnt` is implemented in `odin/s3/replay/` using public `vendor/raven/quint-odin`, tested with corruption rejection, and integrated in `mise.toml` (`test:s3-replay`). 8 Quint witness `run` tests were added to `specs/s3.qnt`. Remaining scope boundary (pure `machine.odin` vs live `Client`) and optional acceptance-matrix cases are tracked in `R3-F2`. |
| **R2-F3 (Low):** Stale status docs, dead `allow_v4` code, minor polish | **Mostly Resolved** | Dead `allow_v4` parameter and dotted-IPv4 tail branch removed from `groups_of` in `endpoint.odin:79-128`. Minor stale docs/comments remain (see `R3-F1`). |

---

## Independent Audit of `odin/s3/replay`

- **Schema & strict decoding (`adapter.odin`):** `STATE_VARS` (`st`, `lastOp`, `lastTok`, `lastTr`) and `ST_FIELDS` (all 19 `State` fields) match `odin/s3/specs/s3.qnt:28-53` 1-to-1. Both `decode_action` and `decode_expected` enforce `require_exact_fields`, so renamed, missing, or extra model variables/fields fail closed with `.Decode`. `decode_action` reads `st.kind` only when `op == "init"` and never reads any other expected state field. Per-step `history` slices live in `quint_odin`'s per-step dynamic arena.
- **Driver semantics & oracle independence (`main.odin`):** `OP_NAMES` covers all 22 `M_Op` actions in `s3.qnt`. `apply_init` rejects non-`"init"`, nonzero `tok`, `tr == true`, and invalid `kind`; `apply_step` rejects `"init"`, unknown ops, and any disabled `m_step` transition (`.Action_Rejected`). `compare` checks all 19 fields (including ordered `history` via `q.check_list`) and independently evaluates `s3.m_safe(s)`. On 64-bit darwin (`#+build darwin`), `int(a.tok)` is lossless from `i64`.
- **Fixture & real trace parity:** All 3 hand-derived oracle traces (`bytes_retry.itf.json`, `file_orphan.itf.json`, `list_cycle.itf.json`) and 100 real Quint traces replay cleanly with zero leaks and zero bad frees.

---

## Remaining Non-Blocking Follow-ups (Low)

#### R3-F1. Minor stale comments/docs and one test-mutation target (`types.odin`, `implementation.md`, `tests.md`, `replay_test.odin`)
- `odin/s3/types.odin:171`: Comment still reads `// Zero selects the HTTP defaults (10 s / 60 s / 60 s); negative is invalid.` Update the third value to `request` (note `implementation.md:9` currently claims `types.odin` already says `request`).
- `odin/s3/implementation.md:3, 21` and `odin/s3/tests.md:3, 5, 23`: Update the "uncompiled and unrun" Round 3 status lines (and the stale `## Round 2 tests (unverified)` heading at `tests.md:23`) to record the passing Round 3 verification runs above and the coordinator's `test:s3-replay` task.
- `odin/s3/replay/replay_test.odin:393`: `replace_first(good, "\"lastTok\"", "\"extra\":1,\"lastTok\"")` matches `"lastTok"` inside the top-level `"vars"` array rather than inside state 0, exercising a JSON syntax error instead of an undeclared state variable. Replacing `"\"lastTok\":0"` with `"\"extra\":1,\"lastTok\":0"` targets state 0 as intended (line 394 already exercises `Missing_Field`/`Unexpected_Field` on state 0).

#### R3-F2. Explicitly tracked future hardening (non-blocking)
- **Replay boundary:** As documented in `replay/main.odin:31-34` and `implementation.md:15`, `odin/s3/replay` replays against the pure transition function `machine.odin`, whereas `client.odin` is verified via `client_test.odin`, `tests/storage`, and `smoke` loopback. Driving a scripted `Client` directly from ITF traces would tighten that link further.
- **Carry-over optional polish:** Guarded `any { ... }` alternatives in `s3.qnt` `step` (mean random trace length is still ~4.71, though the 8 new `quint test` witness runs now cover every reachability target deterministically), remaining acceptance-matrix edge cases listed in `tests.md:63-66`, `download_file` post-HEAD metadata failure attempt count (`client.odin:987`), optional Lean lemmas in `Verified.lean`, and a shared streaming SHA-256 helper in `odin/sigv4` (outside `odin/s3`).
