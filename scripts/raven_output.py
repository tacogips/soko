"""Locate the verification output of this checkout."""
import os
from pathlib import Path
import subprocess

CHECKOUT = Path(__file__).resolve().parents[1]
RAVEN = CHECKOUT / "bin/raven"


def output() -> Path:
    try:
        result = subprocess.run(
            [RAVEN, "home", "--create", "--project", CHECKOUT], stdout=subprocess.PIPE
        )
    except FileNotFoundError:
        raise SystemExit("bin/raven is missing; run mise run build:cli") from None
    if result.returncode:
        raise SystemExit(result.returncode)
    value = Path(os.fsdecode(result.stdout.removesuffix(b"\n")))
    if not value.is_absolute():
        raise SystemExit("bin/raven home did not return an absolute path")
    return value
