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
| [phase1-workspace-foundation.md](./active/phase1-workspace-foundation.md) | Ready | `design-docs/specs/architecture.md#workspace-structure` | 2026-12-02 |
| [phase1-s3-core.md](./active/phase1-s3-core.md) | Ready | `design-docs/specs/design-soko-client.md#layer-1-soko-s3-core-sans-io` | 2026-12-02 |
| [phase1-storage.md](./active/phase1-storage.md) | Ready | `design-docs/specs/design-storage-engine.md` | 2026-12-02 |
| [phase1-server.md](./active/phase1-server.md) | Ready | `design-docs/specs/architecture.md#server-architecture-soko` | 2026-12-02 |
| [phase1-client.md](./active/phase1-client.md) | Ready | `design-docs/specs/design-soko-client.md#layer-2-soko-client-async-sdk` | 2026-12-02 |
| [phase1-e2e-integration.md](./active/phase1-e2e-integration.md) | Ready | `design-docs/specs/architecture.md`, `design-docs/specs/command.md` | 2026-12-02 |

## Completed Plans

| Plan | Completed | Design Reference |
|------|-----------|------------------|
| (No completed plans yet) | - | - |

## Phase Dependencies (for impl-exec-auto)

**IMPORTANT**: This section is used by impl-exec-auto to determine which plans to load.
Only plans from eligible phases should be read to minimize context loading.

### Phase Status

| Phase | Status | Depends On |
|-------|--------|------------|
| 1 | READY | - |
| 2 | BLOCKED | Phase 1 |
| 3 | BLOCKED | Phase 2 |

### Phase to Plans Mapping

```
PHASE_TO_PLANS = {
  1: [
    "active/phase1-workspace-foundation.md",
    "active/phase1-s3-core.md",
    "active/phase1-storage.md",
    "active/phase1-server.md",
    "active/phase1-client.md",
    "active/phase1-e2e-integration.md",
  ],
  2: [
    # Phase 2: Read Acceleration (FD cache, sendfile, Packed Object Storage, derivatives)
  ],
  3: [
    # Phase 3: Extreme NVMe Scaling (io_uring, L1 footer cache)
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
