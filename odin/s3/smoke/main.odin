// Coordinator smoke: drives the signed S3 client against tests/signing/loopback.py.
//
//   out="$(raven home --create)"
//   odin build odin/s3/smoke -out:"$out/s3/smoke"
//   python3 -B tests/signing/loopback.py "$out/s3/smoke"
//
// argv[1] is a decimal port 1-65535. Only http://127.0.0.1:<port> is used, with
// explicit loopback permission, path style bucket `example-bucket`, region
// `ap-northeast-1` and the fixture's synthetic credentials. Any mismatch exits
// nonzero. Nothing secret is printed.
package main

import "core:fmt"
import "core:os"
import s3 ".."
import "../../s3xml"

BUCKET :: "example-bucket"
JP_KEY :: "東 &+"
CURSOR :: "page+/=&"

fail :: proc(what: string) -> ! {
	fmt.eprintln("smoke failure:", what)
	os.exit(1)
}

check :: proc(ok: bool, what: string) {
	if !ok { fail(what) }
}

expect :: proc(e: s3.Error, what: string) {
	if e != .None { fmt.eprintln("smoke failure:", what, "->", s3.error_string(e)); os.exit(1) }
}

parse_port :: proc(s: string) -> (port: int, ok: bool) {
	if len(s) == 0 || len(s) > 5 || (len(s) > 1 && s[0] == '0') { return 0, false }
	for c in transmute([]u8)s {
		if c < '0' || c > '9' { return 0, false }
		port = port * 10 + int(c - '0')
	}
	return port, port >= 1 && port <= 65535
}

main :: proc() {
	if len(os.args) != 2 { fail("usage: smoke <port>") }
	port, pok := parse_port(os.args[1])
	check(pok, "port must be a decimal 1-65535")

	endpoint := fmt.aprintf("http://127.0.0.1:%d", port)
	defer delete(endpoint)

	cfg := s3.default_config()
	cfg.endpoint = endpoint
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.auth = .Signed
	cfg.allow_plain_http = true
	cfg.credentials = s3.Credentials{"EXAMPLE", "fixture-only", "opaque/+=="}

	c: s3.Client
	expect(s3.client_init(&c, cfg), "client_init")
	defer s3.client_destroy(&c)
	a := c.allocator

	// 1. HEAD bucket.
	expect(s3.head_bucket(&c, BUCKET), "head bucket")

	// 2. Two PUTs: Japanese escaped key with binary payload, then an empty body.
	payload := []u8{0x00, 0xff}
	p1, e1 := s3.put_object_bytes(&c, BUCKET, JP_KEY, payload)
	expect(e1, "put binary")
	check(p1.has_etag && p1.etag == "test" && p1.size == 2, "put binary etag or size")
	s3.put_result_destroy(&p1, a)
	p2, e2 := s3.put_object_bytes(&c, BUCKET, "a", nil)
	expect(e2, "put empty")
	check(p2.has_etag && p2.etag == "test" && p2.size == 0, "put empty etag or size")
	s3.put_result_destroy(&p2, a)

	// 3. HEAD the Japanese key: length 2, octet-stream, fixture timestamp.
	m, he := s3.head_object(&c, BUCKET, JP_KEY)
	expect(he, "head object")
	check(m.has_length && m.length == 2, "head length")
	check(s3.bukko_content_type(m) == "application/octet-stream", "head content type")
	check(m.has_modified && m.modified_unix == 1767225600, "head last-modified")
	check(m.has_etag && !m.etag_weak && m.etag == "test", "head etag")
	s3.object_meta_destroy(&m, a)

	// 4. GET both and compare bytes.
	g1, ge1 := s3.get_object_bytes(&c, BUCKET, JP_KEY)
	expect(ge1, "get binary")
	check(len(g1.data) == 2 && g1.data[0] == 0x00 && g1.data[1] == 0xff, "get binary bytes")
	s3.get_result_destroy(&g1, a)
	g2, ge2 := s3.get_object_bytes(&c, BUCKET, "a")
	expect(ge2, "get empty")
	check(len(g2.data) == 0, "get empty bytes")
	s3.get_result_destroy(&g2, a)

	// 5. Paged list: a then the Japanese key, with the opaque cursor on page two.
	pg1, le1 := s3.list_page(&c, BUCKET, s3.Page_Query{max_keys = u32(1000)})
	expect(le1, "list page 1")
	check(len(pg1.contents) == 1 && pg1.contents[0].key == "a" && pg1.contents[0].size == 0, "page 1 contents")
	check(pg1.is_truncated, "page 1 truncated")
	tok, has_tok := pg1.next_continuation_token.?
	check(has_tok && tok == CURSOR, "page 1 continuation token")
	pg2, le2 := s3.list_page(&c, BUCKET, s3.Page_Query{continuation_token = tok, max_keys = u32(1000)})
	s3xml.destroy_list_objects_v2(&pg1, a)
	expect(le2, "list page 2")
	check(len(pg2.contents) == 1 && pg2.contents[0].key == JP_KEY && pg2.contents[0].size == 2, "page 2 contents")
	check(!pg2.is_truncated, "page 2 final")
	s3xml.destroy_list_objects_v2(&pg2, a)

	all, ae := s3.list_all(&c, BUCKET)
	expect(ae, "list all")
	check(len(all.objects) == 2 && all.pages == 2, "list all shape")
	check(all.objects[0].key == "a" && all.objects[1].key == JP_KEY, "list all order")
	s3.listing_destroy(&all, a)

	// 6. DELETE the Japanese key, then it is missing.
	expect(s3.delete_object(&c, BUCKET, JP_KEY), "delete")
	f: s3.Failure
	defer s3.failure_destroy(&f)
	_, me := s3.get_object_bytes(&c, BUCKET, JP_KEY, {}, &f)
	check(me == .Not_Found_Object, "missing key maps to not found")
	check(f.status == 404 && f.code == "NoSuchKey", "missing key status and code")

	fmt.println("s3 smoke ok")
}
