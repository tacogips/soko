---
name: rust-coding-standards
description: Use when writing, reviewing, or refactoring Rust code. Provides type safety patterns, error handling, project layout, and async programming guidelines.
allowed-tools: Read, Grep, Glob
---

# Rust Coding Standards

This skill provides modern Rust coding guidelines and best practices for this project.

## When to Apply

Apply these standards when:
- Writing new Rust code
- Reviewing or refactoring existing Rust code
- Designing module APIs and public interfaces
- Implementing error handling strategies

## Core Principles

1. **Ownership Over Copying** - Leverage Rust's ownership system, avoid unnecessary clones
2. **Explicit Over Implicit** - Make types and intentions clear
3. **Simple Over Clever** - Prefer readable code over clever abstractions
4. **Fail Fast** - Catch errors at compile time via strong typing

## Source File Size

- **Hard limit**: No Rust source file (`*.rs`) under `src/`, `tests/`, `benches/`, or `examples/` should stay above **1000 lines**. If a file is at or past that size, **split it** in the same change set or as a focused follow-up.
- **How to split**: Prefer clear module boundaries around features, adapters, domain logic, test fixtures, or cohesive helpers. Keep public APIs stable with `mod` organization and `pub use` facades when callers already import from an established path.
- **Agents**: When editing or reviewing code, if a touched file is **1000+ lines**, treat splitting as **in scope** for the task unless the user explicitly excludes it.

## Worktree & Build Cache Hygiene

- **Shared build caches**: When using `git worktree` for parallel tasks or branches, share `SCCACHE_DIR` from the main repository cache so third-party crates are reused via `sccache` instead of rebuilt per worktree. Keep the default `~/.cargo` as `CARGO_HOME` (shared registry); do not override it per project, because mise links the installed Rust toolchain machine-wide through `$CARGO_HOME/bin`.
- **Mandatory post-merge cleanup**: Immediately after merging a worktree branch into the target branch, delete the worktree's `target/` directory and remove the worktree (`rm -rf <worktree>/target && git worktree remove <worktree> && rm -rf <worktree>`). Never leave stale worktrees or per-worktree `target/` directories on disk.

## Verification Scope (Changed Logic Only)

- **Default: test only the logic the change touched, not the whole crate.** Identify the changed functions, types, and modules (`git diff <base>` plus untracked files) and run only the tests that exercise them: `cargo nextest run -p <crate> -E 'test(<module>::)'`, `-E 'test(<test_name>)'`, or `--test <integration_binary> -E 'test(...)'` for integration tests that cover the changed code. Find them by the module path of the changed code and by searching tests for the changed symbol (`rg '<symbol>' crates/<crate>/tests crates/<crate>/src`).
- **Escalate to the crate only when the change is crate-wide.** Run the whole crate (`cargo nextest run -p <crate>`) only when the change affects the crate broadly: crate root or module wiring (`lib.rs`, `mod.rs`), `Cargo.toml` features or dependencies, a shared core type or trait used across most of the crate, build scripts, or macros. Otherwise stay at the logic level.
- **Dependents**: add tests in dependent crates only when a public API, shared type, trait, or serialized format changed, and again only the dependent tests that use the changed item (`rg '<item>'` in the dependent crate); escalate to the dependent crate as a whole only under the crate-wide rule above.
- **Compile and lint at crate level**: `cargo clippy -p <crate> --all-targets -- -D warnings` and `cargo fmt -p <crate>` for each changed crate (compile checks are cheap; they do not need narrowing).
- **Failed-test-only fix rounds**: when fixing test failures (including after a merge or rebase), rerun only the tests that failed (`cargo nextest run -p <crate> -E 'test(<name>)'`) on each round. After the targeted reruns pass, run the changed-logic test set once more at the end; never rerun whole crates per round.
- **Full-workspace tests** (`cargo nextest run --workspace`, `cargo test --workspace`, or a bare `cargo nextest run` at a workspace root) run **only when the user or the task's written acceptance criteria explicitly ask for them** (for example a release or merge gate).
- **Release builds** (`cargo build --release`, `--profile release`) run **only when actually cutting a release** (packaging or distributing binaries) or when the user explicitly asks. E2E and smoke tests, gates, and binary checks use dev-profile binaries (`target/debug`); otherwise use `cargo check` or a dev-profile `cargo build -p <crate>`.
- **Report the scope**: state which tests (filters) and crates were run and why any crate-wide run was needed, so a broader run can be requested when it is needed.

## Quick Reference

### Must-Use Patterns

| Pattern | Use Case |
|---------|----------|
| Newtype pattern | IDs, validated strings, domain types |
| `Result<T, E>` | All fallible operations |
| `#[must_use]` | Functions where ignoring return is likely a bug |
| `#[non_exhaustive]` | Public enums that may gain variants |
| Builder pattern | Complex struct construction |
| Type state pattern | Compile-time state machine validation |

### Must-Avoid Anti-Patterns

| Anti-Pattern | Alternative |
|--------------|-------------|
| `.unwrap()` in production | `?` operator or explicit handling |
| `panic!` for expected failures | Return `Result<T, E>` |
| String for all text | Newtype wrappers for semantic meaning |
| Deep module nesting (>3 levels) | Flat, feature-based structure |
| `pub` on everything | Minimal public API surface |
| `clone()` to satisfy borrow checker | Restructure ownership |

## Detailed Guidelines

For comprehensive guidance, see:
- [Error Handling Patterns](./error-handling.md) - Result, Option, thiserror, anyhow
- [Type Safety Best Practices](./type-safety.md) - Newtype pattern, type state, lifetimes
- [Project Layout Conventions](./project-layout.md) - Cargo workspace, module structure
- [Async Programming Patterns](./async-patterns.md) - tokio, async/await, channels
- [Security Guidelines](./security.md) - Credential protection, path sanitization, sensitive data handling

## Clippy Configuration

This project uses strict Clippy linting. Ensure your code passes:

```bash
cargo clippy --all-targets -- -D warnings
```

Common Clippy lints enabled:
- `clippy::pedantic` - Extra strictness
- `clippy::nursery` - Experimental lints
- `clippy::unwrap_used` - Disallow unwrap in production
- `clippy::expect_used` - Disallow expect in production

## Rustfmt Configuration

If present, `rustfmt.toml` defines formatting rules:

```toml
edition = "2024"
max_width = 100
use_small_heuristics = "Max"
```

## References

- [Rust API Guidelines](https://rust-lang.github.io/api-guidelines/)
- [Effective Rust](https://www.lurklurk.org/effective-rust/)
- [Rust Design Patterns](https://rust-unofficial.github.io/patterns/)
- [The Rust Performance Book](https://nnethercote.github.io/perf-book/)
