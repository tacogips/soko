"""The cache directory over loopback HTTP: one program for each call, and one that is killed."""
from hashlib import sha256
from pathlib import Path
import subprocess
import sys
import tempfile

from loopback import BUCKET, TOKEN, Objects, server

SIZE = 1_000_003
KEY = "object"
OTHER_TOKEN = "opaque/other=="
LIMIT = 60  # seconds; generous, the machine may be busy
ENTRY, STAGE = "soko-cache-", ".soko-s3-stage-"


class Cached(Objects):
    tokens = {TOKEN, OTHER_TOKEN}

    def do_GET(self):
        srv = self.server
        if not self.valid(b"") or self.path != f"{BUCKET}/{KEY}":
            return self.respond(403, b"<Error><Code>SignatureDoesNotMatch</Code></Error>")
        match, wanted = self.headers.get("If-None-Match"), self.headers.get("Range")
        tag = f'"v{srv.version}"'
        body = srv.sources[srv.version]
        status, extra = 200, {}
        if match == tag:
            status, body = 304, b""
        elif wanted:
            assert wanted == "bytes=-1000", wanted
            extra["Content_Range"] = f"bytes {SIZE - 1000}-{SIZE - 1}/{SIZE}"
            status, body = 206, body[-1000:]
        srv.seen.append((status, match))
        self.close_connection = True
        self.send_response(status)
        if status != 304:
            self.send_header("Content-Length", str(len(body)))
        self.send_header("ETag", tag)
        for name, value in extra.items():
            self.send_header(name.replace("_", "-"), value)
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)


def names(root):
    found = sorted(p.name for p in root.iterdir())
    assert all(n.startswith((ENTRY, STAGE)) for n in found), found
    return [n for n in found if n.startswith(ENTRY)], [n for n in found if n.startswith(STAGE)]


def main(binary):
    first = b"".join(sha256(i.to_bytes(4, "big")).digest() for i in range(SIZE // 32 + 1))[:SIZE]
    with server(handler=Cached) as srv, tempfile.TemporaryDirectory(dir=".raven") as base:
        srv.sources, srv.version, srv.seen = {1: first, 2: first[::-1]}, 1, []
        root = Path(base) / "cache"

        def command(what, token=TOKEN, scope="one"):
            return [binary, str(srv.server_port), str(root), token, scope, what]

        def call(*args, **more):
            done = subprocess.run(command(*args, **more), check=True, timeout=LIMIT, capture_output=True, text=True)
            seen, srv.seen = srv.seen, []
            return done.stdout.split(), seen

        def got(body, hit):
            return ["None", str(hit).lower(), str(not hit).lower(), "None", str(len(body)), sha256(body).hexdigest()]

        assert call("get") == (got(first, False), [(200, None)])
        assert call("get") == (got(first, True), [(304, '"v1"')])
        assert call("get", token=OTHER_TOKEN) == (got(first, False), [(200, None)])
        assert call("get", scope="two") == (got(first, False), [(200, None)])
        assert call("range") == (got(first[-1000:], False), [(206, None)])
        assert call("range") == (got(first[-1000:], True), [(304, '"v1"')])
        entries, stages = names(root)
        assert len(entries) == 4 and not stages, (entries, stages)

        # Killed between the first byte of the new entry and its rename.
        srv.version = 2
        program = subprocess.Popen(command("hang"), stdout=subprocess.PIPE, text=True)
        try:
            line = program.stdout.readline()  # ends too if the program ends
            assert line == "staged\n" and program.poll() is None, line
        finally:
            program.kill()
            program.communicate(timeout=LIMIT)
        assert program.returncode == -9 and srv.seen == [(200, '"v1"')], srv.seen
        after, stages = names(root)
        assert after == entries and len(stages) == 1, (after, stages)
        srv.version, srv.seen = 1, []
        assert call("get") == (got(first, True), [(304, '"v1"')])  # the old entry is whole

        srv.version = 2
        assert call("get") == (got(srv.sources[2], False), [(200, '"v1"')])
        assert call("get") == (got(srv.sources[2], True), [(304, '"v2"')])

        for path in root.iterdir():
            text = path.name.encode() + path.read_bytes()
            for secret in ("fixture-only", TOKEN, OTHER_TOKEN, "EXAMPLE", "example-bucket", KEY, "127.0.0.1"):
                assert secret.encode() not in text, secret
        assert root.stat().st_mode & 0o777 == 0o700, oct(root.stat().st_mode)
        assert {p.stat().st_mode & 0o777 for p in root.iterdir()} == {0o600}

        # Without the server there are no bytes, although they are on the disk.
        srv.shutdown()
        srv.server_close()
        done = subprocess.run(command("get"), check=True, timeout=LIMIT, capture_output=True, text=True).stdout.split()
        assert done[:5] == ["Unavailable", "false", "false", "None", "0"], done
        cleared = subprocess.run(command("clear"), check=True, timeout=LIMIT, capture_output=True, text=True).stdout.split()
        assert cleared == ["5"] and not list(root.iterdir()), cleared
        print("cache ok: a hit only after a 304, the old entry after a kill, nothing without the server")


if __name__ == "__main__":
    main(sys.argv[1])
