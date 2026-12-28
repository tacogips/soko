---
name: odin-coding
description: Implement, build and test Odin packages with mise and Raven.
---

Start with `mise install` and `mise run builds:prepare` in a trusted checkout. Run `mise exec -- odin check src`
and `mise exec -- odin check replay` for fast feedback. Use `mise run build` for the
linked application. Keep transitions in a package independent of IO. Choose fixed
integer widths at the FFI boundary and document overflow and allocation ownership.
Use defer for owned allocations. Borrowed trace rows expire at the end of replay.
Run `mise run verify:formal` and `mise run test` before delivery. Report model coverage and proof scope separately.
