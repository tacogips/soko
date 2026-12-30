"""Local signed-wire fixture for the Soko client, with synthetic credentials only."""
from contextlib import contextmanager
from hashlib import sha256
import hmac
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, HTTPServer
import re
import subprocess
import sys
import tempfile
from threading import Thread
from urllib.parse import parse_qs, quote, unquote
from xml.sax.saxutils import escape

from check import authorization, output

REGION = "ap-northeast-1"
TOKEN = "opaque/+=="
CURSOR = "page+/=&"
# Exercise reserved characters and an already escaped slash on separate listings.
LIST_CURSORS = (CURSOR, "cursor-%2F-2")
BUCKET = "/example-bucket"


class Objects(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    tokens = {TOKEN}  # session tokens that it accepts

    def log_message(self, *_):
        pass

    def setup(self):
        super().setup()
        self.connection.settimeout(5)

    def respond(self, status, data=b"", **headers):
        self.send_response(status)
        if status != 204:
            self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "close")
        for key, value in headers.items():
            self.send_header(key.replace("_", "-"), value)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)

    def valid(self, body):
        auth = self.headers.get("Authorization", "")
        match = re.search(r"SignedHeaders=([a-z0-9;-]+),", auth)
        if not match:
            return False
        names = match[1].split(";")
        if names != sorted(set(names)) or not {"host", "x-amz-date", "x-amz-security-token"} <= set(names):
            return False
        if any(len(self.headers.get_all(k, [])) != 1 for k in names):
            return False
        signed = {k: " ".join(self.headers[k].split()) for k in names}
        digest = sha256(body).hexdigest()
        if (signed["host"] != f"127.0.0.1:{self.server.server_port}"
                or signed["x-amz-security-token"] not in self.tokens
                or self.headers.get("x-amz-content-sha256") != digest):
            return False
        expected = authorization(self.command, self.path, REGION, signed, digest)
        return hmac.compare_digest(expected, auth)

    def _handle_list(self, query):
        db = self.server.objects
        args = parse_qs(query, keep_blank_values=True)
        if (args.get("list-type") != ["2"] or any(len(v) != 1 for v in args.values())
                or "delimiter" in args):
            return self.respond(400)
        raw_limit = args.get("max-keys", ["1000"])[0]
        if not re.fullmatch(r"[0-9]+", raw_limit):
            return self.respond(400)
        significant = raw_limit.lstrip('0') or '0'
        limit = 1000 if len(significant) > 4 else min(int(significant), 1000)
        prefix = args.get("prefix", [""])[0]
        token = args.get("continuation-token")
        if token is not None:
            scope = self.server.cursors.get(token[0])
            if scope is None or scope[:3] != (BUCKET, prefix, limit):
                return self.respond(400)
            lower = scope[3]
        else:
            lower = args.get("start-after", [None])[0]
        keys = sorted((k for k in db if k.startswith(prefix)
                       and (lower is None or k.encode() > lower.encode())),
                      key=lambda k: k.encode())
        cap = min(limit, self.server.page_cap) if self.server.page_cap else limit
        page = keys[:cap]
        more = bool(page) and len(keys) > len(page)
        next_token = None
        if more:
            self.server.cursor_counter += 1
            next_token = next(self.server.tokens, f"cursor-%2F-{self.server.cursor_counter}")
            self.server.cursors[next_token] = (BUCKET, prefix, limit, page[-1])
        xml = ('<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">'
               f'<Name>{BUCKET[1:]}</Name><Prefix>{escape(prefix)}</Prefix>'
               f'<KeyCount>{len(page)}</KeyCount><MaxKeys>{limit}</MaxKeys>'
               f'<IsTruncated>{str(more).lower()}</IsTruncated>')
        if more:
            xml += f"<NextContinuationToken>{escape(next_token)}</NextContinuationToken>"
        for key in page:
            xml += (f"<Contents><Key>{escape(key)}</Key><Size>{len(db[key])}</Size>"
                    '<LastModified>2026-01-01T00:00:00Z</LastModified><ETag>"test"</ETag></Contents>')
        return self.respond(200, (xml + "</ListBucketResult>").encode(), Content_Type="application/xml")

    def handle_object(self):
        count = self.headers.get("Content-Length", "0")
        if not count.isdecimal() or int(count) > 8 << 20:
            return self.respond(413)
        data = self.rfile.read(int(count))
        if len(data) != int(count) or not self.valid(data):
            return self.respond(403, b"<Error><Code>SignatureDoesNotMatch</Code></Error>")
        path, _, query = self.path.partition("?")
        self.server.events.append((self.command, path, query))
        db = self.server.objects
        if path == BUCKET and self.command == "HEAD":
            return self.respond(200)
        if path == BUCKET and self.command == "GET":
            return self._handle_list(query)
        if not path.startswith(BUCKET + "/"):
            return self.respond(404)
        key = unquote(path[len(BUCKET)+1:], errors="strict")
        if self.command == "PUT":
            db[key] = data
            return self.respond(200, ETag='"test"')
        if self.command == "DELETE":
            db.pop(key, None)
            return self.respond(204)
        if key not in db:
            return self.respond(404, b"<Error><Code>NoSuchKey</Code></Error>")
        if "Range" in self.headers:
            match = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers["Range"])
            if not match or self.headers.get("If-Match") != '"test"':
                return self.respond(412)
            lo, hi = map(int, match.groups())
            if not 0 <= lo <= hi < len(db[key]):
                return self.respond(416)
            return self.respond(206, db[key][lo:hi+1], ETag='"test"',
                                Content_Range=f"bytes {lo}-{hi}/{len(db[key])}",
                                Last_Modified="Thu, 01 Jan 2026 00:00:00 GMT")
        return self.respond(200, db[key], ETag='"test"', Content_Type="application/octet-stream",
                            Last_Modified="Thu, 01 Jan 2026 00:00:00 GMT")

    do_PUT = do_HEAD = do_GET = do_DELETE = handle_object


@contextmanager
def server(page_cap=None, tokens=(), handler=Objects, cls=HTTPServer):
    with cls(("127.0.0.1", 0), handler) as srv:
        srv.objects = {}
        srv.events = []
        srv.cursors = {}
        srv.cursor_counter = 0
        srv.tokens = iter(tokens)
        srv.page_cap = page_cap
        worker = Thread(target=srv.serve_forever, args=(0.05,), daemon=True)
        worker.start()
        try:
            yield srv
        finally:
            srv.shutdown()
            worker.join()


def self_test():
    with server(page_cap=1, tokens=[CURSOR]) as srv:
        def request(method, path, body=b"", corrupt=False):
            con = HTTPConnection("127.0.0.1", srv.server_port, timeout=5)
            digest = sha256(body).hexdigest()
            headers = {"host": f"127.0.0.1:{srv.server_port}", "x-amz-date": "20151021T072800Z",
                       "x-amz-security-token": TOKEN, "x-amz-content-sha256": digest}
            headers["Authorization"] = authorization(method, path, REGION, headers, digest)
            try:
                con.request(method, path, body + (b"!" if corrupt else b""), headers)
                response = con.getresponse()
                return response.status, response.read()
            finally:
                con.close()

        key = BUCKET + "/%E6%9D%B1%20%26%2B"
        assert request("PUT", key, b"bad", True)[0] == 403 and not srv.objects
        assert request("HEAD", BUCKET)[0] == 200
        assert request("PUT", key, b"\0\xff")[0] == 200
        assert request("GET", key) == (200, b"\0\xff")
        assert request("HEAD", key) == (200, b"")
        assert request("PUT", BUCKET + "/a")[0] == 200
        listing = BUCKET + "?list-type=2"
        assert b"page+/=&amp;" in request("GET", listing)[1]
        assert "東 &amp;+".encode() in request("GET", listing + "&continuation-token=page%2B%2F%3D%26")[1]
        assert request("DELETE", key)[0] == 204
        assert request("GET", key)[0] == 404
        print("10 loopback fixture checks passed")


def scratch():
    return tempfile.TemporaryDirectory(dir=output())


def exercise(binary, storage=False):
    # Only the first cursor is injected; the second uses the default format,
    # and LIST_CURSORS below is the independent expectation for both.
    with server(page_cap=1, tokens=[CURSOR]) as srv:
        with scratch() as root:
            from pathlib import Path
            (Path(root) / "store").mkdir()
            subprocess.run([binary, str(srv.server_port)] + ([root] if storage else []), check=True, timeout=60)
        verbs = [method for method, path, _ in srv.events if path.startswith(BUCKET + "/")]
        bucket = [(method, parse_qs(query)) for method, path, query in srv.events if path == BUCKET]
        list_queries = [query for method, path, query in srv.events
                        if method == "GET" and path == BUCKET]
        initial = "list-type=2&max-keys=1000"
        expected = []
        for token in LIST_CURSORS[:1] if storage else LIST_CURSORS:
            expected.extend([initial, f"list-type=2&continuation-token={quote(token, safe='')}&max-keys=1000"])
        if list_queries != expected:
            raise AssertionError(f"unexpected LIST exchanges: {list_queries!r}, expected {expected!r}")
        if (verbs.count("PUT") < 2 or "HEAD" not in verbs or "GET" not in verbs
                or "DELETE" not in verbs or ("HEAD", {}) not in bucket
                or not any(m == "GET" and q.get("continuation-token") == [CURSOR] for m, q in bucket)):
            raise AssertionError("incomplete signed object, bucket or pagination coverage")
        print(f"{len(srv.events)} signed S3 loopback requests validated")


if __name__ == "__main__":
    self_test()
    if len(sys.argv) > 1:
        exercise(sys.argv[1], "--storage" in sys.argv[2:])
