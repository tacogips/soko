"""Parallel downloads over loopback HTTP: real sockets, real threads and answers that break off."""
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
WORKERS = 4
RANGE = (70_000, 900_000)
CUT = 5 * PART  # first byte of the part that suffers
LIMIT = 10  # seconds that a request waits for a second one
# Number of GETs for each object. A stopped download sends an unknown number, below 16.
EXPECTED = {"whole": 16, "range": 13, "cut-once": 17}


class Parts(Objects):
    def handle_object(self):
        srv = self.server
        if self.command not in ("HEAD", "GET") or not self.valid(b"") or not self.path.startswith(BUCKET + "/"):
            return self.respond(403, b"<Error><Code>SignatureDoesNotMatch</Code></Error>")
        key = unquote(self.path[len(BUCKET) + 1:])
        data = srv.source
        tag = '"new"' if key in srv.replaced else '"old"'
        if self.command == "HEAD":
            return self.respond(200, data, ETag=tag)
        match = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers.get("Range", ""))
        if not match or "If-Match" not in self.headers:
            return self.respond(400)
        first, last = map(int, match.groups())
        with srv.lock:
            srv.gets.append((key, first, last))
            number = sum(k == key for k, *_ in srv.gets)
            tries = srv.gets.count((key, first, last))
            srv.active += 1
            srv.peak = max(srv.peak, srv.active)
        if key == "whole" and number == 1:  # hold it until another request is open
            srv.met = srv.second.wait(LIMIT)
        elif key == "whole":
            srv.second.set()
        try:
            if self.headers["If-Match"] != tag:
                self.count_down()
                return self.respond(412)
            self.send_part(key, first, last, data, tag, number, tries)
        except (BrokenPipeError, ConnectionResetError):
            pass  # a client that stops closes its connections

    def count_down(self):
        # Before the last byte: the client may open its next request as soon as it has it.
        with self.server.lock:
            self.server.active -= 1

    def send_part(self, key, first, last, data, tag, number, tries):
        self.close_connection = True
        body = data[first:last + 1]
        cut = first == CUT and (key == "cut-always" or key == "cut-once" and tries == 1)
        self.send_response(206)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Content-Range", f"bytes {first}-{last}/{len(data)}")
        self.send_header("ETag", tag)
        self.send_header("Connection", "close")
        self.end_headers()
        half = len(body) // 2
        try:
            self.wfile.write(body[:half])
            if cut:
                return
            if key == "cancel" and number > 1:
                time.sleep(0.3)  # time for the caller to cancel after the first part
            self.wfile.write(body[half:-1])
        finally:
            self.count_down()
        if key == "replaced":
            self.server.replaced.add(key)
        self.wfile.write(body[-1:])

    do_HEAD = do_GET = do_PUT = do_DELETE = handle_object


def main(binary):
    source = b"".join(sha256(i.to_bytes(4, "big")).digest() for i in range(SIZE // 32 + 1))[:SIZE]
    with server(handler=Parts, cls=ThreadingHTTPServer) as srv, tempfile.TemporaryDirectory(dir=".raven") as root:
        srv.source, srv.gets, srv.replaced = source, [], set()
        srv.lock, srv.second = Lock(), Event()
        srv.active = srv.peak = 0
        srv.met = False
        Path(root, "source.bin").write_bytes(source)
        out = Path(root, "out")
        out.mkdir()
        for name in ("cut-always", "replaced", "cancel"):
            (out / name).write_bytes(b"old file")
        subprocess.run([binary, str(srv.server_port), root], check=True, timeout=60)

        count = Counter(key for key, *_ in srv.gets)
        assert {k: count[k] for k in EXPECTED} == EXPECTED, count
        assert 0 < count["replaced"] < 16 and 0 < count["cancel"] < 16, count
        for key, span in (("whole", (0, SIZE - 1)), ("range", RANGE), ("cut-once", (0, SIZE - 1))):
            ranges = sorted({(a, b) for k, a, b in srv.gets if k == key})
            ends = [span[0] - 1] + [b for _, b in ranges]
            assert ends[-1] == span[1] and all(a == e + 1 for (a, _), e in zip(ranges, ends)), (key, ranges)
        assert srv.gets.count(("cut-once", CUT, CUT + PART - 1)) == 2
        assert srv.gets.count(("cut-always", CUT, CUT + PART - 1)) == 3
        assert srv.met and 2 <= srv.peak <= WORKERS, (srv.met, srv.peak)
        files = {p.name: p.read_bytes() for p in out.iterdir()}
        assert files == {"whole": source, "range": source[RANGE[0]:RANGE[1] + 1], "cut-once": source,
                         "cut-always": b"old file", "replaced": b"old file", "cancel": b"old file"}, sorted(files)
        print(f"{len(srv.gets)} signed range requests in 6 parallel downloads, {srv.peak} at once")


if __name__ == "__main__":
    main(sys.argv[1])
