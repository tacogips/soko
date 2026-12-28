"""Real files and lost answers over loopback HTTP: what the S3 client reports after a failed write."""
from collections import Counter
from hashlib import sha256
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile
from urllib.parse import unquote

from loopback import BUCKET, Objects, server

SIZE = 200_003
# Key: the method that suffers, what happens, and how often.
#   lost  the work is done, then the connection closes without an answer
#   cut   the work is done, then the answer ends inside its body
FAULTS = {
    "create-lost": ("PUT", "lost", 1),
    "create-cut": ("PUT", "cut", 1),
    "delete-lost": ("DELETE", "lost", 1),
    "file-lost": ("PUT", "lost", 1),
    "download-cut-once": ("GET", "cut", 1),
    "download-cut-always": ("GET", "cut", 99),
}
# Every request of one run, as (method, key): count. HEAD belongs to download_file.
EXPECTED = {
    ("PUT", "file"): 1, ("HEAD", "file"): 2, ("GET", "file"): 2,
    ("PUT", "create-lost"): 2, ("PUT", "create-cut"): 2, ("PUT", "create-exists"): 1,
    ("DELETE", "delete-lost"): 2, ("PUT", "file-lost"): 1,
    ("HEAD", "download-cut-once"): 1, ("GET", "download-cut-once"): 2,
    ("HEAD", "download-cut-always"): 1, ("GET", "download-cut-always"): 3,
}


class Writes(Objects):
    def respond(self, status, data=b"", **headers):
        """Send the answer, or lose it when this request has a fault left."""
        key = unquote(self.path[len(BUCKET) + 1:])
        method, fault, left = self.server.faults.get(key, ("", "", 0))
        if method != self.command or not left or status >= 300:
            return super().respond(status, data, **headers)
        self.server.faults[key] = (method, fault, left - 1)
        self.close_connection = True
        if fault == "lost":
            return
        body = data or b"0123456789"
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        for name, value in headers.items():
            self.send_header(name.replace("_", "-"), value)
        self.end_headers()
        self.wfile.write(data[:len(data) // 2])

    def handle_object(self):
        count = self.headers.get("Content-Length", "0")
        if not count.isdecimal() or int(count) > 8 << 20:
            return self.respond(413)
        data = self.rfile.read(int(count))
        if len(data) != int(count) or not self.valid(data) or not self.path.startswith(BUCKET + "/"):
            return self.respond(403, b"<Error><Code>SignatureDoesNotMatch</Code></Error>")
        key = unquote(self.path[len(BUCKET) + 1:])
        self.server.events.append((self.command, key))
        db = self.server.objects
        tag = f'"{sha256(db[key]).hexdigest()}"' if key in db else None
        if self.command == "PUT" and self.headers.get("If-None-Match") == "*" and tag:
            return self.respond(412)
        if "If-Match" in self.headers and self.headers["If-Match"] != tag:
            return self.respond(412)
        if self.command == "PUT":
            db[key] = data
            return self.respond(200, ETag=f'"{sha256(data).hexdigest()}"')
        if key not in db:
            return self.respond(404, b"<Error><Code>NoSuchKey</Code></Error>")
        if self.command == "DELETE":
            del db[key]
            return self.respond(204)
        if "Range" in self.headers:
            first, last = map(int, re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers["Range"]).groups())
            return self.respond(206, db[key][first:last + 1], ETag=tag,
                                Content_Range=f"bytes {first}-{last}/{len(db[key])}")
        return self.respond(200, db[key], ETag=tag)

    do_PUT = do_HEAD = do_GET = do_DELETE = handle_object


def closed_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def main(binary):
    source = bytes((i * 31 + 7) % 256 for i in range(SIZE))
    with server(handler=Writes) as srv, tempfile.TemporaryDirectory(dir=".raven") as root:
        srv.faults = dict(FAULTS)
        srv.objects = {"create-exists": b"old bytes", "delete-lost": b"doomed",
                       "download-cut-once": source, "download-cut-always": source}
        Path(root, "source.bin").write_bytes(source)
        Path(root, "out").mkdir()
        Path(root, "out/always.bin").write_bytes(b"old file")
        subprocess.run([binary, str(srv.server_port), str(closed_port()), root], check=True, timeout=60)

        assert Counter(srv.events) == EXPECTED, Counter(srv.events)
        want = {"file": source, "file-lost": source, "create-lost": b"ours", "create-cut": b"ours",
                "create-exists": b"old bytes", "download-cut-once": source, "download-cut-always": source}
        assert srv.objects == want, sorted(srv.objects)
        files = {p.name: p.read_bytes() for p in Path(root, "out").iterdir()}
        assert files == {"whole.bin": source, "range.bin": source[70_000:140_001],
                         "once.bin": source, "always.bin": b"old file"}, sorted(files)
        assert not list(Path(root, "scratch").iterdir())
        print(f"{len(srv.events)} signed requests, 11 write and transfer cases checked")


if __name__ == "__main__":
    main(sys.argv[1])
