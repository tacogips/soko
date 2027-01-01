"""Run the S3 package suite and the loopback trust fixture."""

from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import subprocess
import sys
from shlex import join
from tempfile import TemporaryDirectory

from check_modes import modes
from raven_output import output


def successful_tests(stream):
    successful = set()
    for line in stream:
        print(line, end="", flush=True)
        match = re.search(r"\bTest #\d+ (\S+) changed state to Successful\.\s*$", line)
        if match:
            successful.add(match[1])
    return successful


def run(*args, env=None, selected=()):
    command = join(args)
    print(f"+ {command}", flush=True)
    if selected:
        # Drain both streams while the runner is active, including on failure.
        with subprocess.Popen(
            args, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace",
        ) as process, ThreadPoolExecutor(max_workers=1) as reader:
            report = reader.submit(successful_tests, process.stdout)
            try:
                code = process.wait(timeout=1800)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
                print(f"exit {process.returncode} after timeout ({command})", flush=True)
                raise
            successful = report.result()
    else:
        code = subprocess.run(args, env=env, timeout=1800).returncode
    print(f"exit {code} ({command})", flush=True)
    if code:
        raise subprocess.CalledProcessError(code, args)
    if selected:
        missing = set(selected) - successful
        if missing:
            raise RuntimeError(f"Selected tests did not report success: {', '.join(sorted(missing))}")


def listener_layout():
    source = Path("odin/s3/cancel_test.odin").read_text()
    numbers = re.findall(r"^(LISTENER_[A-Z_]+) :: (\d+)\b", source, re.MULTILINE)
    run("xcrun", "--show-sdk-path")
    run(
        "xcrun", "clang", "-std=c11", "-fsyntax-only", "-Wall", "-Werror",
        *(f"-D{name}={value}" for name, value in numbers), "tests/s3_listener/abi.c",
    )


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
        # A second build exposes HTTP's test entry point only to these tests.
        waiting = out / f"s3-connect-wait-{mode}"
        env = dict(os.environ, RAVEN_OUTPUT_DIR=scratch, S3_CONNECT_WAIT="1")
        cases = ("s3.test_cancel_connect_wait", "s3.test_connect_wait_without_signal")
        run(
            "odin", "test", str(package), "-vet", f"-o:{mode}", "-keep-executable",
            "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_LOG_STATE_CHANGES=true",
            "-define:HTTP_CONNECT_WAIT_FIXTURE=true", f"-define:ODIN_TEST_NAMES={','.join(cases)}",
            f"-out:{waiting}", env=env, selected=cases,
        )
        for name in ("s3.test_connect_wait_leaves_nothing", "s3.test_connect_wait_is_prompt"):
            run(str(waiting), f"-tests:{name}", env=env, selected=(name,))


def tls_fixture(mode, out):
    binary = str(out / f"s3-tls-client-{mode}")
    run("odin", "build", "tests/s3_tls", "-vet", f"-o:{mode}", f"-out:{binary}")
    run(sys.executable, "-B", "tests/s3_tls/check.py", binary)


if __name__ == "__main__":
    listener_layout()
    out = output()
    with ThreadPoolExecutor(max_workers=2) as executor:
        for mode in modes():
            jobs = [executor.submit(check, mode, out) for check in (package_tests, tls_fixture)]
            for job in jobs:
                job.result()
