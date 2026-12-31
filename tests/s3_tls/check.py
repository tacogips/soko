"""Exercise S3 client trust against an ephemeral TLS 1.3 loopback peer."""

from concurrent.futures import ThreadPoolExecutor
import runpy
import socket
import ssl
import subprocess
import sys
import tempfile
import time
from pathlib import Path

helpers = runpy.run_path(str(Path(__file__).resolve().parents[1] / "tls" / "check.py"))
issue = helpers["issue"]
read_head = helpers["read_head"]
output = helpers["output"]


def exercise(binary, directory, mode, certificate, bundle, dials):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_3
    context.load_cert_chain(directory / f"{certificate}.pem", directory / f"{certificate}.key")
    with socket.socket() as listener:
        listener.settimeout(30)
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        authority = f"127.0.0.1:{listener.getsockname()[1]}"
        with subprocess.Popen([binary, authority, bundle, mode], stdin=subprocess.PIPE) as client:
            try:
                for dial in range(dials):
                    raw, _ = listener.accept()
                    with raw:
                        raw.settimeout(30)
                        if mode == "cancelled" and dial == 1:
                            # The second handshake stays silent. The signal must end it.
                            assert raw.recv(1), "no ClientHello on the second dial"
                            start = time.monotonic()
                            client.stdin.write(b"x")
                            client.stdin.flush()
                            code = client.wait(timeout=30)
                            took = time.monotonic() - start
                            print(f"cancel of the second dial: {took * 1000:.1f} ms")
                            assert code == 0 and took < 1, (code, took)
                            continue
                        try:
                            conn = context.wrap_socket(raw, server_side=True)
                        except (ssl.SSLError, ConnectionResetError):
                            if mode == "trusted":
                                raise
                            continue
                        with conn:
                            if mode != "trusted":
                                assert conn.recv(1) == b"", "refused certificate carried request data"
                                continue
                            request = read_head(conn)
                            assert request.startswith(b"HEAD /example-bucket/book HTTP/1.1\r\n"), request
                            conn.sendall(
                                b'HTTP/1.1 200 OK\r\nContent-Length: 10\r\nETag: "v1"\r\nConnection: close\r\n\r\n'
                            )
                assert client.wait(timeout=1800) == 0, (mode, certificate, bundle, client.returncode)
            finally:
                if client.poll() is None:
                    client.kill()
                    client.wait()


if __name__ == "__main__":
    binary = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory(dir=output(), prefix="s3-tls.") as scratch:
        directory = Path(scratch)
        issue(directory, "root", None)
        issue(directory, "loopback", "127.0.0.1")
        issue(directory, "wrong-host", "127.0.0.2")
        issue(directory, "other-ca", None)
        cases = (
            ("refused", "loopback", "-", 1),
            ("trusted", "loopback", directory / "root.pem", 1),
            ("refused", "loopback", directory / "other-ca.pem", 2),
            ("refused", "wrong-host", directory / "root.pem", 2),
            ("cancelled", "loopback", directory / "other-ca.pem", 2),
        )
        with ThreadPoolExecutor(max_workers=2) as workers:
            futures = [workers.submit(exercise, binary, directory, *case) for case in cases]
            for future in futures:
                future.result()
        print("S3 TLS fixture: all five cases passed")
