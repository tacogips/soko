"""Run the Odin compiler with a per-package output directory."""

import argparse
from hashlib import sha256
import os
from pathlib import Path
import subprocess
import sys


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("build", "run", "test"))
    parser.add_argument("package", type=Path)
    parser.add_argument("flags", nargs=argparse.REMAINDER, metavar="ODIN_FLAG")
    argv = sys.argv[1:]
    separator = argv.index("--") if "--" in argv else len(argv)
    args = parser.parse_args(argv[:separator])

    if any(flag == "-out" or flag.startswith("-out:") for flag in args.flags):
        parser.error("Set ODIN_BUILD_ROOT to change the output location.")

    package = args.package.resolve()
    is_source_file = package.is_file() and package.suffix == ".odin"
    if not (package.is_dir() or is_source_file):
        parser.error(f"Expected an Odin package directory or .odin file: {package}")

    package_name = package.stem if is_source_file else package.name
    package_hash = sha256(os.fsencode(package)).hexdigest()[:12]
    build_root = Path(os.environ.get("ODIN_BUILD_ROOT") or Path.home() / ".builds" / "odin")
    output_dir = build_root.expanduser().resolve() / f"{package_name}-{package_hash}"
    output_dir.mkdir(parents=True, exist_ok=True)
    output_name = package_name if args.command == "build" else f"{package_name}-{args.command}"

    command = ["odin", args.command, str(package), f"-out:{output_dir / output_name}"]
    if is_source_file:
        command.append("-file")
    print(f"Odin output directory: {output_dir}", flush=True)
    return subprocess.run([*command, *args.flags, *argv[separator:]]).returncode


if __name__ == "__main__":
    raise SystemExit(main())
