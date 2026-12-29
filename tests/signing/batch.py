"""Copies and batch deletes over loopback HTTP, where a 200 can hide a failure."""
from base64 import b64encode
from hashlib import md5, sha256
import subprocess
import sys
from urllib.parse import unquote
from xml.etree import ElementTree
from xml.sax.saxutils import escape

from loopback import Objects, server

SOURCE, TARGET = "/source-bucket/", "/example-bucket/"
ODD = "plain/a b+猫?versionId=1&x=%2F"
MANY = [f"many/<{i}>&\"'猫\r" for i in range(1000)]
# Every request of one run, in order: a copy by its key, a batch by its keys.
EXPECTED = [
    ("copy", ODD), ("copy", "wrong-tag"), ("copy", "late"), ("copy", "late"), ("copy", "lost"),
    ("batch", MANY), ("batch", ["free", "denied", "not-there"]), ("batch", ["named", "silent"]),
    ("batch", ["answer-lost", "second"]), ("batch", ["answer-lost", "second"]),
]


class Batch(Objects):
    def refuse(self, status, code):
        return self.respond(status, f"<Error><Code>{code}</Code></Error>".encode())

    def body(self):
        """The body of a request with a right signature, else None after the refusal."""
        count = self.headers.get("Content-Length", "")
        if not count.isdecimal() or int(count) > 8 << 20:
            return self.respond(413)
        data = self.rfile.read(int(count))
        if len(data) != int(count) or not self.valid(data):
            return self.refuse(403, "SignatureDoesNotMatch")
        return data

    def signed(self, name):
        listed = self.headers["Authorization"].split("SignedHeaders=")[1].split(",")[0]
        return name in listed.split(";")

    def first_time(self, what):
        self.server.seen.append(what)
        return self.server.seen.count(what) == 1

    def do_PUT(self):
        data = self.body()
        if data is None:
            return
        source = self.headers.get("x-amz-copy-source", "")
        if data or not self.path.startswith(TARGET) or not source.startswith(SOURCE) or not self.signed("x-amz-copy-source"):
            return self.refuse(400, "InvalidRequest")
        # A server cuts a version off at the first "?", so the key must not bring one.
        key = unquote(source.partition("?")[0][len(SOURCE):], errors="strict")
        self.server.events.append(("copy", key))
        db = self.server.objects
        bytes_ = db.get(SOURCE + key)
        if bytes_ is None:
            return self.refuse(404, "NoSuchKey")
        tag = f'"{sha256(bytes_).hexdigest()}"'
        want = self.headers.get("x-amz-copy-source-if-match")
        if want is not None and (want != tag or not self.signed("x-amz-copy-source-if-match")):
            return self.refuse(412, "PreconditionFailed")
        db[TARGET + unquote(self.path[len(TARGET):], errors="strict")] = bytes_
        if key == "lost":
            self.close_connection = True
            return
        if key == "late" and self.first_time(key):
            return self.refuse(200, "InternalError")
        self.respond(200, ("<CopyObjectResult><LastModified>2026-01-01T00:00:00.000Z</LastModified>"
                           f"<ETag>{escape(tag)}</ETag></CopyObjectResult>").encode())

    def do_POST(self):
        data = self.body()
        if data is None:
            return
        digest = b64encode(md5(data, usedforsecurity=False).digest()).decode()
        if self.path != "/example-bucket?delete=" or self.headers.get("content-md5") != digest or not self.signed("content-md5"):
            return self.refuse(400, "InvalidDigest")
        root = ElementTree.fromstring(data)
        assert root.tag == "Delete" and root.findtext("Quiet") == "false", data[:200]
        keys = [o.findtext("Key") for o in root.findall("Object")]
        assert len(root) == len(keys) + 1, "unexpected element"
        self.server.events.append(("batch", keys))
        xml = ""
        for key in keys:
            # A carriage return must be escaped, or XML turns it into a line feed.
            name = escape(key, {"\r": "&#13;"})
            if key == "denied":
                xml += f"<Error><Key>{name}</Key><Code>AccessDenied</Code><Message>no</Message></Error>"
                continue
            self.server.objects.pop(TARGET + key, None)
            if key != "silent":
                xml += f"<Deleted><Key>{name}</Key></Deleted>"
        if "answer-lost" in keys and self.first_time("answer-lost"):
            self.close_connection = True
            return
        self.respond(200, f"<DeleteResult>{xml}</DeleteResult>".encode(), Content_Type="application/xml")


def main(binary):
    with server(handler=Batch) as srv:
        srv.seen = []
        sources = {SOURCE + k: k.encode() + b"\0\xff" for k in (ODD, "wrong-tag", "late", "lost")}
        doomed = MANY + ["free", "denied", "named", "silent", "answer-lost", "second"]
        srv.objects = {**sources, TARGET + "stays": b"untouched", **{TARGET + k: b"x" for k in doomed}}
        subprocess.run([binary, str(srv.server_port)], check=True, timeout=60)

        assert srv.events == EXPECTED, [e if e[1] != MANY else ("batch", "MANY") for e in srv.events]
        copies = {TARGET + k: sources[SOURCE + k] for k in (ODD, "late", "lost")}
        want = {**sources, **copies, TARGET + "stays": b"untouched", TARGET + "denied": b"x"}
        assert srv.objects == want, sorted(set(srv.objects) ^ set(want))
        print(f"{len(srv.events)} signed requests, 4 copies and 4 batches checked")


if __name__ == "__main__":
    main(sys.argv[1])
