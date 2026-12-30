"""Offline TLS fixture for odin/http. Loopback only, no external network.

Only the test fixture uses the macOS openssl command. No system trust edits.
Every case is a finite scripted peer on an ephemeral 127.0.0.1 port, joined
before the case returns. Cases:

  untrusted, wrong-host   real certificate validation failures
  trusted                 success, then the client must send close_notify
  garbage, reset          a non-TLS peer and a TCP reset are not validation
                          failures
  stall                   a silent peer is bounded by the connect budget
  truncated               close_notify before the declared length
  body-stall              a stalled body is bounded by the idle budget
"""
from pathlib import Path
import runpy
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import time


def output() -> Path:
    helper = Path(__file__).resolve().parents[2] / "scripts/raven_output.py"
    return runpy.run_path(str(helper))["output"]()


def issue(directory, label, address):
    def openssl(*args):
        subprocess.run(["/usr/bin/openssl", *args], cwd=directory, check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    key = label + ".key"
    csr = label + ".csr"
    cert = label + ".pem"
    openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-keyout", key,
            "-out", csr, "-subj", "/CN=" + label)
    ext = directory / (label + ".ext")
    if address:
        ext.write_text("basicConstraints=critical,CA:FALSE\nextendedKeyUsage=serverAuth\n"
                       "keyUsage=digitalSignature,keyEncipherment\nsubjectAltName=IP:" + address + "\n")
        issuer = ["-CA", "root.pem", "-CAkey", "root.key", "-CAcreateserial"]
    else:
        ext.write_text("basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n")
        issuer = ["-signkey", key]
    openssl("x509", "-req", "-in", csr, "-out", cert, "-days", "1", "-sha256",
            "-extfile", ext.name, *issuer)


def start_client(binary, listener, directory, mode):
    authority = f"127.0.0.1:{listener.getsockname()[1]}"
    return subprocess.Popen([binary, authority, directory / "root.pem", mode])


def finish_client(client, mode):
    if client.wait(timeout=10):
        raise AssertionError(f"TLS probe failed for {mode}")


def read_head(conn):
    data = b""
    while b"\r\n\r\n" not in data:
        part = conn.recv(4096)
        if not part or len(data) > 65536:
            raise AssertionError("incomplete request")
        data += part
    return data


def raw_case(binary, directory, mode):
    """Peers that never speak TLS."""
    with socket.socket() as listener:
        listener.settimeout(10)
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        client = start_client(binary, listener, directory, mode)
        try:
            raw, _ = listener.accept()
            with raw:
                raw.settimeout(8)
                raw.recv(4096)  # the ClientHello
                if mode == "garbage":
                    raw.sendall(b"HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n")
                    time.sleep(0.2)
                elif mode == "eof":
                    # An incomplete record followed by a TCP FIN must end the read loop.
                    raw.sendall(b"\x16\x03")
                    raw.shutdown(socket.SHUT_WR)
                    client.wait(timeout=8)
                elif mode == "reset":
                    # SO_LINGER 0 turns close() into a TCP reset.
                    raw.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                elif mode == "stall":
                    # Hold the connection open and silent until the client gives up.
                    client.wait(timeout=8)
            finish_client(client, mode)
        finally:
            if client.poll() is None:
                client.kill()
                client.wait()


def tls_case(binary, directory, mode):
    label = "other" if mode == "wrong-host" else "loopback"
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_3
    ctx.load_cert_chain(directory / (label + ".pem"), directory / (label + ".key"))
    handshake_expected = mode in ("trusted", "truncated", "body-stall")
    with socket.socket() as listener:
        listener.settimeout(10)
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        client = start_client(binary, listener, directory, mode)
        try:
            raw, _ = listener.accept()
            raw.settimeout(8)
            try:
                # suppress_ragged_eofs=False makes a TCP close without the
                # peer's close_notify raise instead of looking like EOF.
                with ctx.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False) as conn:
                    if not handshake_expected:
                        raise AssertionError("unexpected TLS handshake success")
                    data = read_head(conn)
                    if not data.startswith(b"GET /%E6%9D%B1?x=%2B HTTP/1.1\r\n"):
                        raise AssertionError("request target changed")
                    if mode == "trusted":
                        conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 9\r\nConnection: close\r\n\r\n"
                                     + "日本語".encode())
                        # A clean TLS close from the client is a close_notify alert:
                        # recv returns EOF. A bare TCP close raises SSLEOFError.
                        if conn.recv(1) != b"":
                            raise AssertionError("unexpected data after response")
                    elif mode == "truncated":
                        conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 10\r\nConnection: close\r\n\r\nabc")
                        try:
                            conn.unwrap().close()  # close_notify before the declared length
                        except (ssl.SSLError, OSError):
                            pass
                    else:  # body-stall
                        conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 10\r\nConnection: close\r\n\r\nabc")
                        client.wait(timeout=8)
            except (ssl.SSLError, ConnectionResetError):
                if handshake_expected:
                    raise
            finish_client(client, mode)
        finally:
            if client.poll() is None:
                client.kill()
                client.wait()


def exercise(binary, directory, mode):
    if mode in ("garbage", "reset", "eof", "stall"):
        raw_case(binary, directory, mode)
    else:
        tls_case(binary, directory, mode)


if __name__ == "__main__":
    binary = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory(dir=output()) as tmp:
        directory = Path(tmp)
        issue(directory, "root", None)
        issue(directory, "loopback", "127.0.0.1")
        issue(directory, "other", "127.0.0.2")
        for mode in ("untrusted", "wrong-host", "trusted", "garbage", "reset", "eof", "stall", "truncated", "body-stall"):
            exercise(binary, directory, mode)
        print("tls fixture: all cases passed")
