"""The pinned reader over loopback HTTP: joined ranges, cuts, a replaced object, a kept tail, cancel."""
from collections import Counter
from hashlib import sha256
from http.server import ThreadingHTTPServer
from pathlib import Path
import re
import subprocess
import sys
from threading import Event, Lock, Semaphore
import time
from urllib.parse import unquote

from loopback import BUCKET, Objects, server, scratch

SIZE = 1_000_003
SPANS = [(0, 3_999), (500_000, 549_999), (900_000, SIZE - 1)]
TAIL = (SIZE - 4096, SIZE - 1)
LIMIT = 10  # seconds that a request waits for another event


class Reader(Objects):
    def handle_object(self):
        srv = self.server
        if self.command not in ("HEAD", "GET") or not self.valid(b"") or not self.path.startswith(BUCKET + "/"):
            return self.respond(403, b"<Error><Code>SignatureDoesNotMatch</Code></Error>")
        key = unquote(self.path[len(BUCKET) + 1:])
        with srv.lock:
            tag = f'"v{srv.versions[key]}"'
            if self.command == "HEAD":
                srv.heads[key] += 1
                srv.versions[key] += key == "replaced"  # while this answer is on its way
        if self.command == "HEAD":
            return self.respond(200, srv.source, ETag=tag)
        match = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers.get("Range", ""))
        if not match or "If-Match" not in self.headers:
            return self.respond(400)
        first, last = map(int, match.groups())
        with srv.lock:
            number = sum(k == key for k, *_ in srv.gets)
            tries = srv.gets.count((key, first, last))
            srv.gets.append((key, first, last))
        if self.headers["If-Match"] != tag:
            return self.respond(412)
        if key == "batch" and number == 0:  # hold it until another request is open
            srv.met = srv.second.wait(LIMIT)
        elif key == "batch":
            srv.second.set()
        cut = first == SPANS[1][0] and (key == "cut-always" or key == "cut-once" and tries == 0)
        self.close_connection = True
        try:
            self.send_span(key, number, first, last, tag, cut)
        except (BrokenPipeError, ConnectionResetError):
            if key == "cancel":
                srv.closed.set()

    def send_span(self, key, number, first, last, tag, cut):
        body = self.server.source[first:last + 1]
        self.send_response(206)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Content-Range", f"bytes {first}-{last}/{SIZE}")
        self.send_header("ETag", tag)
        self.send_header("Connection", "close")
        self.end_headers()
        if cut:
            self.wfile.write(body[:len(body) // 2])
        elif key == "cancel" and first != SPANS[0][0]:
            # A few bytes at a time: only the cancel ends this answer early.
            for at in range(0, len(body), 100):
                self.wfile.write(body[at:at + 100])
                if at == 1000:  # 0.2 s: the client is inside the body by now
                    self.server.slow.release()
                time.sleep(0.02)
        else:
            if key == "tail":
                with self.server.lock:
                    self.server.versions[key] = 1  # before the last byte
            self.wfile.write(body)
            if key == "cancel":  # press only while the two other answers are on their way
                self.server.open = all(self.server.slow.acquire(timeout=LIMIT) for _ in SPANS[1:])
                (self.server.root / "pressed").touch()

    do_HEAD = do_GET = do_PUT = do_DELETE = handle_object


def main(binary):
    source = b"".join(sha256(i.to_bytes(4, "big")).digest() for i in range(SIZE // 32 + 1))[:SIZE]
    with server(handler=Reader, cls=ThreadingHTTPServer) as srv, scratch() as root:
        srv.source, srv.gets, srv.root = source, [], Path(root)
        srv.versions, srv.heads = Counter(), Counter()
        srv.lock, srv.second, srv.closed, srv.met = Lock(), Event(), Event(), False
        srv.slow, srv.open = Semaphore(0), False
        (srv.root / "source.bin").write_bytes(source)
        began = time.monotonic()
        subprocess.run([binary, str(srv.server_port), root], check=True, timeout=60)
        seconds = time.monotonic() - began
        assert srv.open, "the other answers of the cancelled call were not on their way"
        assert srv.closed.wait(LIMIT), "no connection of the cancelled call was closed"

        gets = {}
        for key, first, last in srv.gets:
            gets.setdefault(key, []).append((first, last))
        once_more = sorted(SPANS + [SPANS[1]])
        assert sorted(gets["batch"]) == sorted(gets["exact"]) == SPANS, gets
        assert "limit" not in gets and sorted(gets["cut-once"]) == once_more, gets
        assert gets["cut-always"].count(SPANS[1]) == 3, gets
        assert set(gets["replaced"]) <= set(SPANS) and len(gets["replaced"]) <= 3, gets
        assert gets["tail"] == [TAIL, (TAIL[0] - 1, TAIL[0] + 998)], gets
        assert SPANS[0] in gets["cancel"] and len(gets["cancel"]) <= 3, gets
        assert srv.met, "two requests were never open at once"
        assert set(srv.heads.values()) == {1}, srv.heads
        # The slowest answer of the cancelled call would take 20 s.
        print(f"{len(srv.gets)} signed GETs of {len(srv.heads)} readers in {seconds:.1f} s")


if __name__ == "__main__":
    main(sys.argv[1])
