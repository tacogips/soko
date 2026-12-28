"""A download that is killed and made again, over loopback HTTP: real sockets, threads and files."""
from collections import Counter
from hashlib import sha256
from http.server import ThreadingHTTPServer
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from threading import Event, Lock
import time
from urllib.parse import unquote

from loopback import BUCKET, Objects, server

SIZE = 1_000_003
PART = 65_536
PARTS = 16
WHOLE = 8  # parts that the first run gets
LIMIT = 60  # seconds; generous, the machine may be busy
PREFIX = ".soko-s3-part-"


class Parts(Objects):
    def handle_object(self):
        srv = self.server
        if self.command not in ("HEAD", "GET") or not self.valid(b"") or not self.path.startswith(BUCKET + "/"):
            return self.respond(403, b"<Error><Code>SignatureDoesNotMatch</Code></Error>")
        key = unquote(self.path[len(BUCKET) + 1:])
        with srv.lock:
            tag, data, first_run = srv.tag, srv.data, srv.first_run
        if self.command == "HEAD":
            return self.respond(200, data, ETag=tag)
        match = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers.get("Range", ""))
        if not match or self.headers.get("If-Match") != tag:
            return self.respond(412 if match else 400)
        first, last = map(int, match.groups())
        with srv.lock:
            srv.gets.append((key, first, last))
            held = first_run and len(srv.gets) > WHOLE
        self.close_connection = True
        body = data[first:last + 1]
        self.send_response(206)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Content-Range", f"bytes {first}-{last}/{len(data)}")
        self.send_header("ETag", tag)
        self.send_header("Connection", "close")
        self.end_headers()
        try:
            if held:  # half a part, then nothing more until the client is dead
                self.wfile.write(body[:len(body) // 2])
                self.wfile.flush()
                srv.killed.wait(LIMIT)
                return
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass  # the client was killed

    do_HEAD = do_GET = do_PUT = do_DELETE = handle_object


def entries(out):
    """Entries in the table of the only download in out."""
    tables = [p for p in out.iterdir() if p.name.startswith(PREFIX) and p.name.endswith(".table")]
    if not tables:
        return 0
    data = tables[0].read_bytes()
    return sum(any(data[i:i + 32]) for i in range(0, len(data), 32))


def run(binary, srv, out, key, replace):
    old, new = srv.source, srv.source[::-1]
    with srv.lock:
        srv.tag, srv.data, srv.gets, srv.first_run = '"old"', old, [], True
    srv.killed = Event()
    (out / key).write_bytes(b"old file")
    command = [binary, str(srv.server_port), str(out), key]
    client = subprocess.Popen([*command, sha256(old).hexdigest()])
    try:
        end = time.monotonic() + LIMIT
        while entries(out) < WHOLE:
            assert client.poll() is None and time.monotonic() < end, (client.poll(), entries(out))
            time.sleep(0.01)
    finally:
        client.kill()
        code = client.wait()
        srv.killed.set()
    assert code == -9, code
    names = sorted(p.name for p in out.iterdir())
    assert len(names) == 3 and names[1] == names[0] + ".table" and names[0].startswith(PREFIX), names
    assert (out / key).read_bytes() == b"old file"

    with srv.lock:
        srv.first_run, srv.gets = False, []
        if replace:
            srv.tag, srv.data = '"new"', new
    right = new if replace else old
    second = subprocess.run([*command, sha256(right).hexdigest()], check=True, timeout=LIMIT, capture_output=True, text=True)
    fetched = Counter(first for _, first, _ in srv.gets)
    reused = int(second.stdout)
    assert set(fetched.values()) == {1}, fetched
    assert sum(last - first + 1 for _, first, last in srv.gets) + reused == SIZE, (reused, fetched)
    assert len(fetched) == (PARTS if replace else PARTS - WHOLE), fetched
    assert (out / key).read_bytes() == right
    assert [p.name for p in out.iterdir()] == [key], sorted(p.name for p in out.iterdir())
    (out / key).unlink()
    return len(fetched)


def main(binary):
    with server(handler=Parts, cls=ThreadingHTTPServer) as srv, tempfile.TemporaryDirectory(dir=".raven") as root:
        srv.source = b"".join(sha256(i.to_bytes(4, "big")).digest() for i in range(SIZE // 32 + 1))[:SIZE]
        srv.lock, srv.killed = Lock(), Event()
        counts = [run(binary, srv, Path(root), key, replace) for key, replace in (("same", False), ("replaced", True))]
        print(f"killed after {WHOLE} parts; the next run sent {counts[0]} GETs, and {counts[1]} for a new object")


if __name__ == "__main__":
    main(sys.argv[1])
