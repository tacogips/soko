"""Run the S3 package suite and the loopback trust fixture."""

from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import sys
from shlex import join
from tempfile import TemporaryDirectory

from check_modes import modes


def run(*args, cwd=None):
    command = join(args)
    print(f"+ {command}", flush=True)
    result = subprocess.run(args, cwd=cwd, timeout=1800)
    print(f"exit {result.returncode} ({command})", flush=True)
    result.check_returncode()


def package_tests(mode):
    package = Path("odin/s3").resolve()
    binary = Path(f".raven/s3-transfer-tests-{mode}").absolute()
    # test:storage also runs these tests. Give each runner its own fixture paths.
    with TemporaryDirectory(dir=".raven", prefix="s3-native.") as scratch:
        run(
            "odin", "test", str(package), "-vet", f"-o:{mode}", "-keep-executable",
            "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-out:{binary}", cwd=scratch,
        )


def tls_fixture(mode):
    binary = f".raven/s3-tls-client-{mode}"
    run("odin", "build", "tests/s3_tls", "-vet", f"-o:{mode}", f"-out:{binary}")
    run(sys.executable, "-B", "tests/s3_tls/check.py", binary)


if __name__ == "__main__":
    with ThreadPoolExecutor(max_workers=2) as executor:
        for mode in modes():
            jobs = [executor.submit(check, mode) for check in (package_tests, tls_fixture)]
            for job in jobs:
                job.result()
