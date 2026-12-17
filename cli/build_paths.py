"""Set up per-checkout storage without changing Raven's relative paths."""
from __future__ import annotations

import argparse
import errno
import hashlib
import os
from pathlib import Path
import re
import shutil
import stat
import sys
import tempfile


def checkout_dir(project: Path, root: Path) -> Path:
    project = project.resolve(strict=True)
    slug = re.sub(r"[^A-Za-z0-9._-]+", "-", project.name)[:64].strip(".-") or "project"
    digest = hashlib.sha256(os.fsencode(project)).hexdigest()[:16]
    return root.expanduser().resolve() / f"{slug}-{digest}"


def copy_artifact(source, destination):
    # Confinement tests leave named pipes. Never open one during migration.
    mode = os.lstat(source).st_mode
    if stat.S_ISFIFO(mode):
        os.mkfifo(destination, stat.S_IMODE(mode))
        shutil.copystat(source, destination)
        return destination
    if not stat.S_ISREG(mode):
        raise ValueError(f"cannot migrate active socket or device: {source}")
    return shutil.copy2(source, destination)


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
                shutil.copytree(path, staged, symlinks=True, copy_function=copy_artifact)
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


def configured_dir(project: Path) -> Path:
    """Resolve the user policy without loading code or settings from the workspace."""
    override = os.environ.get("RAVEN_BUILD_ROOT")
    if override:
        return checkout_dir(project, Path(override))
    home = Path.home()
    config = Path(os.environ.get("XDG_CONFIG_HOME") or home / ".config") / "raven/config.toml"
    fallback = checkout_dir(project, home / ".builds/raven")
    if not config.is_file():
        return fallback
    import tomllib
    with config.open("rb") as stream:
        build = tomllib.load(stream).get("build", {})
    if not isinstance(build, dict):
        raise ValueError(f"{config}: expected a [build] table")
    if "build-dir" not in build:
        return fallback
    pattern = build["build-dir"]
    if not isinstance(pattern, str) or not pattern.strip():
        raise ValueError(f"{config}: expected a nonempty build.build-dir string")
    name, digest = fallback.name.rsplit("-", 1)
    # Only the leaf is templated. A parent alone retains automatic isolation.
    path = Path(pattern).expanduser()
    if not path.is_absolute() or ".." in path.parts:
        raise ValueError(f"{config}: build-dir must be absolute or start with ~/")
    if not any(c in pattern for c in "{}"):
        return checkout_dir(project, path)
    leaf = path.name.replace("{workspace-name}", name).replace("{workspace-path-hash}", digest)
    if ("{workspace-path-hash}" not in path.name or any(c in str(path.parent / leaf) for c in "{}")):
        raise ValueError(f"{config}: use a workspace-path-hash in the final directory name")
    return path.parent.resolve() / leaf


def prepare(project: Path, root: Path | None = None, migrate: bool = False) -> None:
    project = project.resolve(strict=True)
    target = checkout_dir(project, root) if root is not None else configured_dir(project)
    for name in (".raven", "_apalache-out"):
        if target.is_relative_to(project / name):
            raise ValueError(f"invalid build root {root}")
    link_output(project / ".raven", target, migrate)
    if (project / ".raven").is_symlink():
        link_output(project / "_apalache-out", (project / ".raven").resolve() / "_apalache-out", migrate)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--migrate", action="store_true", help="move existing outputs while no builds are running")
    parser.add_argument("--project", type=Path, help="checkout containing .raven")
    parser.add_argument("--print-path", action="store_true", help="print the configured destination without writing")
    args = parser.parse_args()
    try:
        project = args.project if args.project is not None else Path(__file__).resolve().parents[1]
        if args.print_path:
            print(configured_dir(project))
        else:
            prepare(project, migrate=args.migrate)
    except (OSError, ValueError, RuntimeError) as error:
        parser.exit(1, f"Raven output setup failed: {error}\n")
