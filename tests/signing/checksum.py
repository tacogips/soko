"""SHA-256 values that a server keeps with its objects, over loopback HTTP: stored, checked and refused."""
from base64 import b64encode
from collections import Counter
from hashlib import sha256
from http.server import ThreadingHTTPServer
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from threading import Lock
from urllib.parse import unquote

from loopback import BUCKET, Objects, server

SIZE = 20_000_003  # above the default limits, and three parts of 8 MiB
VALUE, KIND, MODE = "x-amz-checksum-sha256", "x-amz-checksum-type", "x-amz-checksum-mode"
WITH = {"large", "empty", "damaged", "file", "refused"}  # keys that are stored with a value


def text(data):
    return b64encode(sha256(data).digest()).decode()


class Vault(Objects):
    def handle_object(self):
        srv = self.server
        data = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        if not self.valid(data) or not self.path.startswith(BUCKET + "/"):
            return self.respond(403, b"<Error><Code>SignatureDoesNotMatch</Code></Error>")
        key = unquote(self.path[len(BUCKET) + 1:])
        names = self.headers["Authorization"].split("SignedHeaders=")[1].split(",")[0].split(";")
        sent = sorted(n.lower() for n in self.headers if "checksum" in n.lower())
        with srv.lock:
            srv.seen.append((self.command, key, *sent))
        if any(n not in names for n in sent):
            return self.respond(400, b"<Error><Code>Unsigned</Code></Error>")
        if self.command == "PUT":
            value = self.headers.get(VALUE)
            arrived = b"?" + data[1:] if key == "refused" else data
            if value is not None and value != text(arrived):
                return self.respond(400, b"<Error><Code>BadDigest</Code></Error>")
            extra = {} if value is None else {VALUE: value, KIND: "FULL_OBJECT"}
            if key == "damaged":  # the disk forgets one bit, and keeps the value
                data = data[:-1] + bytes([data[-1] ^ 1])
            srv.objects[key] = (data, extra)
            return self.respond(200, ETag='"kept"', **extra)
        body, extra = srv.objects[key]
        if self.headers.get(MODE) != "ENABLED":
            extra = {}
        if "Range" in self.headers:
            first, last = map(int, re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers["Range"]).groups())
            return self.respond(206, body[first:last + 1], ETag='"kept"', Content_Range=f"bytes {first}-{last}/{len(body)}")
        return self.respond(200, body, ETag='"kept"', **extra)

    do_PUT = do_HEAD = do_GET = handle_object


def main(binary):
    source = b"".join(sha256(i.to_bytes(4, "big")).digest() for i in range(SIZE // 32 + 1))[:SIZE]
    small = source[:1000]
    with server(handler=Vault, cls=ThreadingHTTPServer) as srv, tempfile.TemporaryDirectory(dir=".raven") as root:
        srv.lock, srv.seen = Lock(), []
        srv.objects = {"composite": (small, {VALUE: text(small) + "-3", KIND: "COMPOSITE"}),
                       "broken": (small, {VALUE: text(small)[:-1] + "!"})}
        Path(root, "source.bin").write_bytes(source)
        Path(root, "out").mkdir()
        subprocess.run([binary, str(srv.server_port), root], check=True, timeout=120)

        assert "refused" not in srv.objects
        assert srv.objects["file"] == srv.objects["large"] == (source, {VALUE: text(source), KIND: "FULL_OBJECT"})
        assert srv.objects["plain"] == (small, {})
        want = Counter()
        for key in ("large", "empty", "plain", "damaged", "file"):
            want["PUT", key, *([VALUE] if key in WITH else [])] += 1
        want["PUT", "refused", VALUE] += 2  # by each of the two calls, and never repeated
        for key in ("large", "file", "empty", "plain", "composite", "broken", "damaged"):
            want["GET", key, MODE] += 1
            want["HEAD", key, MODE] += 2
            # download_file sends one GET, the parallel one three for a large object. None after a broken value.
            if key != "broken":
                want["GET", key] += 4 if key in ("large", "file", "damaged") else 2
        assert Counter(srv.seen) == want, Counter(srv.seen) - want + (want - Counter(srv.seen))
        out = sorted(p.name for p in Path(root, "out").iterdir())
        good = ("composite", "empty", "file", "large", "plain")
        assert out == sorted(n for k in good for n in (k, k + ".parts")), out
        print(f"checksum ok: {len(srv.seen)} signed requests; stored, verified, damaged and refused objects")


if __name__ == "__main__":
    main(sys.argv[1])
