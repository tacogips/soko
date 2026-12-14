"""Set up per-checkout storage without changing Raven's relative paths."""
import argparse
import errno
import hashlib
import os
from pathlib import Path
import re
import shutil
import sys
import tempfile


def checkout_dir(project: Path, root: Path) -> Path:
    project = project.resolve(strict=True)
    slug = re.sub(r"[^A-Za-z0-9._-]+", "-", project.name)[:64].strip(".-") or "project"
    digest = hashlib.sha256(os.fsencode(project)).hexdigest()[:16]
    return root.expanduser().resolve() / f"{slug}-{digest}"


def link_output(path: Path, target: Path, migrate: bool) -> None:
    if path.is_symlink():
        if not path.is_dir():
            raise ValueError(f"{path} is a broken link or does not point to a directory")
        if path.resolve() != target:
            print(f"Keeping existing link {path} -> {path.resolve()}", file=sys.stderr)
        return
    if target.is_relative_to(path):
        raise ValueError(f"output would be inside itself: {target}")
    if target.is_symlink() or (target.exists() and not target.is_dir()):
        raise ValueError(f"expected an output directory at {target}")
    if path.exists():
        if not path.is_dir():
            raise ValueError(f"refusing to replace {path}")
        if not migrate:
            print(f"Keeping local {path.name}. Run mise run builds:migrate when idle to move it.", file=sys.stderr)
            return
        if target.exists() and any(target.iterdir()):
            raise ValueError(f"refusing to merge {path} with existing output at {target}")
        target.parent.mkdir(parents=True, exist_ok=True)
        try:
            path.rename(target)
        except OSError as exc:
            if exc.errno != errno.EXDEV:
                raise
            # Finish copying before switching the link. Retain the original if
            # a cross-volume copy fails or the destination cannot be published.
            with tempfile.TemporaryDirectory(dir=target.parent, prefix=".copy-") as tmp:
                staged = Path(tmp) / "output"
                shutil.copytree(path, staged, symlinks=True)
                staged.rename(target)
            backup = Path(tempfile.mkdtemp(dir=path.parent, prefix=".move-"))
            original = backup / "output"
            path.rename(original)
            try:
                path.symlink_to(target, target_is_directory=True)
            except BaseException:
                original.rename(path)
                backup.rmdir()
                raise
            shutil.rmtree(backup)
            return
        try:
            path.symlink_to(target, target_is_directory=True)
        except BaseException:
            target.rename(path)
            raise
        return
    target.mkdir(parents=True, exist_ok=True)
    try:
        path.symlink_to(target, target_is_directory=True)
    except FileExistsError:
        if not path.is_symlink() or path.resolve() != target:
            raise


def prepare(project: Path, root: Path, migrate: bool = False) -> None:
    project = project.resolve(strict=True)
    target = checkout_dir(project, root)
    for name in (".raven", "_apalache-out"):
        if target.is_relative_to(project / name):
            raise ValueError(f"invalid build root {root}")
    link_output(project / ".raven", target, migrate)
    if (project / ".raven").is_symlink():
        link_output(project / "_apalache-out", target / "_apalache-out", migrate)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--migrate", action="store_true", help="move existing outputs while no builds are running")
    args = parser.parse_args()
    root = Path(os.environ.get("RAVEN_BUILD_ROOT") or Path.home() / ".builds" / "raven")
    try:
        prepare(Path(__file__).resolve().parents[1], root, args.migrate)
    except (OSError, ValueError) as error:
        parser.exit(1, f"Raven output setup failed: {error}\n")
