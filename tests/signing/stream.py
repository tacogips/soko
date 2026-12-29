"""Streamed downloads over loopback HTTP: an object above the memory cap, cuts, and callers that stop."""
from hashlib import sha256
from http.server import ThreadingHTTPServer
import re
import subprocess
import sys
from threading import Event, Lock
from urllib.parse import unquote

from loopback import BUCKET, Objects, server

SIZE = (20 << 20) + 3  # the default cap for answers in memory is 16 MiB
HALF = SIZE // 2
LIMIT = 10  # seconds that the server waits to see a connection close


class Streams(Objects):
    def do_GET(self):
        srv = self.server
        if not self.valid(b"") or not self.path.startswith(BUCKET + "/"):
            return self.respond(403, b"<Error><Code>SignatureDoesNotMatch</Code></Error>")
        key = unquote(self.path[len(BUCKET) + 1:])
        wanted, match = self.headers.get("Range"), self.headers.get("If-Match")
        with srv.lock:
            number = sum(k == key for k, *_ in srv.gets)
            srv.gets.append((key, wanted, match))
        tag = '"new"' if key == "replaced" and number else '"old"'
        if match not in (None, tag):
            return self.respond(412, b"<Error><Code>PreconditionFailed</Code></Error>")
        first = int(re.fullmatch(r"bytes=(\d+)-", wanted)[1]) if wanted else 0
        self.close_connection = True
        try:
            self.send(key, number, tag, first, bool(wanted))
        except (BrokenPipeError, ConnectionResetError):
            if key == "stop":
                srv.closed.set()

    def send(self, key, number, tag, first, partial):
        data = memoryview(self.server.source)[first:]
        self.send_response(206 if partial else 200)
        self.send_header("ETag", tag)
        self.send_header("Connection", "close")
        if partial:
            self.send_header("Content-Range", f"bytes {first}-{SIZE - 1}/{SIZE}")
        if key in ("chunked", "over"):
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            for at in range(0, len(data), 100_003):
                piece = data[at:at + 100_003]
                self.wfile.write(b"%x\r\n" % len(piece))
                self.wfile.write(piece)
                self.wfile.write(b"\r\n")
            return self.wfile.write(b"0\r\n\r\n")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if key == "early" and number == 0:
            return
        if key in ("cut", "replaced") and number == 0:
            data = data[:HALF]
        self.wfile.write(data)

    do_HEAD = do_PUT = do_DELETE = lambda self: self.respond(405)


def main(binary):
    source = b"".join(sha256(i.to_bytes(4, "big")).digest() for i in range(SIZE // 32 + 1))[:SIZE]
    with server(handler=Streams, cls=ThreadingHTTPServer) as srv:
        srv.source, srv.gets, srv.lock, srv.closed = source, [], Lock(), Event()
        subprocess.run([binary, str(srv.server_port), sha256(source).hexdigest()], check=True, timeout=120)
        assert srv.closed.wait(LIMIT), "the connection of a stopped call stayed open"
        # A cut answer arrives whole up to the cut, so the second call begins there.
        rest = f"bytes={HALF}-"
        assert srv.gets == [
            ("whole", None, None), ("chunked", None, None), ("over", None, None),
            ("cut", None, None), ("cut", rest, '"old"'),
            ("replaced", None, None), ("replaced", rest, '"old"'),
            ("early", None, None), ("early", None, None), ("stop", None, None), ("slow", None, None),
        ], srv.gets
        print(f"{len(srv.gets)} signed GETs in 10 streamed calls")


if __name__ == "__main__":
    main(sys.argv[1])
