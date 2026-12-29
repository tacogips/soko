# Soko Raven migration

Soko uses the pinned Raven CLI for output placement, project setup, proof
auditing, code generation, shrinking and formal verification. For a fresh
checkout, `mise run builds:prepare` builds and installs the CLI in `bin/`,
then runs `raven builds prepare` and `raven init`. The signing replay imports
the Quint support package published by `raven init`.

The native helper audit replaced Python calls in `mise.toml`, the package
dependency checker and the two shrink test drivers. Three tracked files are deleted:

- `scripts/raven-setup.py`: `raven init` and the submodule command replace it.
  Its compatibility links go with it.
- `tests/build_paths.py`: a copy of Raven's placement test that imports a
  module Raven deleted. Raven tests the behaviour.
- `tests/parity_native/spec/spec.odin`: identical to the spec embedded in the
  CLI, which supplies it from the prepared Raven output directory.

The live
counter, KV lease, Lean ABI and IR examples still serve the verification
inventory, mutation tests or extraction checks.

## Task names

`verify`, `prove`, `model`, `replay` and `verify:lean` keep their names as
short entry points. They hold no list of checks of their own.

| Task | Command | Parts |
| --- | --- | --- |
| `verify` | depends on `verify:formal` | The whole inventory. |
| `prove` | `raven verify proofs/Verified.lean` | The starter proof and its bindings. |
| `model` | `raven verify specs/counter.qnt` | The counter model, its TLC check, codegen, builds and replays. |
| `replay` | `raven verify replay` | The counter model, the `replay` build and its traces. |
| `verify:lean [FILE]` | `raven lean prove FILE` | One proof, which may be outside the project inventory. |

`test` depends on `verify:formal` and names `build:cli` directly.

## Coverage in `raven verify --list`

| Previous command or check | Inventory and retained checks |
| --- | --- |
| `verify` and the starter invocation in `test` | `model specs/counter.qnt`, `check specs/counter.qnt` (TLC), `replay replay (specs/counter.qnt)`, `proof proofs/Verified.lean` and `bindings lean-odin/lean.odin`. The native Lean edge-value program still runs in `test`. |
| `prove` and `verify:lean` | `proof proofs/Verified.lean` and the other `proof` entries. Use `raven verify FILE` for discovery-based selection or `raven lean prove FILE` for an explicit proof. |
| `model` | `check specs/counter.qnt` (TLC). |
| `replay` | `build replay` and `replay replay (specs/counter.qnt)`. The 10 traces, 30 steps and seed 42 carry over. |
| `test:quint` freshness and model checks | The two `codegen` entries and the TLC checks for `specs/counter.qnt` and `specs/kv_lease.qnt`. Clean and mutant runs with seed 7, negative codegen, shrinking and tampering remain in the test driver. |
| `test:signing` formal commands | `proof` entries for `Encoding.lean` and `Sort.lean`, the `sigv4.qnt` model with `inv_all`, its four named runs, wrong-rule runs and TLC, and `build` and generated and checked-in `replay` entries for `odin/sigv4/replay`. `test:signing` runs the native tests and the replay mutation controls. The exported oracle stays. |
| Signed header text | `odin/sigv4/fold/proofs/Fold.lean` extraction, definitions and vectors, and the `Words.lean` and `Block.lean` proofs. `test:signing` runs the native tables of the package and compares the Lean text with the real canonical request on every short value and list of headers. |
| `test:storage-proofs` and `test:s3-replay` formal commands | ObjectFS and S3 `proof` and `model` entries, plus `build` and generated and checked-in `replay` entries for `odin/objectfs/replay` and `odin/s3/replay`. TLC checks `objectfs.qnt`. The native replay tests with their mutation controls stay. |
| Paged listing | `odin/objectfs/paging/proofs/Paging.lean` extraction, definitions and vectors, `Page.lean` proof, `listing.qnt` simulation and TLC, and generated and checked-in replays with `odin/objectfs/replay_listing`. |
| Numbers, ranges and dates | `odin/decimal/proofs/Decimal.lean` and `odin/calendar/proofs/Calendar.lean` extraction, definitions and vectors, and the `Reading.lean` and `Dates.lean` proofs. `test:numbers` runs the native tables of both packages; the comparisons of the callers are in `test:storage`, `test:s3xml` and `test:signing`. |
| S3 requests | `odin/s3/retry/proofs/Retry.lean` extraction, definitions and vectors, `Bounded.lean` proof, `s3.qnt` simulation, wrong-rule runs and TLC, and generated and checked-in replays of real client calls with `odin/s3/replay`. `test:s3-replay` runs the native policy tests and the replay mutation controls. |
| Page walk | `odin/s3/pages/proofs/Pages.lean` extraction, definitions and vectors, `Totals.lean` proof, `walk.qnt` simulation, wrong-rule runs and TLC, and generated and checked-in replays on `Walk` and on `list_all` with `odin/s3/replay_walk`. `test:pages` runs the native table of the page decision and the replay mutation controls. |
| Parallel download | `odin/s3/parts/proofs/Parts.lean` extraction, definitions and vectors, `Cover.lean` proof, `parallel.qnt` simulation, wrong-rule runs and TLC, and generated and checked-in replays on `parts` and on `download_file_parallel` with real threads with `odin/s3/replay_parallel`. `test:parallel` runs the native tables of the parts, the replay mutation controls and the loopback HTTP cases. |
| Restarted download | `restart` in the extraction and proofs of `odin/s3/retry` (above), `restart.qnt` simulation, wrong-rule runs and TLC, and generated and checked-in replays on `download_file` and `download_file_parallel` with `odin/s3/replay_restart`. `test:restart` runs the replay mutation controls, `test:s3-replay` the native table and `test:parallel` the loopback HTTP cases. |
| Resumed download | `odin/s3/partial/proofs/Partial.lean` extraction, definitions and vectors, `Frame.lean` proof, `resume.qnt` simulation, wrong-rule runs and TLC, and generated and checked-in replays of several calls of `download_file_parallel` with `odin/s3/replay_resume`. `test:resume` runs the native table, the replay mutation controls and the loopback case with a killed client. |
| Effect of a failed write | `odin/s3/effect/proofs/Effect.lean` extraction, definitions and vectors, `Honest.lean` and `Body.lean` proofs, `effect.qnt` simulation, wrong-rule runs and TLC, and generated and checked-in replays with `odin/s3/replay_effect`. `test:writes` runs the native rule tests, the replay mutation controls and the loopback HTTP cases. Making and removing a bucket are two kinds of write in `effect.qnt`; `test:buckets` runs their loopback HTTP cases. |
| Streaming GET | `odin/s3/delivery/proofs/Delivery.lean` extraction, definitions and vectors, `Pieces.lean` proof, `stream.qnt` simulation, wrong-rule runs and TLC, and generated and checked-in replays of real `get_object_stream` calls with `odin/s3/replay_stream`. `test:stream` runs the native table, the replay mutation controls and the loopback HTTP cases, `test:storage` the native tests of the call. |
| Pinned reader | `odin/s3/spans/proofs/Spans.lean` extraction, definitions and vectors, `Joined.lean` proof, `reader.qnt` simulation, wrong-rule runs and TLC, and generated and checked-in replays of the calls of a real reader with `odin/s3/replay_reader`. `test:reader` runs the native table, the replay mutation controls and the loopback HTTP cases, `test:storage` the native tests of the calls and the comparison of the plan. |
| Local cache | `odin/s3/partial/proofs/Partial.lean` extraction, definitions and vectors, `Entry.lean` proof, `cache.qnt` simulation, wrong-rule runs and TLC, and generated and checked-in replays of real `get_object_cached` calls on a real directory with `odin/s3/replay_cache`. `test:cache` runs the native table, the replay mutation controls and the loopback case with a killed program, `test:storage` the native tests of the file and the calls. |
| SHA-256 checksum headers | `odin/s3/checksum/proofs/Checksum.lean` extraction, definitions and vectors, `Text.lean` proof, `checksum.qnt` simulation, wrong-rule runs and TLC, and generated and checked-in replays of real `get_object_bytes`, `download_file` and `download_file_parallel` calls with `odin/s3/replay_checksum`. `test:checksum` runs the native table, the replay mutation controls and the loopback HTTP cases, `test:storage` the native tests of the text, the headers and the calls. |
| Presigned URLs, bucket list | Not modelled and not proved. `test:storage` runs the native tests, and `test:buckets` compares the URLs with an independent signature and uses them with Python's `urllib`. The limits of the expiry are also in `sigv4.qnt`. |
| Batch delete | `odin/s3/batch/proofs/Batch.lean` extraction, definitions and vectors, `Answers.lean` proof, `batch.qnt` simulation, wrong-rule runs and TLC, and generated and checked-in replays of real `delete_objects` calls with `odin/s3/replay_batch`. `test:batch` runs the native table, the replay mutation controls and the loopback HTTP cases, which also cover the copy. The copy itself is a kind of write in `effect.qnt`. |
| Create-only upload | `create.qnt` simulation, wrong-rule runs and TLC, and generated and checked-in replays of real `upload_reader` calls with `odin/s3/replay_create`. The rule for the effect is the proof of `odin/s3/effect` (above). `test:create` runs the replay mutation controls, `test:storage` the native tests and the loopback HTTP cases. |
| Parallel upload of bytes | `odin/s3/layout/proofs/Layout.lean` extraction, definitions and vectors, `Cut.lean` proof, `bytes.qnt` simulation, wrong-rule runs and TLC, and generated and checked-in replays of real `upload_bytes` calls with real threads with `odin/s3/replay_bytes`. Where a part lies is the proof of `odin/s3/parts`. `upload.qnt` has a configuration for bytes. `test:bytes` runs the native table and the replay mutation controls, `test:storage` the native tests, the comparison with the former arithmetic and the loopback HTTP cases. |
| Progress | `odin/s3/progress/proofs/Progress.lean` extraction, definitions and vectors, and the `Rising.lean` proof. `test:create` runs the native table, `test:storage` the tests of both transfers. |
| `test:s3xml` proof and model check | `proof odin/s3xml/proofs/Verified.lean`, `parser.qnt` simulation, wrong-rule runs and TLC, and generated and checked-in replays on the phase machine and on `parse_document` with `odin/s3xml/replay`. `test:s3xml` runs the native tests and the replay mutation controls. |
| Durable file publication | `odin/publish/proofs/Machine.lean` extraction and vectors, `Order.lean` proof, `publish.qnt` simulation and TLC, and generated and checked-in replays on both filesystem executors. `test:publish` exercises the native transition table and replay mutation controls. |
| `test:multipart` proof and model check | `proof odin/s3/multipart/Upload.lean`, `upload.qnt` simulation, wrong-rule runs and TLC, and generated and checked-in replays on the upload controller with `odin/s3/multipart/replay`, with and without `create_only`. `test:multipart` runs the replay mutation controls. |

The pinned verifier discovers replay programs through their `quint-odin`
import, and every model of a Soko package has one. The nested HTTP client keeps
its own verification and TLS source preparation. IR extraction smoke
checks continue in `test` because their outputs are generated on demand.
Raven builds the IR worker with `-o:minimal`, which is Odin's default mode.
The historical gate-controller and rate-limiter mutation traces have no
runner in this checkout. The counter and KV regression traces are mapped
to their typed runners and still participate in their mutation controls.

## Gekko gaps

This slice has no Gekko API gaps. Emaki and Bukko both carry copies of the
old placement tests, setup and package-check helpers, and negative and
stage-three drivers. The native commands used here cover their shared
placement, setup, code generation and shrinking needs.
