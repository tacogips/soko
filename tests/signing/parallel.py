"""Parallel downloads over loopback HTTP: real sockets, real threads and answers that break off."""
from collections import Counter
from hashlib import sha256
from http.server import ThreadingHTTPServer
from pathlib import Path
import re
import subprocess
import sys
from threading import Event, Lock
import time
from urllib.parse import unquote

from loopback import BUCKET, Objects, server, scratch

SIZE = 1_000_003
PART = 65_536
WORKERS = 4
RANGE = (70_000, 900_000)
CUT = 5 * PART  # first byte of the part that suffers
LIMIT = 10  # seconds that a request waits for a second one
# Number of GETs for each object. A stopped download sends an unknown number, below 16.
EXPECTED = {"whole": 16, "range": 13, "cut-once": 17, "moving-file": 2}
MOVED = 500_001  # bytes of the object that replaces a moving one: eight parts
HEADS = {"moving": 2, "moving-file": 2, "restless": 3}


class Parts(Objects):
    def handle_object(self):
        srv = self.server
        if self.command not in ("HEAD", "GET") or not self.valid(b"") or not self.path.startswith(BUCKET + "/"):
            return self.respond(403, b"<Error><Code>SignatureDoesNotMatch</Code></Error>")
        key = unquote(self.path[len(BUCKET) + 1:])
        with srv.lock:
            version = srv.versions[key]
            if self.command == "HEAD":
                srv.heads[key] += 1
                if key == "restless" or key == "moving-file" and version == 0:
                    srv.versions[key] += 1  # replaced while this answer is on its way
        data = srv.moved if key in HEADS and version else srv.source
        tag = f'"new{version}"' if version else '"old"'
        if self.command == "HEAD":
            return self.respond(200, data, ETag=tag)
        match = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers.get("Range", ""))
        if "If-Match" not in self.headers or not match and (key != "moving-file" or "Range" in self.headers):
            return self.respond(400)
        first, last = map(int, match.groups()) if match else (0, len(data) - 1)
        with srv.lock:
            srv.gets.append((key, first, last))
            number = sum(k == key for k, *_ in srv.gets)
            tries = srv.gets.count((key, first, last))
            # One round of one download. After a cancel the handlers of its requests outlive it.
            self.round = key, self.headers["If-Match"]
            srv.active[self.round] += 1
            srv.peak[self.round] = max(srv.peak[self.round], srv.active[self.round])
        if key == "whole" and number == 1:  # hold it until another request is open
            srv.met = srv.second.wait(LIMIT)
        elif key == "whole":
            srv.second.set()
        try:
            if self.headers["If-Match"] != tag:
                self.count_down()
                return self.respond(412)
            if not match:
                self.count_down()
                return self.respond(200, data, ETag=tag)
            self.send_part(key, first, last, data, tag, number, tries)
        except (BrokenPipeError, ConnectionResetError):
            pass  # a client that stops closes its connections

    def count_down(self):
        # Before the last byte: the client may open its next request as soon as it has it.
        with self.server.lock:
            self.server.active[self.round] -= 1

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
        if key == "replaced" or key == "moving" and tag == '"old"':
            with self.server.lock:
                self.server.versions[key] = 1
        self.wfile.write(body[-1:])

    do_HEAD = do_GET = do_PUT = do_DELETE = handle_object


def main(binary):
    source = b"".join(sha256(i.to_bytes(4, "big")).digest() for i in range(SIZE // 32 + 1))[:SIZE]
    with server(handler=Parts, cls=ThreadingHTTPServer) as srv, scratch() as root:
        srv.source, srv.moved, srv.gets = source, source[::-1][:MOVED], []
        srv.versions, srv.heads = Counter(), Counter()
        srv.lock, srv.second = Lock(), Event()
        srv.active, srv.peak = Counter(), Counter()
        srv.met = False
        Path(root, "source.bin").write_bytes(source)
        Path(root, "moved.bin").write_bytes(srv.moved)
        out = Path(root, "out")
        out.mkdir()
        for name in ("cut-always", "replaced", "cancel", *HEADS):
            (out / name).write_bytes(b"old file")
        subprocess.run([binary, str(srv.server_port), root], check=True, timeout=60)

        count = Counter(key for key, *_ in srv.gets)
        assert {k: count[k] for k in EXPECTED} == EXPECTED, count
        assert 0 < count["replaced"] < 16 and 0 < count["cancel"] < 16, count
        # The first round of "moving" stops early; the second one fetches eight parts.
        assert 9 < count["moving"] < 16 + 8 and 3 <= count["restless"] <= 3 * WORKERS, count
        assert {k: srv.heads[k] for k in HEADS} == HEADS, srv.heads
        for key, span in (("whole", (0, SIZE - 1)), ("range", RANGE), ("cut-once", (0, SIZE - 1))):
            ranges = sorted({(a, b) for k, a, b in srv.gets if k == key})
            ends = [span[0] - 1] + [b for _, b in ranges]
            assert ends[-1] == span[1] and all(a == e + 1 for (a, _), e in zip(ranges, ends)), (key, ranges)
        assert srv.gets.count(("cut-once", CUT, CUT + PART - 1)) == 2
        assert srv.gets.count(("cut-always", CUT, CUT + PART - 1)) == 3
        peak = max(srv.peak.values())
        assert srv.met and srv.peak["whole", '"old"'] >= 2 and peak <= WORKERS, (srv.met, srv.peak)
        files = {p.name: p.read_bytes() for p in out.iterdir()}
        assert files == {"whole": source, "range": source[RANGE[0]:RANGE[1] + 1], "cut-once": source,
                         "cut-always": b"old file", "replaced": b"old file", "cancel": b"old file",
                         "moving": srv.moved, "moving-file": srv.moved, "restless": b"old file"}, sorted(files)
        print(f"{len(srv.gets)} signed GETs in 9 downloads, {peak} at once")


if __name__ == "__main__":
    main(sys.argv[1])
