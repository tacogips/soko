"""Match Odin output and scratch directories by canonical package path."""
from hashlib import sha256
import os
from pathlib import Path


def output_dir(package):
    package = Path(package).resolve()
    name = package.stem if package.is_file() and package.suffix == ".odin" else package.name
    digest = sha256(os.fsencode(package)).hexdigest()[:12]
    root = Path(os.environ.get("ODIN_BUILD_ROOT") or Path.home() / ".builds" / "odin")
    return root.expanduser().resolve() / f"{name}-{digest}"


def scratch_dir(package):
    path = output_dir(package) / "tmp"
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    return path


if __name__ == "__main__":
    print(scratch_dir(Path(__file__).resolve().parents[1]))
