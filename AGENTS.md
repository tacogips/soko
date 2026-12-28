# Odin development

Use the odin-coding skill for package changes, raven-quint for state machines
and raven-lean for verified algorithms. Work from a reviewed invariant or theorem,
implement the smallest change that satisfies it, then run `mise run test`.
Use `mise run builds:prepare` to bootstrap `bin/raven`, then prepare Raven
storage and install the Quint support package with `raven init`. Use
`mise run verify:formal` for the project or `raven verify PATH` for a selection.
Keep generated traces and verification binaries under .raven. Check in a minimized failing
trace under tests when it becomes a regression test.

Checks compile without `-o:speed`. Only the release check, `mise run test:release` (`ODIN_CHECK_RELEASE=1`), adds it.
Take modes from scripts/check_modes.py, never from a private list.

Use the homebrew-release skill for Odin CLI archives, GitHub Releases for
Homebrew, tap formula updates and installation checks.

For Odin package boundaries and dependency checks, use the
[odin-package-design skill](.agents/skills/odin-package-design/SKILL.md).

## Temporary files

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
This creates `$ODIN_BUILD_ROOT/<checkout>-<hash>`, where ODIN_BUILD_ROOT
defaults to `$HOME/.builds/odin`. The hash is the first 12 hexadecimal digits
of SHA-256 of the canonical absolute checkout path. Never hardcode a checkout
name in the build root. For isolated runs use `mktemp -d "$root/run.XXXXXXXX"`.
Point TMPDIR, TMP and TEMP at that private run directory and clean up only
that run on exit. Keep Raven traces and verification binaries under `.raven`.

Use `python3 -B scripts/odin_paths.py --logical` to display paths through
the configured root, including `~/.builds` symlinks. The default form returns
the same directory with links resolved for tools that require it. Always
quote the result. Run checks directly in the current background job without
opening a terminal window or creating a `.command` launcher.
