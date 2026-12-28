---
name: odin-package-design
description: Decide when to split or merge Odin packages, design allocator and lifetime boundaries, and verify imports during library, application, or Rust-to-Odin migrations.
---

# Odin package design

First identify the consumers, the invariant they depend on and the code
that owns each allocation or external handle. Read the nearest AGENTS.md
and ODIN-PACKAGES.md when present. Inspect package imports and at least
one real call site before moving code.

## Choose a boundary

- Start with one directory per cohesive API. Use multiple files in that
  package for code sharing private state. Keep representation helpers
  private with `@(private)` or `@(private = "file")`. Check visibility
  from an importing package. An internal-looking directory name alone
  does not hide declarations.
- Split when consumers can avoid a platform, provider or foreign dependency,
  when two implementations share a stable contract, or when a state machine
  can be replayed without device or process setup. Identify the specific
  import the split removes. File length and old crate boundaries are weak
  evidence. Prefer merging packages that merely forward each other's state.
- Keep shared types and operations with their owner. Adapters import the
  contract. Compose concrete adapters in the host. For a cycle, move the
  composition outward or pass a small proc and context pointer with an
  explicit lifetime. Avoid generic common packages.
- Transfer borrowed slices only for a stated lifetime. Specify the allocator,
  cleanup operation, failure state and cancellation behavior for owned data.
  Keep a hot loop and its contiguous storage together. Measure allocations
  and latency before adding copies or per-element callbacks.
- Place platform code in target-specific files when the same package API
  remains meaningful. Separate the backend when headless consumers would
  otherwise import it. Keep C handles private and expose domain operations.
  Pin external source dependencies using this repository's submodule policy.

## Verify the decision

1. Name an entry package and its allowed dependencies. From the repository
   root run the helper below through the pinned toolchain. Repeat after the
   change. Use paths relative to the repository root. Supply existing
   directories for optional required or forbidden subtrees.

   ```sh
   mise run builds:prepare
   mise exec -- python .agents/skills/odin-package-design/scripts/deps.py counter
   ```

   The helper checks the configured Raven output directory before compiling.
   It prepares both `.raven` and `_apalache-out` through Raven. If either
   conflicts with the configuration, inspect both entries and resolve the
   conflict before retrying. The helper never migrates existing data.

   Replace `counter` with the actual entry directory. Reproduce local
   collection flags with `--collection name=path` for each collection.
   Pass each project-defined compiler attribute as `--attribute NAME`.
   The helper builds an object under .raven and reports the repository
   directories in the compiler's source list. For example, add
   `--forbid vendor/gui` to check a headless library or `--require counter`
   for its consumer. This is a transitive source list for one build.
   It can include test sources. Check for a test-only import before
   moving any code. Inspect direct imports to explain a path,
   and check the final linked binary separately for native dependencies.
2. Exercise the API from an external consumer and run the affected package
   and host tests. Check failed allocation, rollback and release where
   ownership changes. Confirm the old dependency is absent from the
   intended consumer. Preserve tests that catch accidental reintroduction.
3. Keep Lean contracts and Quint models beside their owner where practical.
   Replay through the public production transitions from a separate package.
   Update the model and run repository verification if the contract changes.
   Report what the proof covers separately from native behavior.

Record the retained or removed import, lifetime rule, verification result
and any intentional semantic change. A review request alone does not
authorize a repository-wide rewrite.
