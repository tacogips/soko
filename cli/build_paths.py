"""Set up per-checkout storage without changing Raven's relative paths."""
from __future__ import annotations

import argparse
import ctypes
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


def placement_conflict(path: Path, expected: Path, reason: str = "") -> None:
    try:
        mode = path.lstat().st_mode
        if stat.S_ISLNK(mode):
            actual = f"symlink to {os.readlink(path)}"
        elif stat.S_ISDIR(mode):
            actual = "directory"
        elif stat.S_ISREG(mode):
            actual = "file"
        else:
            actual = "existing entry"
    except FileNotFoundError:
        actual = "entry disappeared"
    raise ValueError(
        f"{reason}{path} ({actual}) conflicts with expected output {expected}; inspect with "
        "raven home and raven builds path. Stop writers and use raven builds migrate "
        "for a local directory; inspect and resolve conflicting links manually."
    )


def destination_conflict(path: Path) -> None:
    placement_conflict(path, path, "expected a real directory at the destination; ")


def link_output(path: Path, target: Path) -> None:
    """Publish one validated directory and tolerate a concurrent identical prepare."""
    if os.path.lexists(path):
        if not path.is_symlink() or not path.is_dir() or not target.is_dir() or not os.path.samefile(path, target):
            placement_conflict(path, target)
        return
    target.parent.mkdir(parents=True, exist_ok=True)
    try:
        target.mkdir()
    except FileExistsError:
        pass
    if target.is_symlink() or not target.is_dir():
        destination_conflict(target)
    try:
        path.symlink_to(target, target_is_directory=True)
    except FileExistsError:
        if not path.is_symlink() or not path.is_dir() or not os.path.samefile(path, target):
            placement_conflict(path, target)


def rename_exclusive(source: Path, destination: Path) -> None:
    """Atomically rename without replacing any existing directory entry."""
    libc = ctypes.CDLL(None, use_errno=True)
    src, dst = os.fsencode(source), os.fsencode(destination)
    if sys.platform == "darwin":
        function = libc.renamex_np
        result = function(src, dst, 4)  # RENAME_EXCL
    elif sys.platform.startswith("linux"):
        function = libc.renameat2
        result = function(-100, src, -100, dst, 1)  # RENAME_NOREPLACE
    else:
        raise OSError(errno.ENOTSUP, "exclusive rename unavailable")
    if result:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), str(destination))


def migrate_pair(local: Path, paired: Path, target: Path) -> None:
    slots = ((local, target), (paired, target / "_apalache-out"))
    # Do not follow links in the tree, and never open a FIFO.
    for source, _ in slots:
        if source.is_dir() and not source.is_symlink():
            for directory, dirs, files in os.walk(source, followlinks=False,
                                                  onerror=lambda error: (_ for _ in ()).throw(error)):
                for name in dirs + files:
                    entry = Path(directory) / name
                    mode = entry.lstat().st_mode
                    if not (stat.S_ISDIR(mode) or stat.S_ISREG(mode) or
                            stat.S_ISLNK(mode) or stat.S_ISFIFO(mode)):
                        raise ValueError(f"cannot migrate active socket or device: {entry}")
    backups = []
    links = []
    created = []
    published = []
    obstructed = []
    try:
        # Stash both originals before publishing either link.
        for source, dest in slots:
            if source.is_dir() and not source.is_symlink():
                holder = Path(tempfile.mkdtemp(dir=source.parent, prefix=".move-"))
                backup = holder / "output"
                try:
                    rename_exclusive(source, backup)
                except BaseException:
                    holder.rmdir()
                    raise
                backups.append((source, dest, backup, holder))
        for source, dest, backup, holder in backups:
            dest.parent.mkdir(parents=True, exist_ok=True)
            try:
                rename_exclusive(backup, dest)
                published.append((dest, backup, False))
            except OSError as exc:
                if exc.errno != errno.EXDEV:
                    if os.path.lexists(dest):
                        obstructed.append(dest)
                    raise
                with tempfile.TemporaryDirectory(dir=dest.parent, prefix=".copy-") as tmp:
                    staged = Path(tmp) / "output"
                    shutil.copytree(backup, staged, symlinks=True, copy_function=copy_artifact)
                    try:
                        rename_exclusive(staged, dest)
                    except OSError:
                        if os.path.lexists(dest):
                            obstructed.append(dest)
                        raise
                    published.append((dest, backup, True))
        for source, dest in slots:
            if not source.is_symlink():
                if not dest.exists():
                    dest.parent.mkdir(parents=True, exist_ok=True)
                    try:
                        dest.mkdir()
                    except FileExistsError:
                        obstructed.append(dest)
                        raise
                    created.append(dest)
                source.symlink_to(dest, target_is_directory=True)
                links.append(source)
        for source, dest in slots:
            if not source.is_symlink() or not source.is_dir() or not os.path.samefile(source, dest):
                raise ValueError(f"{source} does not point to expected output {dest}")
    except BaseException as error:
        problems = []
        for link in reversed(links):
            try:
                link.unlink()
            except OSError as exc:
                problems.append(str(exc))
        retained = list(obstructed)
        for directory in reversed(created):
            try:
                directory.rmdir()
            except OSError as exc:
                problems.append(f"created directory retained at {directory}: {exc}")
                retained.append(directory)
        for path in obstructed:
            problems.append(f"occupied destination retained at {path}")
        for dest, backup, copied in reversed(published):
            if any(path.is_relative_to(dest) for path in retained):
                problems.append(f"original retained at {dest}: contains retained output")
                retained.append(dest)
                continue
            if copied:
                try:
                    shutil.rmtree(dest)
                except OSError as exc:
                    problems.append(f"copy retained at {dest}: {exc}")
                    retained.append(dest)
            else:
                try:
                    rename_exclusive(dest, backup)
                except OSError as exc:
                    problems.append(f"original retained at {dest}: {exc}")
                    retained.append(dest)
        for source, dest, backup, holder in reversed(backups):
            try:
                present = backup.exists()
            except OSError as exc:
                problems.append(f"original may be retained at {backup} or {dest}: {exc}")
                present = False
            if present:
                try:
                    rename_exclusive(backup, source)
                except OSError as exc:
                    problems.append(f"original retained at {backup}: {exc}")
            try:
                if holder.exists() and not any(holder.iterdir()):
                    holder.rmdir()
            except OSError as exc:
                problems.append(f"holder retained at {holder}: {exc}")
        raise RuntimeError(f"migration failed: {error}; " + "; ".join(problems)) from error
    for source, dest, backup, holder in backups:
        if backup.exists():
            shutil.rmtree(backup)
        holder.rmdir()


def policy_dir(project: Path) -> tuple[Path, bool]:
    """Resolve the user policy without loading code or settings from the workspace."""
    override = os.environ.get("RAVEN_BUILD_ROOT")
    if override:
        return checkout_dir(project, Path(override)), True
    home = Path.home()
    config = Path(os.environ.get("XDG_CONFIG_HOME") or home / ".config") / "raven/config.toml"
    fallback = checkout_dir(project, home / ".builds/raven")
    if not config.is_file():
        return fallback, False
    import tomllib
    with config.open("rb") as stream:
        build = tomllib.load(stream).get("build", {})
    if not isinstance(build, dict):
        raise ValueError(f"{config}: expected a [build] table")
    if "build-dir" not in build:
        return fallback, False
    pattern = build["build-dir"]
    if not isinstance(pattern, str) or not pattern.strip():
        raise ValueError(f"{config}: expected a nonempty build.build-dir string")
    name, digest = fallback.name.rsplit("-", 1)
    # Only the leaf is templated. A parent alone retains automatic isolation.
    path = Path(pattern).expanduser()
    if not path.is_absolute() or ".." in path.parts:
        raise ValueError(f"{config}: build-dir must be absolute or start with ~/")
    if not any(c in pattern for c in "{}"):
        return checkout_dir(project, path), True
    leaf = path.name.replace("{workspace-name}", name).replace("{workspace-path-hash}", digest)
    if ("{workspace-path-hash}" not in path.name or any(c in str(path.parent / leaf) for c in "{}")):
        raise ValueError(f"{config}: use a workspace-path-hash in the final directory name")
    return path.parent.resolve() / leaf, True


def configured_dir(project: Path) -> Path:
    return policy_dir(project)[0]


def active_home(project: Path) -> Path:
    """Read the current output location without preparing or migrating it."""
    local = project.resolve(strict=True) / ".raven"
    try:
        local.lstat()
    except FileNotFoundError:
        return configured_dir(project)
    home = local.resolve(strict=True)
    if not home.is_dir():
        raise ValueError(f"expected a directory at {local}")
    return home


def prepare(project: Path, root: Path | None = None, migrate: bool = False) -> None:
    project = project.resolve(strict=True)
    target, explicit = (checkout_dir(project, root), True) if root is not None else policy_dir(project)
    local = project / ".raven"
    paired = project / "_apalache-out"
    if target == project or project.is_relative_to(target):
        if not migrate:
            placement_conflict(target, project / ".raven", "invalid output topology: ")
        raise ValueError(f"invalid output topology: {target} contains the checkout")
    if migrate:
        for ancestor in (target, *target.parents):
            if os.path.lexists(ancestor) and not ancestor.is_dir():
                raise ValueError(f"obstructed output path: {ancestor}")
        for dest in (target, target / "_apalache-out"):
            if dest.is_symlink() or (dest.exists() and not dest.is_dir()):
                raise ValueError(f"expected an output directory at {dest}")
        carried = local / "_apalache-out"
        if local.is_dir() and not local.is_symlink() and os.path.lexists(carried):
            if not carried.is_dir() or carried.is_symlink():
                raise ValueError(f"invalid carried output at {carried}")
        # Reject an invalid paired entry before moving either output.
        if paired.is_symlink():
            if not paired.is_dir():
                raise ValueError(f"{paired} is a broken link or does not point to a directory")
            expected = target / "_apalache-out"
            if not expected.is_dir() or not os.path.samefile(paired, expected):
                raise ValueError(f"{paired} points to {paired.resolve()}, expected {expected}; inspect before migration")
        elif paired.exists() and not paired.is_dir():
            raise ValueError(f"refusing to replace {paired}")
        if os.path.lexists(local) and not local.is_symlink() and not local.is_dir():
            raise ValueError(f"refusing to replace {local}")
        if local.is_symlink() and (not local.is_dir() or not target.is_dir() or not os.path.samefile(local, target)):
            raise ValueError(f"{local} conflicts with expected output {target}; inspect before migration")
        if local.exists() and not local.is_symlink() and target.exists():
            raise ValueError(f"refusing occupied migration destination {target}")
        if paired.exists() and not paired.is_symlink() and (target / '_apalache-out').exists():
            raise ValueError(f"refusing occupied migration destination {target / '_apalache-out'}")
        if local.is_dir() and not local.is_symlink() and paired.exists() and os.path.lexists(local / '_apalache-out'):
            raise ValueError("refusing to merge paired output with output carried inside .raven")
    if not migrate:
        def entry_mode(path: Path):
            try:
                return path.lstat().st_mode
            except FileNotFoundError:
                return None

        if explicit and target.is_symlink():
            destination_conflict(target)
        local_mode = entry_mode(local)
        if local_mode is not None and stat.S_ISLNK(local_mode):
            if not local.is_dir():
                placement_conflict(local, target)
            if explicit and (not target.is_dir() or not os.path.samefile(local, target)):
                placement_conflict(local, target)
            target = local.resolve()
            if target == project or project.is_relative_to(target):
                raise ValueError(f"invalid output topology: {local} resolves to {target}; expected a destination outside the checkout ancestry; inspect with raven home and raven builds path")
        elif local_mode is not None:
            if not stat.S_ISDIR(local_mode) or explicit:
                placement_conflict(local, target)
            paired_mode = entry_mode(paired)
            if paired_mode is not None and not paired.is_dir():
                placement_conflict(paired, paired, "expected a usable directory at the paired entry; ")
            return
        paired_mode = entry_mode(paired)
        if paired_mode is not None and stat.S_ISLNK(paired_mode):
            if not paired.is_dir() or not (target / "_apalache-out").is_dir() or not os.path.samefile(paired, target / "_apalache-out"):
                placement_conflict(paired, target / "_apalache-out")
        elif paired_mode is not None:
            placement_conflict(paired, target / "_apalache-out")
        for dest in (target, target / "_apalache-out"):
            if dest.is_symlink() or (dest.exists() and not dest.is_dir()):
                destination_conflict(dest)
    for name in (".raven", "_apalache-out"):
        if target.is_relative_to(project / name):
            if not migrate:
                raise ValueError(f"invalid output topology: configured destination {target} traverses checkout slot {project / name}; choose a destination outside that slot; inspect with raven home and raven builds path")
            raise ValueError(f"invalid build root {root}")
    if migrate:
        migrate_pair(local, paired, target)
        return
    link_output(local, target)
    link_output(paired, target / "_apalache-out")
    for path, expected in ((local, target), (paired, target / "_apalache-out")):
        if expected.is_symlink() or not expected.is_dir():
            destination_conflict(expected)
        if not path.is_symlink() or not path.is_dir() or not os.path.samefile(path, expected):
            placement_conflict(path, expected)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--migrate", action="store_true", help="move existing outputs while no builds are running")
    parser.add_argument("--project", type=Path, help="checkout containing .raven")
    parser.add_argument("--print-path", action="store_true", help="print the configured destination without writing")
    parser.add_argument("--print-home", action="store_true", help="print the active output directory without writing")
    args = parser.parse_args()
    try:
        project = args.project if args.project is not None else Path(__file__).resolve().parents[1]
        if args.print_home:
            print(active_home(project))
        elif args.print_path:
            print(configured_dir(project))
        else:
            prepare(project, migrate=args.migrate)
    except (OSError, ValueError, RuntimeError) as error:
        parser.exit(1, f"Raven output setup failed: {error}\n")
