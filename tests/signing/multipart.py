"""Loopback-only, signed multipart protocol oracle with synthetic object bytes."""
from hashlib import sha256
from http.server import ThreadingHTTPServer
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory
from threading import Thread, Lock, Barrier
from xml.etree import ElementTree as ET
from urllib.parse import quote
from xml.sax.saxutils import escape
import sys

from loopback import Objects, BUCKET

PART = 5 << 20
BODY = bytes(range(256)) * (PART // 128) + b'\x00end\xff'
UPLOAD_ID = 'opaque/+&=?'
QUERY = 'uploadId=' + quote(UPLOAD_ID, safe='')
KEY = '試験 +.bin'
OBJECT = BUCKET + '/' + quote(KEY, safe='')
ONLY = ('only', 'exists', 'own', 'quiet', 'old-server', 'bytes-exists')  # create-only uploads
OLD = b'made by somebody else'
ETAGS = {i: f'"part&{i}"' for i in (1, 2, 3)}


class Multipart(Objects):
    def handle_upload(self):
        try:
            n = int(self.headers.get('Content-Length', '0'))
            assert 0 <= n <= PART
            raw = self.rfile.read(n)
            assert len(raw) == n and self.valid(raw), 'signature or request body'
            path, _, query = self.path.partition('?')
            assert path == OBJECT, path
            self.check_condition(query)
            with self.server.guard:
                status, data, headers = self.process(query, raw)
            # Withhold both responses until two signed parts have arrived.
            if self.server.first_pair and self.command == 'PUT' and query.startswith(('partNumber=1&', 'partNumber=2&')):
                self.server.first_pair.wait(timeout=8)
            if self.server.mode == 'quiet' and self.command == 'POST' and query == QUERY:
                self.close_connection = True  # the object is made, and nobody hears of it
                return
            if self.command == 'DELETE' and self.server.mode == 'lost-abort':
                # The server received the signed cleanup, but its reply ends early.
                self.send_response(200)
                self.send_header('Content-Length', '40')
                self.send_header('Connection', 'close')
                self.end_headers()
                self.wfile.write(b'partial')
                self.close_connection = True
                return
            self.respond(status, data, **headers)
        except Exception as error:
            self.server.failures.append(repr(error))
            self.respond(400)

    def check_condition(self, query):
        """The condition is on the completing request alone, once, and covered by the signature."""
        sent = self.headers.get_all('If-None-Match', [])
        names = self.headers['Authorization'].split('SignedHeaders=')[1].split(',')[0].split(';')
        wanted = self.server.mode in ONLY and self.command == 'POST' and query == QUERY
        assert sent == (['*'] if wanted else []), (self.command, query, sent)
        assert ('if-none-match' in names) == wanted, names

    def complete_only(self):
        """A server that honours the condition, except the old one."""
        srv = self.server
        document = lambda code: f'<Error><Code>{code}</Code><Message>m</Message></Error>'.encode()
        if srv.mode == 'old-server':
            return 501, document('NotImplemented'), {}
        if srv.object is not None:
            return 412, document('PreconditionFailed'), {}
        assert srv.open
        srv.object, srv.open = BODY, False
        if srv.mode == 'own':
            return 500, document('InternalError'), {}
        return None

    def process(self, query, raw):
        events = self.server.events
        if not events:
            assert self.command == 'POST' and query == 'uploads=' and not raw
            events.append('create')
            return 200, (f'<InitiateMultipartUploadResult><Bucket>{BUCKET[1:]}</Bucket>'
                         f'<Key>{KEY}</Key><UploadId>{escape(UPLOAD_ID)}</UploadId>'
                         '</InitiateMultipartUploadResult>').encode(), {}
        if self.command == 'PUT':
            part = int(query.split('&')[0].split('=')[1])
            assert part in ETAGS and part not in events
            assert query == f'partNumber={part}&{QUERY}'
            assert raw == BODY[(part-1)*PART:part*PART]
            events.append(part)
            if self.server.mode == 'bad-tag' and part == 3:
                # http.server encodes this as one Latin-1 octet, invalid in XML UTF-8.
                return 200, b'', {'ETag': '"badÿ"'}
            return 200, b'', {'ETag': ETAGS[part]}
        assert query == QUERY
        if self.command == 'DELETE':
            assert not raw and self.server.reject
            if self.server.mode in ONLY and not self.server.open:
                events.append('no upload')
                return 404, b'<Error><Code>NoSuchUpload</Code></Error>', {}
            if self.server.mode == 'bad-tag':
                assert sorted(events[1:]) == [1, 2, 3]
            else:
                assert events[-1] == 'complete'
            events.append('abort')
            return 204, b'', {}
        assert self.command == 'POST' and sorted(events[1:4]) == [1, 2, 3]
        assert events[4:] == (['complete'] if self.server.mode == 'own' and events[4:] else [])
        xml = ET.fromstring(raw)
        assert xml.tag.split('}')[-1] == 'CompleteMultipartUpload'
        actual = [(int(p.findtext('{*}PartNumber')), p.findtext('{*}ETag')) for p in xml]
        assert actual == list(ETAGS.items())
        events.append('complete')
        if self.server.mode in ONLY:
            refused = self.complete_only()
            if refused:
                return refused
        elif self.server.reject:
            return 200, b'<Error><Code>InvalidPart</Code><Message>rejected</Message></Error>', {}
        return 200, (f'<CompleteMultipartUploadResult><Bucket>{BUCKET[1:]}</Bucket>'
                     f'<Key>{KEY}</Key><ETag>"final"</ETag></CompleteMultipartUploadResult>').encode(), {}

    do_POST = do_PUT = do_DELETE = handle_upload


def exercise(binary, mode, source):
    with ThreadingHTTPServer(('127.0.0.1', 0), Multipart) as server:
        server.guard = Lock()
        # The unknown-length reader reuses one buffer. Files and bytes use two workers.
        server.first_pair = None if mode == 'reader' else Barrier(2)
        server.events, server.failures = [], []
        server.mode = mode
        server.reject = mode in ('reject', 'bytes-reject', 'bad-tag', 'lost-abort') or mode in ONLY and mode != 'only'
        server.object, server.open = OLD if mode in ('exists', 'bytes-exists') else None, True
        thread = Thread(target=server.serve_forever, args=(0.05,))
        thread.start()
        try:
            proc = run([binary, str(server.server_port), mode, source, sha256(BODY).hexdigest()], timeout=45)
        finally:
            server.shutdown()
            thread.join()
        assert not server.failures, server.failures
        proc.check_returncode()
        assert server.events[0] == 'create' and sorted(server.events[1:4]) == [1, 2, 3]
        expected = [] if mode == 'bad-tag' else ['complete']
        if mode == 'own':
            expected.append('complete')
        if server.reject:
            expected.append('no upload' if mode in ('own', 'quiet') else 'abort')
        if mode in ONLY:
            assert server.object == {'exists': OLD, 'bytes-exists': OLD, 'old-server': None}.get(mode, BODY)
        assert server.events[4:] == expected
        if mode == 'reader':
            assert server.events[1:4] == [1, 2, 3]
        assert source.read_bytes() == BODY
        print(mode, server.events)


if __name__ == '__main__':
    with TemporaryDirectory(dir='.raven') as tmp:
        source = Path(tmp) / 'sample.bin'
        source.write_bytes(BODY)
        for mode in ('file', 'reader', 'reject', 'bad-tag', 'lost-abort', 'bytes', 'bytes-reject') + ONLY:
            exercise(sys.argv[1], mode, source)
