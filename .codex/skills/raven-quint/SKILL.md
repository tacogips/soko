---
name: raven-quint
description: Specify transitions in Quint and reproduce ITF divergences in Odin.
---

Write the invariant independently of the implementation. Record the operation and
all inputs in the post-state, using op = "init" initially. Check with
`mise exec -- raven verify MODEL`. Use `raven veil install --check` to check
readiness. For a finite model, `raven quint verify MODEL --invariant NAME`
checks every reachable state with Veil. Use `raven quint refute MODEL NAME`
for witnesses and mutants. A simulator miss continues to Veil. Exit 3 means
no verdict. Add typed dispatch callbacks
in replay and compare every observable after initialization and each action.
Never populate actual outputs from expected fields. Use `raven quint test` for a direct replay run and retain the failing ITF path
and seed. Use `raven quint shrink INPUT NEW_FILE` for
deterministic step failures. Replay the shortened file before and after fixing
the implementation and keep it as a regression case.

For typed models, start from examples/kv_lease/raven.model.json. Map every input
and observable to its Quint declaration. Run `mise exec -- raven-quint codegen
examples/kv_lease/raven.model.json` after editing the schema. Review the generated
types and adapters, then use `check-codegen` with the same manifest to detect drift.
Use the Driver callbacks to apply only decoded inputs and compare actual fields
with the expected state. Copy borrowed strings and collections before retaining
them across steps. Run `mise run test:itf` and `mise run test:quint`. For a typed
failure, pass the compiled failing runner to `shrink INPUT NEW_FILE --runner BIN`
and verify the reduced trace also passes under the corrected runner.
