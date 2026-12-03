# Implementation Plans

This directory contains implementation plans that translate design documents into actionable implementation specifications.

## Purpose

Implementation plans bridge design documents (what to build) and actual code (how to build). They provide:
- Clear deliverables without code
- Trait and function specifications
- Dependency mapping for concurrent execution
- Progress tracking across sessions

## Directory Structure

```
impl-plans/
├── README.md              # This file
├── active/                # Currently active implementation plans
│   └── <feature>.md       # One file per feature being implemented
├── completed/             # Completed implementation plans (archive)
│   └── <feature>.md       # Completed plans for reference
└── templates/             # Plan templates
    └── plan-template.md   # Standard plan template
```

## File Size Limits

**IMPORTANT**: Implementation plan files must stay under 400 lines to prevent OOM errors.

| Metric | Limit |
|--------|-------|
| Line count | MAX 1000 lines |
| Modules per plan | MAX 8 modules |
| Tasks per plan | MAX 10 tasks |

Large features are split into multiple related plans with cross-references.

## Active Plans

| Plan | Status | Design Reference | Last Updated |
|------|--------|------------------|--------------|
| [phase3-foundation.md](./active/phase3-foundation.md) | Ready | `design-docs/specs/architecture.md`, `design-docs/specs/design-storage-engine.md`, `design-docs/specs/command.md` | 2026-12-03 |
| [phase3-storage-tail-cache.md](./active/phase3-storage-tail-cache.md) | Ready | `design-docs/specs/design-storage-engine.md#1-opt-in-bounded-l1-tailfooter-slice-cache-tail_cachers` | 2026-12-03 |
| [phase3-storage-read-backend.md](./active/phase3-storage-read-backend.md) | Ready | `design-docs/specs/design-storage-engine.md#3-readbackend-abstraction--feature-runtime-gated-linux-io_uring-read_backendrs` | 2026-12-03 |
| [phase3-server-config.md](./active/phase3-server-config.md) | Ready | `design-docs/specs/command.md#soko-serve-flags-and-options`, `design-docs/specs/design-storage-engine.md` | 2026-12-03 |
| [phase3-client-bench.md](./active/phase3-client-bench.md) | Ready | `design-docs/specs/command.md#soko-client-bench-read-profiles--output-schema`, `design-docs/specs/notes.md` | 2026-12-03 |
| [phase3-storage-engine-wiring.md](./active/phase3-storage-engine-wiring.md) | Ready | `design-docs/specs/design-storage-engine.md#phase-3-extreme-nvme-read-scaling` | 2026-12-03 |
| [phase3-server-read-wiring.md](./active/phase3-server-read-wiring.md) | Ready | `design-docs/specs/design-storage-engine.md`, `design-docs/specs/architecture.md` | 2026-12-03 |
| [phase3-e2e-verification.md](./active/phase3-e2e-verification.md) | Ready | `design-docs/specs/architecture.md`, `design-docs/specs/design-storage-engine.md`, `design-docs/specs/command.md` | 2026-12-03 |

## Completed Plans

| Plan | Completed | Design Reference |
|------|-----------|------------------|
| [phase1-workspace-foundation.md](./completed/phase1-workspace-foundation.md) | 2026-12-02 | `design-docs/specs/architecture.md#workspace-structure` |
| [phase1-s3-core.md](./completed/phase1-s3-core.md) | 2026-12-02 | `design-docs/specs/design-soko-client.md#layer-1-soko-s3-core-sans-io` |
| [phase1-storage.md](./completed/phase1-storage.md) | 2026-12-02 | `design-docs/specs/design-storage-engine.md` |
| [phase1-server.md](./completed/phase1-server.md) | 2026-12-02 | `design-docs/specs/architecture.md#server-architecture-soko` |
| [phase1-client.md](./completed/phase1-client.md) | 2026-12-02 | `design-docs/specs/design-soko-client.md#layer-2-soko-client-async-sdk` |
| [phase1-e2e-integration.md](./completed/phase1-e2e-integration.md) | 2026-12-02 | `design-docs/specs/architecture.md`, `design-docs/specs/command.md` |
| [phase2-foundation.md](./completed/phase2-foundation.md) | 2026-12-03 | `design-docs/specs/architecture.md`, `design-docs/specs/design-storage-engine.md` |
| [phase2-client-tls-h2.md](./completed/phase2-client-tls-h2.md) | 2026-12-03 | `design-docs/specs/design-soko-client.md`, `design-docs/specs/command.md` |
| [phase2-storage-fd-cache.md](./completed/phase2-storage-fd-cache.md) | 2026-12-03 | `design-docs/specs/design-storage-engine.md#reader-pinning--reclamation-safety` |
| [phase2-storage-packed-core.md](./completed/phase2-storage-packed-core.md) | 2026-12-03 | `design-docs/specs/design-storage-engine.md#hybrid-storage--packed-object-storage-phase-2` |
| [phase2-server-tls-config.md](./completed/phase2-server-tls-config.md) | 2026-12-03 | `design-docs/specs/architecture.md`, `design-docs/specs/command.md` |
| [phase2-server-sendfile.md](./completed/phase2-server-sendfile.md) | 2026-12-03 | `design-docs/specs/design-storage-engine.md#sendfile--http11-framing-contract-phase-2` |
| [phase2-server-derivatives-codec.md](./completed/phase2-server-derivatives-codec.md) | 2026-12-03 | `design-docs/specs/architecture.md#layer-breakdown` |
| [phase2-storage-engine-integration.md](./completed/phase2-storage-engine-integration.md) | 2026-12-03 | `design-docs/specs/design-storage-engine.md` |
| [phase2-server-wiring.md](./completed/phase2-server-wiring.md) | 2026-12-03 | `design-docs/specs/architecture.md`, `design-docs/specs/command.md` |
| [phase2-e2e-verification.md](./completed/phase2-e2e-verification.md) | 2026-12-03 | `design-docs/specs/architecture.md`, `design-docs/user-qa/qa-storage-defaults.md` |

## Phase Dependencies (for impl-exec-auto)

**IMPORTANT**: This section is used by impl-exec-auto to determine which plans to load.
Only plans from eligible phases should be read to minimize context loading.

### Phase Status

| Phase | Status | Depends On |
|-------|--------|------------|
| 1 | COMPLETED | - |
| 2 | COMPLETED | Phase 1 |
| 3 | READY | Phase 2 |

### Phase to Plans Mapping

```
PHASE_TO_PLANS = {
  1: [
    "completed/phase1-workspace-foundation.md",
    "completed/phase1-s3-core.md",
    "completed/phase1-storage.md",
    "completed/phase1-server.md",
    "completed/phase1-client.md",
    "completed/phase1-e2e-integration.md",
  ],
  2: [
    "completed/phase2-foundation.md",
    "completed/phase2-client-tls-h2.md",
    "completed/phase2-storage-fd-cache.md",
    "completed/phase2-storage-packed-core.md",
    "completed/phase2-server-tls-config.md",
    "completed/phase2-server-sendfile.md",
    "completed/phase2-server-derivatives-codec.md",
    "completed/phase2-storage-engine-integration.md",
    "completed/phase2-server-wiring.md",
    "completed/phase2-e2e-verification.md",
  ],
  3: [
    "active/phase3-foundation.md",
    "active/phase3-storage-tail-cache.md",
    "active/phase3-storage-read-backend.md",
    "active/phase3-server-config.md",
    "active/phase3-client-bench.md",
    "active/phase3-storage-engine-wiring.md",
    "active/phase3-server-read-wiring.md",
    "active/phase3-e2e-verification.md",
  ]
}
```

## Workflow

### Creating a New Plan

1. Use the `/impl-plan` command with a design document reference
2. Or manually create a plan using `templates/plan-template.md`
3. Save to `active/<feature-name>.md`
4. Update this README with the new plan entry
5. **IMPORTANT**: If plan exceeds 400 lines, split into multiple files

### Working on a Plan

1. Read the active plan
2. Select a subtask to work on (consider parallelization)
3. Implement following the deliverable specifications
4. Update task status and progress log
5. Mark completion criteria as done

### Completing a Plan

1. Verify all completion criteria are met
2. Update status to "Completed"
3. Move file from `active/` to `completed/`
4. Update this README

## Guidelines

- Plans contain NO implementation code
- Plans specify traits, functions, and file structures
- Subtasks should be as independent as possible for parallel execution
- Always update progress log after each session
- **Keep each plan file under 400 lines** - split if necessary
