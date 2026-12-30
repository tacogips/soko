# Raven alone, without Java and without the link `.raven`

Raven is pinned at a3db4be, the HTTP client at 641b75e. This slice changes how the project is checked and where output goes. The behaviour of the libraries does not change.

## 1. Gap

| Today | Where |
| --- | --- |
| `verify:formal` cannot start: the pinned Raven refuses `"verify": ["--backend", "tlc"]` (exit 2, 21 entries) | `raven.json`, every `verify` |
| Four models have no verdict with Veil: "the operator NAME is not supported" | `odin/s3/specs/walk.qnt:109`, `batch.qnt:123`, `cache.qnt:160`, `s3.qnt:172` |
| `raven init` and `builds prepare` make the link again, because `.gitignore` names it | `.gitignore:1-2`, `mise.toml` `builds:prepare` |
| 25 tasks write to `.raven/...` | `mise.toml`, 81 lines |
| Native tests and two replays use `.raven` in the working directory | `odin/objectfs/store_test.odin:49,128`, `odin/objectfs/replay/main.odin:226,532,590,598,605`, `odin/objectfs/replay_listing/files.odin:34,48,51`, `odin/publish/disk/sync_test.odin:41`, `odin/publish/replay/files.odin:32`, `odin/s3/client_test.odin:604,788`, `odin/s3/multipart_test.odin:23`, `tests/signing/main.odin:44` |
| Python drivers do the same | `git grep -n '[.]raven' -- '*.py'` |
| `build:tls` makes a link inside the HTTP client, which no longer ignores it | `mise.toml` `build:tls` |
| `test:http` puts its traces where the new HTTP client does not look | `mise.toml` `test:http`; the client reads `HTTP_ITF_DIR`, an absolute path |
| `deps.py` is older than Raven's copy | `.agents/skills/odin-package-design/scripts/deps.py` |
| CI has no Veil | `.github/workflows/verify.yml` |

Does not apply:

- Python helpers that Raven deleted: none is called. `git grep -nE 'build_paths|audit_axioms|bindings\.py|codegen\.py|shrink\.py|raven-setup|run_dir\.py' -- ':!vendor' ':!docs/migration'` finds nothing.
- Copies of Raven's tests or setup script: already gone. `counter`, `replay`, `examples`, `specs` and `proofs` stay, because `raven verify`, `test:quint`, `tests/negative.py` and the extraction steps of `test` use them. No tracked file is deleted.
- The first binary is already built in `bin/`.
- Tasks to remove: none. `verify`, `prove`, `model`, `replay` and `verify:lean` are already selections of `raven verify` or one `raven lean prove`.
- Unbounded models, `--max-steps`, Apalache: none.

## 2. What was measured

Every model was checked with TLC and with Veil: 21 models, all hold, and **both engines visit the same number of states in each**, from 42 (`counter`) to 1,141,248 (`objectfs`). The table is in the notes, `verdicts.md`.

The four models without a verdict pass an anonymous function to an action: `answerWith(p, judge, l => [])`. Quint 0.35.0 cannot translate that for Veil, but it can translate a named definition, as `stream.qnt` shows. With a name for the function each model holds, with the state count of the unchanged model under TLC: walk 196,486, batch 7,836, cache 16,023, s3 11,724. So no Java is left.

Tried in a copy with the changes of section 5: `odin/objectfs` 80 tests, `odin/s3` 312, `odin/publish/disk`, `odin/publish/replay` and `odin/objectfs/replay_listing` 2 each, all passed. `raven verify --list` with the new `raven.json`: 206 parts, 8 skipped, 0 unresolved, no Java, and only the 21 `check` lines differ.

## 3. User journey

```sh
git clone ... && cd soko
git submodule update --init --recursive
mise trust && mise install
mise run build:cli
mise exec -- raven veil install      # once per machine, about 5 GB
mise run verify:formal
mise run test
```

No step makes `.raven` or `_apalache-out`. `git status --short --ignored` shows `bin/` and `quint-odin/`.
An older checkout: `mise run builds:migrate` moves a real `.raven` directory and removes the links. After that nothing reads `.raven`.
Without Veil `verify:formal` fails and names `raven veil install`; nothing falls back to another engine.

## 4. Invariants

1. Each check of the base is still made: the same invariants over at least the same states, the same runs, seeds, traces and mutation controls.
2. Output goes to the directory that `raven home --create` prints. `.raven/X` becomes `$out/X` with the same `X`, so names that were separate stay separate.
3. Two checks that run at the same time never share a fixture. `test:storage` and `verify:soko-s3` both run the tests of `odin/s3`; the second one gets a private directory.
4. A test that does not know its directory stops with a message. It never writes to the working directory or a shared temporary name.
5. `tests/signing/check.py` and `loopback.py` can be imported by path without Raven and without `bin/raven`. Consumers do that.
6. The verdict of a model is never adjusted. The four edits give a name to an expression and nothing else.

## 5. Changes

### Models

`raven.json`: each `"verify": ["--backend", "tlc"]` becomes `"verify": [I]`, where `I` is the `invariant` of the same entry, else `safe`. That is `inv_all` for `sigv4.qnt` and `safe` for the other 20. No `engine` entry. No `refute` entry: the witnesses and wrong rules are the `runs`, and they stay.

The only edits of model text:

| File | New definition, before the action | The argument becomes |
| --- | --- | --- |
| `walk.qnt` | `pure def nothingKept(l: List[int]): List[int] = []` | `l => []` → `nothingKept`, in `answer` only |
| `batch.qnt` | `pure def effectAfter(e: str, w: str): str = add(e, replyOf(w))` | `(e, w) => add(e, replyOf(w))` → `effectAfter`, in `exchange` only |
| `cache.qnt` | `pure def isStrong(how: str): bool = how != "weak"` | `h => h != "weak"` → `isStrong`, in `answer` only |
| `s3.qnt` | `pure def allowedOnly(allowed: bool): bool = allowed` | `a => a` → `allowedOnly`, in `exchange` only |

One comment in `walk.qnt` gives the reason. The `wrong_*` runs keep their anonymous functions; the simulator accepts them.

### `odin/testdir` (new package, test support, like `odin/tracecheck`)

```odin
// Package testdir is test support: the directory in which native tests put their files.
package testdir

ENV :: "RAVEN_OUTPUT_DIR"

// root returns the absolute directory named by RAVEN_OUTPUT_DIR. Without one it prints how to set
// it and ends the program with exit code 2.
// lifetime: the caller's allocator owns the result.
root :: proc(allocator := context.temp_allocator) -> string
```

It imports `core:fmt` and `core:os` only. Use `os.lookup_env(ENV, allocator)` and `os.is_absolute_path`. Message:

```text
testdir: RAVEN_OUTPUT_DIR must name an absolute directory; run: mise exec -- raven builds run -- odin test PACKAGE ...
```

Users: the tests of `odin/objectfs` and `odin/s3`, and `tests/signing/main.odin`. No package of the libraries imports it.

The name `*_test.odin` does not keep a file out of an ordinary build; only the tag `#+test` does. Eleven test files lack it, among them the three that import `testdir`, so without the tag every program that imports `odin/s3` or `odin/objectfs` would also compile `testdir`. Each gets `#+test` as its first line, before `#+build` where there is one:

- `odin/objectfs`: `alloc`, `boundary`, `differential`, `integration`, `listing`, `names`, `round2`, `store` (`_test.odin`)
- `odin/s3`: `client`, `core`, `multipart` (`_test.odin`)

All files of a package get it together, because they share fixtures. `odin test` still runs all of them: 80 and 312 tests.

### Odin fixtures

- `odin/objectfs/store_test.odin`: `fx_path` returns `<testdir.root()>/<fx_rel>` and `fixture_begin` opens `testdir.root()`. Names below it stay.
- `odin/s3`: `TEST_DIR` and `MP_DIR` become procedures `test_dir()` and `mp_dir()` that return `<root>/s3/test-files` and `<root>/s3/multipart-files` in temporary memory. The literal at `client_test.odin:788` uses `test_dir()`.
- Replays and `odin/publish/disk` use `os.make_directory_temp("", ...)`, the rule of the ten other S3 replays, so they need no variable:
  - `publish/disk/sync_test.odin`, `publish/replay/files.odin`: `".raven"` becomes `""`.
  - `objectfs/replay_listing/files.odin`: the same; `fs.trusted_dir_open(dir)` and `fs.store_open(base, "store", BUCKET)`.
  - `objectfs/replay/main.odin`: `replay_trace` makes one directory `objectfs-replay-*` with `context.allocator` and opens it as `r.base`. `r.dir` is its absolute path. The store is `"store"` and an export `"export/<dest>"`, both relative to `r.base`; `read_export` reads `<r.dir>/export/<dest>`. `remove_run` removes `r.dir`. `RUN_ROOT` and the time in the name go.

Ownership in `objectfs/replay`: `replay_trace` owns the path string, the open directory and the store. Order at the end: close the store, close the directory, free the string. As today, the tree is removed after agreement and after a mutation run, and kept with its path printed after a real difference. The early returns with code 2 between making the directory and the first step must remove it. A failed `make_directory_temp` returns code 2, `"fixture"`.

### Python

`scripts/raven_output.py`, new, the only lookup in Python: `output() -> Path` runs `<checkout>/bin/raven home --create --project <checkout>`, with the checkout found from `__file__`. Take `vendor/odin-http-client/scripts/raven_output.py` and change the task name in its message to `build:cli`. It ignores the caller's `RAVEN_OUTPUT_DIR`, which can belong to another project.

- `tests/signing/check.py`: `output()` loads that file with `runpy.run_path` when called, never at import. `OUT` moves into `main`.
- `tests/signing/loopback.py`: imports `output` from `check` and offers `scratch()`, which returns `tempfile.TemporaryDirectory(dir=output())`. It and the drivers `cache`, `checksum`, `multipart`, `parallel`, `reader`, `resume` and `writes` use `scratch()` for `TemporaryDirectory(dir=".raven")`. Remove imports that are then unused.
- `tests/signing/reader.py`, a race that the base has too: the program could cancel before it had opened a second connection, and then none could be closed. The server lets it cancel only when the first answer is out and both others are inside their bodies.
- `tests/signing/parallel.py`: count open GETs for each round of a download, `(key, If-Match)`, not for all downloads together. The old count is a fault of the base: after a cancel the client may start the next download before the server's handlers of the old one have counted themselves out, so four workers can be seen as up to seven requests. The limit stays 4 and holds for each round; "two at once" is asked of `whole`, whose first GET is held. That the workers of one round end before the next HEAD is not judged here but by `odin/s3/restart_test.odin`.
- `tests/_port_base_common.py`: `Harness` makes its directory in `output()`. The path is now absolute; correct the comment that asks for a relative one.
- `tests/tls/check.py`: the program is `sys.argv[1]`, passed to `start_client`; certificates go below `output()`. `issue` and `read_head` keep their signatures, `tests/s3_tls/check.py` loads them.
- `tests/s3_tls/check.py`: certificates below `output()`.
- `scripts/check-soko-s3.py`: programs in `output()`, the names unchanged. `package_tests` passes `RAVEN_OUTPUT_DIR=<its scratch>` to `odin test`; `run` gets an `env` argument. This keeps invariant 3.

### mise.toml

Rule R1, for each task whose `run` contains `.raven/` (`git grep -n '[.]raven/' -- mise.toml`): the commands stay in their order and become one script,

```toml
run = '''
set -eu
out="$(bin/raven home --create)"
export RAVEN_OUTPUT_DIR="$out"
<the former commands, one per line, `.raven/X` written as "$out/X">
'''
```

Do not write `export RAVEN_OUTPUT_DIR="$(...)"`: it hides a failure. In the loops over modes keep `|| exit 1`. Arguments in single quotes that contain `.raven/` get double quotes, or `$out` stays text: `test:http` has `--out-itf="$out/http/trace-{seq}.itf.json"`. Set `-o:none` on check commands that previously used the compiler default. Preserve all other flags, defines, seeds and output names.

Rule R3: each task that runs `bin/raven`, directly or through `output()`, has `build:cli` in its `depends`, directly or through another task. On the base five tasks do not reach `build:cli`. Only `oracle:signing` needs it after this slice and gets it in the table. `test:fixture` runs only the self-test of `loopback.py`, which never calls `scratch()`, and must keep working without Raven. `odin`, `raven:checkout` and `test:release` do not call it.

By hand:

| Task | New |
| --- | --- |
| `[tools]` | `java` goes |
| `builds:prepare` | `run = "bin/raven init"`, which also makes the output directory |
| `builds:migrate` | `run = ["bin/raven builds migrate", "bin/raven builds unlink"]`, description: "Move an old local .raven directory to Raven's output directory and remove the links, while idle" |
| `build:ir` | description without `.raven/raven-ir` |
| `oracle:signing` | `depends = ["build:cli"]`, because `check.py` now asks `bin/raven` for the directory. Without it the task fails in a fresh clone, and `parity:signing` and `test` can start it before the binary exists |
| `build:tls` | `run = "python -B vendor/odin-http-client/scripts/prepare_tls.py"`, `depends` stays |
| `test:http` | R1 with the double quotes for `--out-itf`, and `export HTTP_ITF_DIR="$out/http"` before `quint run` and `odin test` |
| `test:tls` | `python tests/tls/check.py "$out/tls-client"` |
| `verify:packages` | `--forbid odin/testdir --forbid-tests-under odin/objectfs` for `odin/objectfs`, `--forbid odin/testdir --forbid-tests-under odin/s3` for `odin/s3`, and the search below. The two lines in `ODIN-PACKAGES.md` get the same flags |

At the end of `verify:packages`, so that the link does not come back:

```sh
old=$(git grep -nE '[.]raven/' -- '*.odin' '*.py' mise.toml ':!vendor' ':!.agents/skills/odin-package-design/scripts/deps.py' || true)
if [ -n "$old" ]; then
  printf 'use the directory that raven home prints instead of .raven in:\n%s\n' "$old" >&2
  exit 1
fi
```

The text `.raven in:` has no slash, and `[.]raven/` does not match itself.

The task `verify:formal`, already in `[tasks.test] depends`:

```toml
[tasks."verify:formal"]
depends = ["builds:prepare", "build:tls"]
description = "Check every model, proof, generated file and replay; raven veil install once per machine"
run = "bin/raven verify --jobs 2"
```

### Other files

- `.gitignore`: the lines `.raven` and `_apalache-out` go.
- `deps.py`: byte copy of `vendor/raven/.agents/skills/odin-package-design/scripts/deps.py`. Its `SKILL.md` takes Raven's two changed paragraphs and keeps the line `mise run builds:prepare`.
- `.github/workflows/verify.yml`: before `mise run test` add the steps `mise run build:cli` and `mise exec -- bin/raven veil install`. No `RAVEN_VEIL_HOME`.
- `AGENTS.md`: output goes to the directory of `raven home`; the line about `raven builds unlink`; `mise run builds:prepare`; checks with `raven quint verify` and `raven quint refute`, readiness with `raven veil install --check`; and

  ```text
  ## Fewer runs

  - While coding: `odin check` and the tests of the changed package.
  - Part finished: only its models and proofs, `raven verify PATH`.
  - Review: read the logs. Repeat only what is missing, failed or outdated.
  - Same inputs, options and Raven commit already passed: reuse the result.
  - Complete suite, `mise run test`: once, before the merge.
  ```

- `README.md`: section 3 as the setup; "Build output" without links; the TLS copy is in the HTTP client's `odin/tls`; the examples of extraction start with `out="$(raven home --create)"`; `raven quint verify specs/counter.qnt --invariant safe` instead of TLC.
- `ODIN-MIGRATION.md`, `ODIN-PACKAGES.md`, the comment in `objectfs.qnt:31`, and the skills `raven-quint`, `raven-ir`, `odin-coding` and `homebrew-release` in both `.claude` and `.codex`. In the skills take Raven's present wording for Veil and `refute`, and keep Soko's task names and release names.
- `docs/migration/ravenuse-soko.md` is linked as the present coverage: "TLC" becomes "Veil", and its first paragraph loses `raven builds prepare`.

Rule R2, prose and comments:

```sh
git grep -nE '(^|[^a-z])[.]raven' -- ':!vendor' ':!docs/migration' ':!*review.md'
```

"under `.raven`" becomes "in the directory that `raven home` prints"; a command with `.raven/X` gets `"$(raven home)/X"`; a path of old reference sources, `.raven/soko-baseline/...`, becomes `$(raven home)/soko-baseline/...`. The four prompts of each workflow in `.riela/workflows` follow the same rule, and `review.md` and `test.md` of each get the line "Follow Fewer runs in AGENTS.md: reuse logs that are newer than their inputs."
`docs/migration` (except the file above) and the `review.md` files are history and stay.

After the work the search may find only: `deps.py`, the description of `builds:migrate`, the message in `verify:packages`, and the lines in README and AGENTS.md that say how an old link is removed.

## 6. Lean and Quint

No new model and no new theorem: no state machine and no arithmetic is added. The four edits are judged by equal state counts and by their unchanged runs and replays.

## 7. Failure paths

| Case | Result |
| --- | --- |
| Veil missing | `verify:formal` fails and names the install command |
| `bin/raven` missing | the script says `mise run build:cli`; the shell tasks stop at the first line |
| `RAVEN_OUTPUT_DIR` missing or relative | exit 2 with the message of `testdir` |
| `.raven` is a real directory | Raven uses it until `builds:migrate`, as today |
| Path of the output with spaces | every use is quoted, or an argument vector |

## 8. Acceptance

| | Check | Expected, and from where |
| --- | --- | --- |
| A1 | `raven verify --list` | 206 parts, 8 skipped, 0 unresolved, no "needs Java"; against the base with its own Raven only the 21 `check` lines differ |
| A2 | `verify:formal`, complete | 206 passed; the state count in the log of each `check` equals the TLC column of `verdicts.md` |
| A3 | the same four models by `raven quint verify`, with a `java` first on `PATH` that leaves a mark | holds 196486, 7836, 16023, 11724; no mark |
| A4 | `odin/objectfs` 80 tests, `odin/s3` 312, `odin/publish/disk`, `odin/publish/replay`, both objectfs replays | the numbers of the base; `git status --short` clean of new files |
| A5 | `test:storage` and `verify:soko-s3` at the same time | both pass; `s3/test-files` of the second one is in its private directory |
| A6 | a fresh copy in a directory with a space in its name, private `RAVEN_BUILD_ROOT`, no `.raven`, no `bin/`: first `test:fixture`, then `oracle:signing` as the first task that needs Raven, then `builds:prepare`, `raven verify --list`, `test:tls`, `test:http`, `test:signing`, `parity:signing`, `test:publish` | pass; `bin/` is still absent after `test:fixture`, and `oracle:signing` builds it by itself; the traces of `test:http` are in `$out/http`, none is named `$out`; neither link exists; ignored files are those of section 3 |
| A7 | from another directory with its own `.raven`, a script loads `check.py` and `loopback.py` by path as the consumers do, uses `authorization`, `Objects` and `BUCKET`, with `bin/raven` absent | works, and that `.raven` is unchanged |
| A8 | a trace that differs in `objectfs/replay` | the kept store is where the message says; after agreement the temporary directory has no `objectfs-replay-*` |
| A9 | `mise run test` once | passes |
| A10 | the whole task `verify:packages`, not only its search | exit 0 |
| A11 | `tests/signing/parallel.py`, 10 runs, with the handlers of `cancel` held 0.5 s after their last large write | all pass; the old count fails in most of them |
| A12 | `tests/signing/reader.py`, 10 runs with a client whose requests after the first start 100 ms late, and 30 with the present client | all pass; the old fixture fails with the late client |

Mutation controls, in scratch copies or undone at once:

| | Change | Must happen |
| --- | --- | --- |
| M1 | `nothingKept` returns `l` | `raven quint refute` finds a violation of `safe` (tried: 3 states) |
| M2 | `effectAfter` returns `"Committed"` | the same (tried: 2 states) |
| M3 | `allowedOnly` returns `true` | the same (tried: 2 states) |
| M4 | run one `odin/s3` file test without `RAVEN_OUTPUT_DIR` | exit not 0, the message of `testdir`, no `.raven` in the working directory |
| M5 | put `.raven/x` into an Odin comment | `verify:packages` fails and names the line |
| M8 | remove `#+test` from `odin/s3/core_test.odin`, then from `odin/objectfs/store_test.odin` | `verify:packages` fails: `test source in production` with the file; for `store_test.odin` also `forbidden odin/testdir` |
| M9 | build `tests/parallel` with `workers = 6` and run the fixture for four | exit not 0; most runs fail at the limit of open requests |
| M10 | build `tests/reader` with a client that does not see the stop inside a body, 10 runs | exit 1 each: `no connection of the cancelled call was closed` |
| M6 | in `check.py` call `output()` at import | A7 fails |
| M7 | remove `depends` of `oracle:signing`, then run it without `bin/` | exit not 0, the message names `mise run build:cli` |

`isStrong` always `true` is **not** a control: `safe` still holds (14,376 states). The model does not say that an answer with a weak tag must not be stored. This is so on the base as well. It is a finding and stays open.

## 9. Consumers

Read only; copy to the notes.

| Consumer | Unchanged | Must change with the new pin |
| --- | --- | --- |
| all | imports, public API | `raven veil install` only to verify Soko itself. An old `.raven` in the submodule is no longer ignored and makes it look dirty: `raven builds unlink --project vendor/soko` once per checkout, and the same for `vendor/soko/vendor/odin-http-client` |
| bukko | `tests/one_store/loopback.py`, `tests/store_rest/loopback.py` (`Objects`, `BUCKET`), `mise.toml:539` | `mise.toml:538` goes: it calls a helper that Raven deleted and would make a link in the HTTP client. A build that imports `odin/http` needs the HTTP client's `odin/tls`, which `:539` makes |
| noko | `tests/storage_soko/s3/fixture.py` (`authorization` of `check.py`) | the revision test in `mise.toml:3131` |

Who runs the native tests of `odin/s3` or `odin/objectfs` directly from another project must set `RAVEN_OUTPUT_DIR`. No consumer does today.

## 10. Instructions

After each edit of an Odin file run the type check of the workflow. Build only what is run.

1. `bin/raven veil install --check` must say `ready`; build `bin/raven` from the pin first (`mise run build:cli`), an older binary does not know the command. Otherwise stop and report. Run `prepare_tls.py` once, `odin/http` does not compile without it.
2. The four model edits and `raven.json`. A1 and A3, at most two checks at once, 180 s each. M1 to M3.
3. `odin/testdir`, then the fixtures of `odin/objectfs` and `odin/s3`, then `tests/signing/main.odin`.
4. The replays and `odin/publish/disk`. A8.
5. `scripts/raven_output.py`, then the Python files in the order of section 5. A7, M6.
6. `.gitignore`, then `mise.toml`: R1 first, then the table. Compare the parsed file with the base: no task and no dependency of `test` lost, each former command present after replacing `"$out/` by `.raven/`, and R3 holds for every task (follow `depends` to `build:cli`).
7. `bin/raven builds unlink` in this checkout.
8. `deps.py`, CI, documents, skills, prompts: R2. Run the search and list what is left.
9. A4 to A6, A10, M4, M5, M7, M8, the safety check of the workflow, then A2 and A9 once each. A2 is part of A9: if A9 is complete, read its log instead of running A2 again.
10. Notes: `verdicts.md` with the durations of the final run, remaining Java (none), checks without a verdict (none), runs saved (section 11), section 9, the search of step 8, every exit status.

## 11. Runs saved

`verify:formal` was already the only place that proves, simulates and replays, so no duplicate task goes. What goes is 21 starts of TLC and its warm-up. A checker is compiled once per model text and reused, so a repeated `verify:formal` recompiles only changed models. The first run on a machine is slower than TLC: 17 to 128 s per model under load, against 5 to 38 s.

## 12. Open

- The gap in `cache.qnt` above.
- CI was not run. The install takes about 5 GB and up to an hour there; actions are still pinned by tag.
- `test:http` keeps its proof, type check and simulation of the HTTP client. `raven verify` treats that submodule as another checkout, and its own repository checks it.
- Six historical traces in `tests/regression` have no runner; `raven.json` skips them with a reason.
- Upstream: the pinned Quint refuses an anonymous function as an argument of an action. Smallest example for the notes: `action f(g: int => int): bool = n' = g(n)` with `action step = f(x => 0)`; with `pure def zero(x: int): int = 0` and `f(zero)` it is accepted. Raven reports it correctly (exit 3), so this is not a defect of Raven.
- Some test files of `odin/sigv4` and `odin/s3xml` also lack `#+test`. They import nothing new, so they are left as they are.
- Not measured: Linux, Windows, a machine without the Veil cache.

## Gekko gaps

None. No user interface, no Metal or framework binding, no code shared by Emaki and Bukko is touched.

## Implementation verification

The full `mise run --jobs 2 verify:formal` run passed all 206 parts with
8 configured skips. All 21 exhaustive checks matched the TLC baseline
state counts. The four direct checks ran with a Java sentinel that was
never called. All three model mutation controls found counterexamples.

The fresh-clone checks passed with spaces in the checkout and output paths.
Native checks passed for ObjectFS, S3, publication, and both ObjectFS replays.
Concurrent storage checks passed with separate S3 fixture directories.
Gate run 3 failed in `verify:packages` because missing `#+test` tags let
`odin/testdir` into the ordinary build of `odin/objectfs`. After adding the
eleven tags and both source-closure guards, the full `verify:packages` task
passed. M8 rejected both mutated packages. The ObjectFS control also
exposed `names_test.odin` temporarily so `store_test.odin` could resolve
its shared `bs` helper and reach the dependency check.

Gate run 5 passed prebuild and formal verification (206 passed, 8 skipped).
Its `test` task exited 1 in `test:parallel` with a peak of 6. In the base
fixture, handlers from the cancelled download could still be counted when
the next download started. The fixture now checks the four-request ceiling
per object key and `If-Match` value. The per-round count does not detect
workers overlapping across rounds. `odin/s3/restart_test.odin` checks
that the next round starts after the prior round's requests finish.

Complete logs are in the workflow notes.

| Check | Exit status | Log |
| --- | --- | --- |
| Gate run 5 | prebuild 0, `test` 1, `verify:formal` 0 | `verify-5.log` |
| A11 with delayed cancellation handlers | old fixture: 1 in 8 runs, 0 in 2. Corrected fixture: 0 in 10 runs | `a11-parallel-fixture.log` |
| M9 with six client workers | type check and build: 0. Fixture: 1 in all 10 runs, including 8 at the four-request ceiling | `m9-parallel-workers.log` |
| `mise run test:parallel` | 0 in all 3 runs | `test-parallel-1.log`, `test-parallel-2.log`, `test-parallel-3.log` |

Gate run 6 passed prebuild and formal verification (206 passed, 8 skipped).
Its `test` task exited 1 in `test:reader`. The base fixture could signal
cancellation after writing the first answer, before the other two requests
reached the server. The fixture now signals after the first answer and
after both slow responses have begun streaming their bodies. It checks
that both responses reached that point and still requires a connection
to close.

| Check | Exit status | Log |
| --- | --- | --- |
| Gate run 6 | prebuild 0, `test` 1, `verify:formal` 0 | `verify-6.log` |
| A12 with the late client and the current client | old fixture with late client 1 in 10 runs, corrected fixture with late client 0 in 10 runs, corrected fixture with current client 0 in 30 runs | `a12-reader-cancellation.log` |
| M10 with a client that ignores cancellation inside the body | fixture 1 in all 10 runs at the connection-close assertion | `m10-reader-body-stop.log` |
| `mise run test:reader` | 0 in all 3 runs | `test-reader-1.log`, `test-reader-2.log`, `test-reader-3.log` |

The independent gate owns the full `mise run test` and the formal rerun.
The cache coverage gap and platform and CI checks in section 12 remain open.
