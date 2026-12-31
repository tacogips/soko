"""Run the S3 package suite and the loopback trust fixture."""

from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import subprocess
import sys
from shlex import join
from tempfile import TemporaryDirectory

from check_modes import modes
from raven_output import output


def run(*args, env=None):
    command = join(args)
    print(f"+ {command}", flush=True)
    result = subprocess.run(args, env=env, timeout=1800)
    print(f"exit {result.returncode} ({command})", flush=True)
    result.check_returncode()


def package_tests(mode, out):
    package = Path("odin/s3").resolve()
    binary = out / f"s3-transfer-tests-{mode}"
    # test:storage also runs these tests. Give each runner its own fixture paths.
    with TemporaryDirectory(dir=out, prefix="s3-native.") as scratch:
        run(
            "odin", "test", str(package), "-vet", f"-o:{mode}", "-keep-executable",
            "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-out:{binary}", env=dict(os.environ, RAVEN_OUTPUT_DIR=scratch),
        )
        # Counts descriptors and threads of the whole process, so it runs alone.
        run(
            str(binary), "-tests:s3.test_cancel_leaves_nothing",
            env=dict(os.environ, RAVEN_OUTPUT_DIR=scratch, S3_CANCEL_LEAKS="1"),
        )
        # Measure cancellation without the other package tests running beside it.
        run(
            str(binary), "-tests:s3.test_cancel_is_prompt",
            env=dict(os.environ, RAVEN_OUTPUT_DIR=scratch, S3_CANCEL_ALONE="1"),
        )


def tls_fixture(mode, out):
    binary = str(out / f"s3-tls-client-{mode}")
    run("odin", "build", "tests/s3_tls", "-vet", f"-o:{mode}", f"-out:{binary}")
    run(sys.executable, "-B", "tests/s3_tls/check.py", binary)


if __name__ == "__main__":
    out = output()
    with ThreadPoolExecutor(max_workers=2) as executor:
        for mode in modes():
            jobs = [executor.submit(check, mode, out) for check in (package_tests, tls_fixture)]
            for job in jobs:
                job.result()
