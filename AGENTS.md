# Odin development

Use the odin-coding skill for package changes, raven-quint for state machines
and raven-lean for verified algorithms. Work from a reviewed invariant or theorem,
implement the smallest change that satisfies it, then run `mise run test`.
Keep generated traces and binaries under .raven. Check in a minimized failing
trace under tests when it becomes a regression test.

Use the homebrew-release skill for Odin CLI archives, GitHub Releases for
Homebrew, tap formula updates and installation checks.

For Odin package boundaries and dependency checks, use the
[odin-package-design skill](.agents/skills/odin-package-design/SKILL.md).

## Temporary files

Use `ODIN_BUILD_ROOT` or `$HOME/.builds/odin/<project>` for Odin intermediates.
For an isolated test home, create a private directory with an absolute
template under that root, e.g. `mktemp -d "$root/tmp/run.XXXXXXXX"` after
`mkdir -p "$root/tmp"`. Resolve the root before changing HOME. Point TMPDIR,
TMP and TEMP into the run directory and clean up only that run on exit.
Never use the home directory itself as a temporary directory prefix.
Keep Raven traces and verification binaries under `.raven`.
