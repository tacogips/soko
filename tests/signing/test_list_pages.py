import io
import sys
import unittest
import xml.etree.ElementTree as ET
from email.message import Message
from hashlib import sha256
from typing import NamedTuple, Optional
from types import SimpleNamespace
from urllib.parse import quote

from loopback import Objects, BUCKET, REGION, TOKEN, authorization


class ListPage(NamedTuple):
    keys: list
    next_token: Optional[str]
    is_truncated: Optional[str]
    key_count: Optional[str]
    max_keys: Optional[str]
    sizes: list


OVERSIZED_DECIMAL_DIGIT_LIMIT = 640  # smallest nonzero limit CPython accepts


class SignedListTests(unittest.TestCase):
    def setUp(self):
        self.server = SimpleNamespace(server_port=12345, objects={}, events=[], cursors={}, cursor_counter=0, tokens=iter(()), page_cap=None)

    def request(self, method, target, body=b''):
        h = Objects.__new__(Objects)
        h.server, h.command, h.path, h.rfile = self.server, method, target, io.BytesIO(body)
        digest = sha256(body).hexdigest()
        signed = {'host': '127.0.0.1:12345', 'x-amz-date': '20151021T072800Z',
                  'x-amz-security-token': TOKEN, 'x-amz-content-sha256': digest}
        h.headers = Message()
        for k, v in signed.items(): h.headers[k] = v
        h.headers['Authorization'] = authorization(method, target, REGION, signed, digest)
        h.headers['Content-Length'] = str(len(body))
        result = []
        h.respond = lambda status, data=b'', **kw: result.append((status, data))
        h.handle_object()
        return result[0]

    def page(self, query):
        status, data = self.request('GET', BUCKET + '?' + query)
        self.assertEqual(status, 200)
        xml = ET.fromstring(data)
        ns = {'s': 'http://s3.amazonaws.com/doc/2006-03-01/'}
        return ListPage(keys=[x.text for x in xml.findall('s:Contents/s:Key', ns)],
                        next_token=xml.findtext('s:NextContinuationToken', namespaces=ns),
                        is_truncated=xml.findtext('s:IsTruncated', namespaces=ns),
                        key_count=xml.findtext('s:KeyCount', namespaces=ns),
                        max_keys=xml.findtext('s:MaxKeys', namespaces=ns),
                        sizes=[int(x.text) for x in xml.findall('s:Contents/s:Size', ns)])

    def test_list_pages(self):
        self.server.objects.update({f'p/{i}': b'x' for i in reversed(range(8))})
        base = 'list-type=2&prefix=p%2F&max-keys=3'
        first = self.page(base)
        self.assertEqual(first.keys, [f'p/{i}' for i in range(3)])
        self.assertEqual((first.is_truncated, first.key_count, first.max_keys), ('true', '3', '3'))
        token = quote(first.next_token, safe='')
        second = self.page(base + '&continuation-token=' + token + '&start-after=p%2F9')
        self.assertEqual(second.keys, [f'p/{i}' for i in range(3, 6)])
        self.assertEqual((second.is_truncated, second.key_count), ('true', '3'))
        self.assertEqual(self.page(base + '&continuation-token=' + token).keys, second.keys)
        last = self.page(base + '&continuation-token=' + quote(second.next_token, safe=''))
        self.assertEqual(last.keys, ['p/6', 'p/7'])
        self.assertEqual((last.next_token, last.is_truncated, last.key_count), (None, 'false', '2'))
        self.assertEqual(self.page(base + '&start-after=p%2F2').keys, ['p/3', 'p/4', 'p/5'])
        for query in ('list-type=2&prefix=q%2F&max-keys=3&continuation-token=' + token,
                      'list-type=2&prefix=p%2F&max-keys=2&continuation-token=' + token,
                      base + '&continuation-token=unknown', base + '&max-keys=3', base + '&delimiter=%2F',
                      'list-type=2&max-keys=-1'):
            self.assertEqual(self.request('GET', BUCKET + '?' + query)[0], 400)

    def test_page_boundaries(self):
        self.server.objects.update({f'p/{i}': b'x' for i in range(4)})
        base = 'list-type=2&prefix=p%2F&max-keys=2'
        first = self.page(base)
        self.assertEqual(first.keys, ['p/0', 'p/1'])
        self.assertEqual(self.page(base + '&continuation-token=' + quote(first.next_token, safe='')),
                         ListPage(keys=['p/2', 'p/3'], next_token=None, is_truncated='false',
                                  key_count='2', max_keys='2', sizes=[1, 1]))
        self.assertEqual(self.page(base + '&start-after=p%2F1a').keys, ['p/2', 'p/3'])
        self.assertEqual(self.page(base + '&start-after=p%2F9'),
                         ListPage(keys=[], next_token=None, is_truncated='false', key_count='0', max_keys='2', sizes=[]))
        self.assertEqual(self.page('list-type=2&prefix=missing&max-keys=1'),
                         ListPage(keys=[], next_token=None, is_truncated='false', key_count='0', max_keys='1', sizes=[]))
        self.assertEqual(self.page('list-type=2&prefix=p%2F&max-keys=0'),
                         ListPage(keys=[], next_token=None, is_truncated='false', key_count='0', max_keys='0', sizes=[]))
        self.assertEqual(self.page('list-type=2&prefix=p%2F&max-keys=1').keys, ['p/0'])
        self.assertEqual(self.request('GET', BUCKET + '?' + base + '&continuation-token=')[0], 400)
        self.server.cursors.clear()
        self.assertEqual(self.request('GET', BUCKET + '?' + base + '&continuation-token=' + quote(first.next_token, safe=''))[0], 400)

    def test_oversized_decimal_limit(self):
        original = sys.get_int_max_str_digits()
        self.addCleanup(sys.set_int_max_str_digits, original)
        sys.set_int_max_str_digits(OVERSIZED_DECIMAL_DIGIT_LIMIT)
        oversized = OVERSIZED_DECIMAL_DIGIT_LIMIT + 1
        self.assertEqual(self.page('list-type=2&max-keys=' + '9' * oversized).max_keys, '1000')
        self.assertEqual(self.page('list-type=2&max-keys=' + '0' * oversized + '2').max_keys, '2')

    def test_interleaved_cursor_scopes(self):
        self.server.objects.update({f'{prefix}/{i}': b'x' for prefix in ('p', 'q') for i in range(4)})
        p = 'list-type=2&prefix=p%2F&max-keys=2'
        q = 'list-type=2&prefix=q%2F&max-keys=2'
        p_token = self.page(p).next_token
        q_token = self.page(q).next_token
        p_resume = '&continuation-token=' + quote(p_token, safe='')
        q_resume = '&continuation-token=' + quote(q_token, safe='')
        self.assertEqual(self.request('GET', BUCKET + '?' + q + p_resume)[0], 400)
        self.assertEqual(self.page(p + p_resume + '&start-after=p%2F9').keys, ['p/2', 'p/3'])
        self.assertEqual(self.page(q + q_resume).keys, ['q/2', 'q/3'])
        self.assertEqual(self.page(p + p_resume).keys, ['p/2', 'p/3'])
        self.setUp()
        self.assertEqual(self.request('GET', BUCKET + '?' + p + p_resume)[0], 400)

    def test_encoded_key_lifecycle(self):
        rows = [('p/a%2Fb', 'p/a%252Fb', b'P'), ('p/a/b', 'p/a/b', b'SS'),
                ('p/東 +&%?#', 'p/%E6%9D%B1%20%2B%26%25%3F%23', b'UUU')]
        for key, target, data in reversed(rows):
            self.assertEqual(self.request('PUT', BUCKET + '/' + target, data)[0], 200)
        self.assertEqual(self.server.objects, {k: v for k, _, v in rows})
        query = 'list-type=2&prefix=p%2F&max-keys=3'
        self.assertEqual(self.page(query),
                         ListPage(keys=[r[0] for r in rows], next_token=None, is_truncated='false',
                                  key_count='3', max_keys='3', sizes=[1, 2, 3]))
        for _, target, data in rows: self.assertEqual(self.request('GET', BUCKET + '/' + target), (200, data))
        self.assertEqual(self.request('DELETE', BUCKET + '/' + rows[0][1])[0], 204)
        status, missing = self.request('GET', BUCKET + '/' + rows[0][1])
        self.assertEqual(status, 404)
        self.assertEqual(ET.fromstring(missing).findtext('Code'), 'NoSuchKey')
        self.assertEqual(self.server.objects, {k: v for k, _, v in rows[1:]})
        for _, target, data in rows[1:]: self.assertEqual(self.request('GET', BUCKET + '/' + target), (200, data))
        self.assertEqual(self.page(query),
                         ListPage(keys=[r[0] for r in rows[1:]], next_token=None, is_truncated='false',
                                  key_count='2', max_keys='3', sizes=[2, 3]))
        for _, target, _ in rows[1:]: self.assertEqual(self.request('DELETE', BUCKET + '/' + target)[0], 204)
        self.assertEqual(self.page(query),
                         ListPage(keys=[], next_token=None, is_truncated='false', key_count='0', max_keys='3', sizes=[]))
        self.assertEqual(self.server.objects, {})
        expected = [('PUT', BUCKET + '/' + r[1], '') for r in reversed(rows)]
        expected += [('GET', BUCKET, query)]
        expected += [('GET', BUCKET + '/' + r[1], '') for r in rows]
        expected += [('DELETE', BUCKET + '/' + rows[0][1], ''), ('GET', BUCKET + '/' + rows[0][1], '')]
        expected += [('GET', BUCKET + '/' + r[1], '') for r in rows[1:]]
        expected += [('GET', BUCKET, query)]
        expected += [('DELETE', BUCKET + '/' + r[1], '') for r in rows[1:]]
        expected += [('GET', BUCKET, query)]
        self.assertEqual(self.server.events, expected)

if __name__ == '__main__': unittest.main()
