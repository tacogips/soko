"""Buckets over loopback HTTP, and presigned URLs used by a program that is not our client."""
from hashlib import sha256
import hmac
import subprocess
import sys
from urllib.error import HTTPError
from urllib.parse import quote, unquote
from urllib.request import ProxyHandler, Request, build_opener

from loopback import REGION, TOKEN, Objects, server

START = 1767225600  # the clock of the client: 20260101T000000Z
DATE = "20260101T000000Z"
KEY = "a b/猫?x=1&y#z"
OBJECT = ("example-bucket", KEY)
# Every request of the client, in order.
EXPECTED = [
    ("PUT", "/new-bucket"), ("PUT", "/lost-bucket"), ("PUT", "/lost-bucket"), ("PUT", "/foreign-bucket"),
    ("DELETE", "/filled-bucket"), ("DELETE", "/empty-bucket"), ("DELETE", "/missing-bucket"),
    ("DELETE", "/drop-lost"), ("DELETE", "/drop-lost"), ("GET", "/"), ("GET", "/"),
]


def query_signature(method, host, path, pairs):
    """The signature of a presigned request, from the AWS description of Signature Version 4.

    `pairs` are the decoded query parameters without the signature.
    """
    given = dict(pairs)
    encoded = sorted((quote(k, safe="-_.~"), quote(v, safe="-_.~")) for k, v in pairs)
    canonical = "\n".join([method, path, "&".join(f"{k}={v}" for k, v in encoded),
                           f"host:{host}", "", "host", "UNSIGNED-PAYLOAD"])
    day = given["X-Amz-Date"][:8]
    scope = f"{day}/{REGION}/s3/aws4_request"
    text = "\n".join(["AWS4-HMAC-SHA256", given["X-Amz-Date"], scope, sha256(canonical.encode()).hexdigest()])
    key = b"AWS4fixture-only"
    for part in scope.split("/"):
        key = hmac.digest(key, part.encode(), "sha256")
    return hmac.digest(key, text.encode(), "sha256").hex()


def pairs_of(seconds):
    return [("X-Amz-Algorithm", "AWS4-HMAC-SHA256"), ("X-Amz-Credential", f"EXAMPLE/20260101/{REGION}/s3/aws4_request"),
            ("X-Amz-Date", DATE), ("X-Amz-Expires", str(seconds)), ("X-Amz-SignedHeaders", "host"),
            ("X-Amz-Security-Token", TOKEN)]


class Buckets(Objects):
    def refuse(self, status, code):
        return self.respond(status, f"<Error><Code>{code}</Code></Error>".encode())

    def presigned(self, path, query):
        pairs = [tuple(map(unquote, p.split("=", 1))) for p in query.split("&")]
        given = dict(pairs)
        signature = given.pop("X-Amz-Signature", "")
        if len(given) != len(pairs) - 1 or "Authorization" in self.headers or len(self.headers.get_all("Host")) != 1:
            return False
        if list(given.items()) != pairs_of(given.get("X-Amz-Expires", "")) or given["X-Amz-Expires"] not in ("3600", "7200"):
            return False
        # The first second after the end is refused.
        if not START <= self.server.now <= START + int(given["X-Amz-Expires"]):
            return False
        want = query_signature(self.command, self.headers["Host"], path, list(given.items()))
        return hmac.compare_digest(want, signature)

    def handle_object(self):
        count = self.headers.get("Content-Length", "0")
        if not count.isdecimal() or int(count) > 1 << 20:
            return self.respond(413)
        data = self.rfile.read(int(count))
        path, _, query = self.path.partition("?")
        if query:
            allowed = self.presigned(path, query)
            self.server.events.append((self.command, "url", allowed))
            return self.use_object(path, data) if allowed else self.refuse(403, "AccessDenied")
        if not self.valid(data):
            return self.refuse(403, "SignatureDoesNotMatch")
        self.server.events.append((self.command, path))
        if data:
            return self.refuse(400, "InvalidRequest")
        return self.list() if path == "/" else self.use_bucket(path[1:])

    def use_object(self, path, data):
        bucket, _, key = path[1:].partition("/")
        name, db = (bucket, unquote(key, errors="strict")), self.server.objects
        if self.command == "PUT":
            db[name] = data
            return self.respond(200)
        if name not in db:
            return self.refuse(404, "NoSuchKey")
        if self.command == "DELETE":
            del db[name]
            return self.respond(204)
        return self.respond(200, db[name])

    def use_bucket(self, name):
        mine = self.server.buckets
        if self.command == "PUT":
            if name == "foreign-bucket":
                return self.refuse(409, "BucketAlreadyExists")
            if name in mine:
                return self.refuse(409, "BucketAlreadyOwnedByYou")
            mine.add(name)
            answer = 200
        elif self.command == "DELETE":
            if name not in mine:
                return self.refuse(404, "NoSuchBucket")
            if any(bucket == name for bucket, _ in self.server.objects):
                return self.refuse(409, "BucketNotEmpty")
            mine.remove(name)
            answer = 204
        else:
            return self.refuse(405, "MethodNotAllowed")
        if name in ("lost-bucket", "drop-lost"):  # the work is done, the answer is lost
            self.close_connection = True
            return None
        return self.respond(answer)

    def list(self):
        if self.command != "GET":
            return self.refuse(405, "MethodNotAllowed")
        items = "".join(f"<Bucket><Name>{name}</Name><CreationDate>2026-01-01T00:00:00.000Z</CreationDate></Bucket>"
                        for name in sorted(self.server.buckets))
        self.server.lists += 1
        token = "<ContinuationToken>more</ContinuationToken>" if self.server.lists == 2 else ""
        xml = f"<ListAllMyBucketsResult><Owner><ID>o</ID></Owner><Buckets>{items}</Buckets>{token}</ListAllMyBucketsResult>"
        return self.respond(200, xml.encode(), Content_Type="application/xml")

    do_PUT = do_HEAD = do_GET = do_DELETE = handle_object


def use(method, url, body=None):
    """One request by urllib, without a proxy."""
    try:
        with build_opener(ProxyHandler({})).open(Request(url, data=body, method=method), timeout=5) as answer:
            return answer.status, answer.read()
    except HTTPError as error:
        with error:
            error.read()
            return error.code, b""


def replaced(text, old, new):
    assert text.count(old) == 1, old
    return text.replace(old, new)


def use_urls(srv, urls):
    stored = b"any bytes\0\xff"
    srv.now = START
    assert use("PUT", urls["PUT"], stored) == (200, b"")
    assert srv.objects[OBJECT] == stored, sorted(srv.objects)
    assert use("GET", urls["GET"]) == (200, stored)
    assert use("HEAD", urls["HEAD"]) == (200, b"")
    # A URL is good for one method, one key and one time.
    assert use("DELETE", urls["GET"])[0] == 403
    assert use("GET", replaced(urls["GET"], "%23z?", "%23y?"))[0] == 403
    assert use("GET", replaced(urls["GET"], "X-Amz-Expires=3600", "X-Amz-Expires=7200"))[0] == 403
    srv.now = START + 3600
    assert use("GET", urls["GET"]) == (200, stored)
    srv.now += 1
    assert use("GET", urls["GET"])[0] == 403
    srv.now = START
    assert use("DELETE", urls["DELETE"]) == (204, b"")
    assert use("GET", urls["GET"])[0] == 404
    return [("PUT", True), ("GET", True), ("HEAD", True), ("DELETE", False), ("GET", False), ("GET", False),
            ("GET", True), ("GET", False), ("DELETE", True), ("GET", True)]


def far_url():
    """What the client must print for https://S3.Example.COM:443/Base. Nothing is sent there."""
    host, path = "s3.example.com", "/Base/example-bucket/" + quote(KEY, safe="-_.~/")
    pairs = pairs_of(604800)
    query = "&".join(f"{quote(k, safe='-_.~')}={quote(v, safe='-_.~')}" for k, v in pairs)
    return f"https://{host}{path}?{query}&X-Amz-Signature={query_signature('GET', host, path, pairs)}"


def main(binary):
    with server(handler=Buckets) as srv:
        srv.now, srv.lists = START, 0
        srv.buckets = {"example-bucket", "filled-bucket", "empty-bucket", "drop-lost"}
        srv.objects = {("filled-bucket", "stays"): b"x"}
        out = subprocess.run([binary, str(srv.server_port)], check=True, timeout=60, stdout=subprocess.PIPE, text=True).stdout
        assert srv.events == EXPECTED, srv.events
        assert srv.buckets == {"example-bucket", "filled-bucket", "new-bucket", "lost-bucket"}, srv.buckets

        lines = [line.split(" ") for line in out.splitlines()]
        assert [line[0] for line in lines] == ["PUT", "GET", "HEAD", "DELETE", "FAR"] and all(len(line) == 2 for line in lines)
        urls = dict(lines)
        assert urls["FAR"] == far_url(), (urls["FAR"], far_url())
        srv.events.clear()
        used = use_urls(srv, urls)
        assert srv.events == [(method, "url", good) for method, good in used], srv.events
        assert srv.objects == {("filled-bucket", "stays"): b"x"}, sorted(srv.objects)
        print(f"{len(EXPECTED)} signed bucket requests and {len(used)} uses of presigned URLs checked")


if __name__ == "__main__":
    main(sys.argv[1])
