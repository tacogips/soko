package s3

import "core:testing"
import "../sigv4"

// Pure-core tests: endpoint, addressing, metadata, status, ranges, pagination
// and the transition machine. No network, files or clock.

@(private = "file")
target_of :: proc(
	url: string,
	style: Addressing,
	bucket: string,
	key: Maybe(string),
	q: Maybe(Page_Query) = nil,
) -> (host, path, uri: string, err: Error) {
	p, pe := parse_endpoint(url)
	if pe != .None { return "", "", "", pe }
	t, te := build_target(p, style, bucket, key, q, context.temp_allocator)
	if te != .None { return "", "", "", te }
	return t.host, t.path, t.uri, .None
}

@(test)
test_endpoint_rejections :: proc(t: ^testing.T) {
	bad := []string{
		"", "store.test", "ftp://store.test", "https://", "https://u@store.test", "https://u:p@store.test",
		"https://store.test?", "https://store.test/a?x=1", "https://store.test/a#f", "https://store.test:0",
		"https://store.test:65536", "https://store.test:", "https://store.test:8a", "https://[::1",
		"https://[::1]x", "https://[::g]", "https://[1:2:3]", "https://127.1", "https://127.0.0.256",
		"https://01.2.3.4", "https://1.2.3", "https://0x7f.0.0.1", "https://a b.test", "https://store.test/a b",
		"https://store.test/a\\b", "https://store.test/%", "https://store.test/%A", "https://store.test/%GG",
		"https://-a.test", "https://a-.test", "https://a..test", "https://store.test.", "https://[::1]:",
		"https://[::ffff:1.2.3.4.5]", "https://[:::1]", "https://[1::2::3]",
	}
	for u in bad {
		_, e := parse_endpoint(u)
		testing.expectf(t, e == .Invalid_Endpoint, "%q must be rejected, got %v", u, e)
	}
	good := []string{
		"https://store.test", "http://127.0.0.1:9000", "https://[::1]:8443/api", "HTTPS://Store.Test/", "https://a.b-c.test:65535/x%2Fy",
	}
	for u in good {
		_, e := parse_endpoint(u)
		testing.expectf(t, e == .None, "%q must be accepted, got %v", u, e)
	}
}

@(test)
test_round2_endpoint_ports_and_mapped_ipv6 :: proc(t: ^testing.T) {
	// Every embedded dotted IPv4 tail is refused, as in ../http/uri.odin.
	for url in ([]string{"https://[::ffff:127.0.0.1]", "https://[::ffff:1.2.3.4]:443", "http://[::1.2.3.4]", "http://[64:ff9b::1.2.3.4]"}) {
		_, e := parse_endpoint(url)
		testing.expectf(t, e == .Invalid_Endpoint, "%q -> %v", url, e)
	}
	// The hex spelling of the same address still parses and is not loopback.
	p, e := parse_endpoint("https://[::ffff:7f00:1]")
	testing.expect_value(t, e, Error.None)
	testing.expect(t, !p.loopback)
	// Leading-zero and zero ports are refused.
	for url in ([]string{"https://store.test:0443", "https://store.test:00", "https://store.test:0", "http://127.0.0.1:080"}) {
		_, e2 := parse_endpoint(url)
		testing.expectf(t, e2 == .Invalid_Endpoint, "%q -> %v", url, e2)
	}
	p, e = parse_endpoint("https://store.test:443")
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, p.port, u16(443))
}

@(test)
test_round2_guards :: proc(t: ^testing.T) {
	// A negative entry bound must not wrap into an unbounded one.
	w: Walk
	testing.expect_value(t, walk_init(&w, Walk_Limits{max_pages = 1, max_entries = -1, max_decoded = 1, max_tokens = 1, per_response = 1}, nil, context.allocator), Error.Invalid_Input)
	testing.expect_value(t, walk_init(&w, Walk_Limits{max_pages = 0}, nil, context.allocator), Error.Invalid_Input)
	// The received-count arithmetic cannot wrap at the top of the u64 range.
	testing.expect_value(t, validate_received(Chunk_Expectation{first = 0, last = max(u64)}, 0), Error.Invalid_Input)
	testing.expect_value(t, validate_received(Chunk_Expectation{first = 2, last = 4}, 3), Error.None)
	testing.expect_value(t, validate_received(Chunk_Expectation{first = 2, last = 4}, 2), Error.Invalid_Response)
	// Destination paths are checked without I/O.
	for d in ([]string{"", "/", "dir/", "a/.", ".", "..", "a/..", "x\x00y"}) {
		testing.expectf(t, !valid_dest(d), "%q accepted", d)
	}
	for d in ([]string{"out", "./out", "/tmp/a/out", "a/b.bin"}) {
		testing.expectf(t, valid_dest(d), "%q rejected", d)
	}
}

@(test)
test_trust_policy :: proc(t: ^testing.T) {
	cases := []struct{ url: string, allow: bool, ok: bool }{
		{"https://store.test", false, true},
		{"http://127.0.0.1:1", true, true},
		{"http://127.9.9.9", true, true},
		{"http://[::1]:1", true, true},
		{"http://127.0.0.1:1", false, false},
		{"http://localhost:1", true, false},
		{"http://10.0.0.1", true, false},
		{"http://[::ffff:127.0.0.1]", true, false},
		{"http://[::2]", true, false},
		{"http://store.test", true, false},
	}
	for c in cases {
		p, pe := parse_endpoint(c.url)
		if pe != .None {
			// localhost is a valid DNS name; others parse. Parse failure is itself a rejection.
			testing.expect(t, !c.ok)
			continue
		}
		e := check_trust(p, c.allow)
		testing.expectf(t, (e == .None) == c.ok, "%q allow=%v got %v", c.url, c.allow, e)
	}
}

@(test)
test_addressing_vectors :: proc(t: ^testing.T) {
	h, p, u, e := target_of("https://store.test:9443/api///", .Path_Style, "abc", nil)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, h, "store.test:9443")
	testing.expect_value(t, p, "/api/abc")
	testing.expect_value(t, u, "https://store.test:9443/api/abc")

	h, p, u, e = target_of("https://store.test:9443/api///", .Virtual_Host, "abc", nil)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, h, "abc.store.test:9443")
	testing.expect_value(t, p, "/api")

	h, p, _, e = target_of("https://store.test", .Virtual_Host, "abc", nil)
	testing.expect_value(t, p, "/")
	testing.expect_value(t, h, "abc.store.test")

	_, p, u, e = target_of("https://store.test:9443/api///", .Path_Style, "abc", "/a//../東 &+%2F")
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, p, "/api/abc//a//../%E6%9D%B1%20%26%2B%252F")

	h, p, _, e = target_of("https://[::1]:8443", .Path_Style, "abc", "k")
	testing.expect_value(t, h, "[::1]:8443")
	testing.expect_value(t, p, "/abc/k")

	// Existing base escapes stay intact.
	_, p, _, _ = target_of("https://store.test/a%2fb/", .Path_Style, "abc", "k")
	testing.expect_value(t, p, "/a%2fb/abc/k")

	// Virtual style needs a DNS endpoint.
	_, _, _, e = target_of("https://127.0.0.1", .Virtual_Host, "abc", nil)
	testing.expect_value(t, e, Error.Invalid_Endpoint)
	_, _, _, e = target_of("https://[::1]", .Virtual_Host, "abc", nil)
	testing.expect_value(t, e, Error.Invalid_Endpoint)

	// Dotted bucket still addresses by host.
	h, _, _, e = target_of("https://store.test", .Virtual_Host, "a.b.c", nil)
	testing.expect_value(t, h, "a.b.c.store.test")
}

@(test)
test_name_boundaries :: proc(t: ^testing.T) {
	mk :: proc(n: int, c: u8) -> string {
		b := make([]u8, n, context.temp_allocator)
		for i in 0 ..< n { b[i] = c }
		return string(b)
	}
	testing.expect(t, !valid_bucket(mk(2, 'a')))
	testing.expect(t, valid_bucket(mk(3, 'a')))
	testing.expect(t, valid_bucket(mk(63, 'a')))
	testing.expect(t, !valid_bucket(mk(64, 'a')))
	for b in ([]string{"Abc", "ab_", "-ab", "ab-", ".ab", "ab.", "a..b", "a.-b", "a-.b", "1.2.3.4", "ab c"}) {
		testing.expectf(t, !valid_bucket(b), "bucket %q", b)
	}
	testing.expect(t, valid_bucket("a.b-c"))
	testing.expect(t, !valid_key(""))
	testing.expect(t, valid_key(mk(1, 'k')))
	testing.expect(t, valid_key(mk(1024, 'k')))
	testing.expect(t, !valid_key(mk(1025, 'k')))
	testing.expect(t, valid_key("a\tb\nc\rd"))
	testing.expect(t, !valid_key("a\x00b"))
	testing.expect(t, !valid_key("a\x01b"))
	testing.expect(t, !valid_key("a\xffb"))
	testing.expect(t, !valid_key("a\xed\xa0\x80b")) // surrogate
	testing.expect(t, !valid_key("a\xef\xbf\xbeb")) // U+FFFE is not an XML char
	testing.expect(t, valid_key("東 &+"))
}

@(test)
test_query_bytes :: proc(t: ^testing.T) {
	_, _, u, e := target_of("http://127.0.0.1:9", .Path_Style, "abc", nil, Page_Query{})
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, u, "http://127.0.0.1:9/abc?list-type=2")

	q := Page_Query{
		prefix = "documents/h/", delimiter = "/", continuation_token = "page+/=&", start_after = "a b", max_keys = u32(1000),
	}
	_, _, u, _ = target_of("http://127.0.0.1:9", .Path_Style, "abc", nil, q)
	want := "http://127.0.0.1:9/abc?list-type=2&prefix=documents%2Fh%2F&delimiter=%2F&continuation-token=page%2B%2F%3D%26&start-after=a%20b&max-keys=1000"
	testing.expect_value(t, u, want)

	// Present-empty differs from absent.
	_, _, u, _ = target_of("http://127.0.0.1:9", .Path_Style, "abc", nil, Page_Query{prefix = ""})
	testing.expect_value(t, u, "http://127.0.0.1:9/abc?list-type=2&prefix=")
}

// ---------------------------------------------------------------- metadata

@(test)
test_numbers_and_etags :: proc(t: ^testing.T) {
	v, ok := parse_u64_dec("18446744073709551615")
	testing.expect(t, ok && v == max(u64))
	_, ok = parse_u64_dec("18446744073709551616")
	testing.expect(t, !ok)
	_, ok = parse_u64_dec("")
	testing.expect(t, !ok)
	_, ok = parse_u64_dec("+1")
	testing.expect(t, !ok)
	_, ok = parse_u64_dec("1 ")
	testing.expect(t, !ok)
	v, ok = parse_u64_dec("0")
	testing.expect(t, ok && v == 0)

	e, eok := parse_etag("\"test\"")
	testing.expect(t, eok && !e.weak && e.tag == "test")
	e, eok = parse_etag("W/\"x\"")
	testing.expect(t, eok && e.weak && e.tag == "x")
	for bad in ([]string{"test", "\"a\"b\"", "w/\"x\"", "\"a b\"", "\"a\x7f\"", "\"", "W/", "W/x"}) {
		_, eok = parse_etag(bad)
		testing.expectf(t, !eok, "etag %q", bad)
	}
	a, _ := parse_etag("\"x\"")
	w, _ := parse_etag("W/\"x\"")
	testing.expect(t, strong_eq(a, a) && !strong_eq(a, w) && !strong_eq(w, w))
}

@(test)
test_http_dates :: proc(t: ^testing.T) {
	// 1994-11-06 08:49:37 UTC is 784111777.
	want := i64(784111777)
	v, ok := parse_http_date("Sun, 06 Nov 1994 08:49:37 GMT", 2026)
	testing.expect(t, ok && v == want)
	v, ok = parse_http_date("Sunday, 06-Nov-94 08:49:37 GMT", 2026)
	testing.expect(t, ok && v == want)
	v, ok = parse_http_date("Sun Nov  6 08:49:37 1994", 2026)
	testing.expect(t, ok && v == want)
	v, ok = parse_http_date("Thu, 01 Jan 2026 00:00:00 GMT", 2026)
	testing.expect(t, ok && v == 1767225600)

	for bad in ([]string{
		"Mon, 06 Nov 1994 08:49:37 GMT", // wrong weekday
		"Sun, 31 Nov 1994 08:49:37 GMT", // calendar
		"Sun, 6 Nov 1994 08:49:37 GMT",
		"Sun, 06 Nov 1994 24:00:00 GMT",
		"Sun, 06 Nov 1994 08:49:37 UTC",
		"Sun Nov 06 08:49:37 1994", // asctime must pad with space
		"Sunday, 06-Nov-1994 08:49:37 GMT",
		"", "garbage",
	}) {
		_, ok = parse_http_date(bad, 2026)
		testing.expectf(t, !ok, "date %q", bad)
	}
	// Leap day.
	_, ok = parse_http_date("Thu, 29 Feb 2024 00:00:00 GMT", 2026)
	testing.expect(t, ok)
	_, ok = parse_http_date("Fri, 29 Feb 2025 00:00:00 GMT", 2026)
	testing.expect(t, !ok)
	// RFC 850 two-digit year pivot (current year 2026): 76 -> 2076 (not more
	// than 50 years ahead), 77 -> 1977.
	v, ok = parse_http_date("Wednesday, 01-Jan-76 00:00:00 GMT", 2026)
	testing.expect(t, ok && year_of_unix(v) == 2076)
	v, ok = parse_http_date("Saturday, 01-Jan-77 00:00:00 GMT", 2026)
	testing.expect(t, ok && year_of_unix(v) == 1977)
	testing.expect_value(t, year_of_unix(0), i64(1970))
	testing.expect_value(t, year_of_unix(1767225600), i64(2026))
	testing.expect_value(t, year_of_unix(-1), i64(1969))
}

@(test)
test_object_meta :: proc(t: ^testing.T) {
	a := context.temp_allocator
	h := []Header_Pair{
		{"Content-Length", "2"}, {"ETag", "\"test\""}, {"Last-Modified", "Thu, 01 Jan 2026 00:00:00 GMT"},
		{"content-type", "application/octet-stream"}, {"Content-Type", "text/plain"},
	}
	m, e := parse_object_meta(200, h, 2026, a)
	testing.expect_value(t, e, Error.None)
	testing.expect(t, m.has_length && m.length == 2 && m.has_etag && m.etag == "test" && !m.etag_weak)
	testing.expect(t, m.has_modified && m.modified_unix == 1767225600)
	testing.expect_value(t, m.content_type, "application/octet-stream") // first wins
	testing.expect_value(t, bukko_content_type(m), "application/octet-stream")

	// Absent fields stay absent; blank content type defaults.
	m, e = parse_object_meta(206, []Header_Pair{{"content-type", "  "}}, 2026, a)
	testing.expect_value(t, e, Error.None)
	testing.expect(t, !m.has_length && !m.has_etag && !m.has_modified)
	testing.expect_value(t, bukko_content_type(m), DEFAULT_OCTET_STREAM)

	for name in ([]string{"content-length", "etag", "last-modified"}) {
		pair := []Header_Pair{{name, "1"}, {name, "1"}}
		_, e = parse_object_meta(200, pair, 2026, a)
		testing.expectf(t, e == .Invalid_Response, "duplicate %s", name)
	}
	_, e = parse_object_meta(200, []Header_Pair{{"Content-Length", "-1"}}, 2026, a)
	testing.expect_value(t, e, Error.Invalid_Response)
	_, e = parse_object_meta(200, []Header_Pair{{"Content-Length", "18446744073709551616"}}, 2026, a)
	testing.expect_value(t, e, Error.Invalid_Response)
	_, e = parse_object_meta(200, []Header_Pair{{"ETag", "bad"}}, 2026, a)
	testing.expect_value(t, e, Error.Invalid_Response)
	_, e = parse_object_meta(200, []Header_Pair{{"Last-Modified", "Mon, 06 Nov 1994 08:49:37 GMT"}}, 2026, a)
	testing.expect_value(t, e, Error.Invalid_Response)
	_, e = parse_object_meta(204, nil, 2026, a)
	testing.expect_value(t, e, Error.Invalid_Response)

	// PUT tolerance: unparseable tag is absent, not an error.
	_, ok := put_etag([]Header_Pair{{"ETag", "garbage"}})
	testing.expect(t, !ok)
	et, ok2 := put_etag([]Header_Pair{{"etag", "\"x\""}, {"etag", "\"y\""}})
	testing.expect(t, ok2 && et.tag == "x")
}

// ---------------------------------------------------------------- status

@(test)
test_status_mapping :: proc(t: ^testing.T) {
	testing.expect_value(t, map_status(.Get_Object, 304, ""), Error.Not_Modified)
	testing.expect_value(t, map_status(.Get_Object, 301, ""), Error.Redirect_Refused)
	testing.expect_value(t, map_status(.Get_Object, 307, ""), Error.Redirect_Refused)
	testing.expect_value(t, map_status(.Head_Object, 401, ""), Error.Access_Denied)
	testing.expect_value(t, map_status(.Put_Object, 403, "AccessDenied"), Error.Access_Denied)
	testing.expect_value(t, map_status(.Get_Object, 404, "NoSuchKey"), Error.Not_Found_Object)
	testing.expect_value(t, map_status(.Head_Object, 404, "NoSuchKey"), Error.Not_Found_Object)
	testing.expect_value(t, map_status(.Get_Object, 404, "NoSuchBucket"), Error.Not_Found_Bucket)
	testing.expect_value(t, map_status(.Head_Bucket, 404, ""), Error.Not_Found_Bucket)
	testing.expect_value(t, map_status(.List_Objects, 404, ""), Error.Not_Found_Bucket)
	testing.expect_value(t, map_status(.Get_Object, 412, ""), Error.Precondition_Failed)
	testing.expect_value(t, map_status(.Get_Object, 416, ""), Error.Invalid_Range)
	for s in ([]int{408, 429, 500, 502, 503, 599}) {
		testing.expect_value(t, map_status(.Get_Object, s, ""), Error.Unavailable)
	}
	testing.expect_value(t, map_status(.Get_Object, 400, ""), Error.Http_Error)
	testing.expect_value(t, map_status(.Get_Object, 409, ""), Error.Http_Error)

	testing.expect_value(t, fallback_code(.Get_Object, 404), "NoSuchKey")
	testing.expect_value(t, fallback_code(.Head_Bucket, 404), "NoSuchBucket")
	testing.expect_value(t, fallback_code(.Get_Object, 412), "PreconditionFailed")
	testing.expect_value(t, fallback_code(.Get_Object, 403), "AccessDenied")
	testing.expect_value(t, fallback_code(.Get_Object, 304), "NotModified")
	testing.expect_value(t, fallback_code(.Get_Object, 416), "UnknownError")
}

@(test)
test_retry_policy :: proc(t: ^testing.T) {
	testing.expect(t, should_retry(.Status, 503, "", true, 1))
	testing.expect(t, should_retry(.Status, 429, "", true, 1))
	testing.expect(t, should_retry(.Status, 408, "", true, 1))
	testing.expect(t, should_retry(.Status, 400, "SlowDown", true, 1))
	testing.expect(t, should_retry(.Status, 400, "InternalError", true, 1))
	testing.expect(t, should_retry(.Status, 400, "ThrottlingException", true, 1))
	testing.expect(t, should_retry(.Transport, 0, "", true, 1))
	testing.expect(t, !should_retry(.Status, 503, "", true, 0))
	testing.expect(t, !should_retry(.Status, 503, "", false, 1))
	testing.expect(t, !should_retry(.Status, 412, "InternalError", true, 1))
	testing.expect(t, !should_retry(.Status, 304, "", true, 1))
	testing.expect(t, !should_retry(.Status, 301, "", true, 1))
	testing.expect(t, !should_retry(.Status, 404, "", true, 1))
	testing.expect(t, !should_retry(.Trust, 0, "", true, 1))
	testing.expect(t, !should_retry(.Local, 0, "", true, 1))

	want := []u64{50, 100, 200, 400, 800, 1600, 3200, 3200, 3200}
	for w, i in want { testing.expect_value(t, backoff_ms(i), w) }

	b := retry_budget_init(-1)
	testing.expect_value(t, b.remaining, DEFAULT_RETRIES)
	for i in 0 ..< DEFAULT_RETRIES {
		idx, ok := retry_take(&b)
		testing.expect(t, ok && idx == i)
	}
	_, ok := retry_take(&b)
	testing.expect(t, !ok)
	testing.expect_value(t, b.used, DEFAULT_RETRIES)

	n, nok := max_exchanges(1000, 3)
	testing.expect(t, nok && n == 4000)
	_, nok = max_exchanges(max(u64), 3)
	testing.expect(t, !nok)
	_, nok = max_exchanges(2, max(u64))
	testing.expect(t, !nok)
}

// ---------------------------------------------------------------- ranges

@(test)
test_range_resolution :: proc(t: ^testing.T) {
	r, e := resolve_range(Range_Spec{kind = .Closed, first = 2, last = 5}, 10)
	testing.expect(t, e == .None && r.first == 2 && r.last == 5 && r.length == 4)
	r, e = resolve_range(Range_Spec{kind = .Closed, first = 2, last = 50}, 10) // clipped
	testing.expect(t, e == .None && r.last == 9 && r.length == 8)
	r, e = resolve_range(Range_Spec{kind = .Open, first = 9}, 10) // last byte
	testing.expect(t, e == .None && r.first == 9 && r.last == 9 && r.length == 1)
	r, e = resolve_range(Range_Spec{kind = .Suffix, count = 4}, 10)
	testing.expect(t, e == .None && r.first == 6 && r.last == 9 && r.length == 4)
	r, e = resolve_range(Range_Spec{kind = .Suffix, count = 400}, 10) // larger than object
	testing.expect(t, e == .None && r.first == 0 && r.last == 9 && r.length == 10)
	_, e = resolve_range(Range_Spec{kind = .Suffix, count = 0}, 10)
	testing.expect_value(t, e, Error.Invalid_Input)
	_, e = resolve_range(Range_Spec{kind = .Closed, first = 5, last = 4}, 10)
	testing.expect_value(t, e, Error.Invalid_Input)
	_, e = resolve_range(Range_Spec{kind = .Open, first = 10}, 10)
	testing.expect_value(t, e, Error.Invalid_Range)
	_, e = resolve_range(Range_Spec{kind = .Closed, first = 10, last = 12}, 10)
	testing.expect_value(t, e, Error.Invalid_Range)
	_, e = resolve_range(Range_Spec{kind = .Open, first = 0}, 0) // empty object
	testing.expect_value(t, e, Error.Invalid_Range)
	_, e = resolve_range(Range_Spec{kind = .Suffix, count = 1}, 0)
	testing.expect_value(t, e, Error.Invalid_Range)

	// u64 maximum: no overflow in last - first + 1.
	m := max(u64)
	r, e = resolve_range(Range_Spec{kind = .Open, first = 0}, m)
	testing.expect(t, e == .None && r.last == m - 1 && r.length == m)
	r, e = resolve_range(Range_Spec{kind = .Suffix, count = m}, m)
	testing.expect(t, e == .None && r.first == 0 && r.length == m)
	r, e = resolve_range(Range_Spec{kind = .Closed, first = m - 1, last = m}, m)
	testing.expect(t, e == .None && r.first == m - 1 && r.length == 1)

	// Exhaustive invariant over small sizes.
	for size in u64(0) ..= 12 {
		for f in u64(0) ..= 13 {
			for l in f ..= 14 {
				rr, ee := resolve_range(Range_Spec{kind = .Closed, first = f, last = l}, size)
				if ee == .None {
					ok := rr.first == f && rr.first <= rr.last && rr.last < size && rr.length >= 1 && rr.length <= size
					ok = ok && rr.last == min(l, size - 1)
					testing.expectf(t, ok, "closed %d-%d size %d", f, l, size)
				} else {
					testing.expectf(t, size == 0 || f >= size, "closed %d-%d size %d error %v", f, l, size, ee)
				}
			}
		}
	}
}

@(test)
test_range_header_and_content_range :: proc(t: ^testing.T) {
	b: sigv4.Buf
	sigv4.buf_init(&b, context.temp_allocator)
	format_range_header(&b, Range_Spec{kind = .Closed, first = 0, last = 9})
	testing.expect_value(t, string(b.data[:]), "bytes=0-9")
	sigv4.buf_reset(&b)
	format_range_header(&b, Range_Spec{kind = .Open, first = 18446744073709551615})
	testing.expect_value(t, string(b.data[:]), "bytes=18446744073709551615-")
	sigv4.buf_reset(&b)
	format_range_header(&b, Range_Spec{kind = .Suffix, count = 5})
	testing.expect_value(t, string(b.data[:]), "bytes=-5")

	c, ok := parse_content_range("bytes 2-5/10")
	testing.expect(t, ok && c.first == 2 && c.last == 5 && c.total == 10)
	c, ok = parse_content_range("\t BYTES 0-0/1 ")
	testing.expect(t, ok && c.total == 1)
	for bad in ([]string{"bytes 2-5/*", "bytes */10", "bytes 5-2/10", "bytes 2-10/10", "items 2-5/10", "bytes  2-5/10", "bytes 2-5", "bytes -5/10", "bytes 2-5/", ""}) {
		_, ok = parse_content_range(bad)
		testing.expectf(t, !ok, "content-range %q", bad)
	}

	exp := Chunk_Expectation{first = 2, last = 5, has_total = true, total = 10, has_etag = true, etag = "t"}
	good := []Header_Pair{{"Content-Range", "bytes 2-5/10"}, {"Content-Length", "4"}, {"ETag", "\"t\""}}
	_, e := validate_range_head(206, good, exp)
	testing.expect_value(t, e, Error.None)
	_, e = validate_range_head(200, good, exp) // ignored Range
	testing.expect_value(t, e, Error.Invalid_Response)
	_, e = validate_range_head(206, []Header_Pair{{"Content-Range", "bytes 2-5/10"}, {"Content-Range", "bytes 2-5/10"}, {"ETag", "\"t\""}}, exp)
	testing.expect_value(t, e, Error.Invalid_Response)
	_, e = validate_range_head(206, []Header_Pair{{"Content-Range", "bytes 2-5/11"}, {"ETag", "\"t\""}}, exp) // wrong total
	testing.expect_value(t, e, Error.Invalid_Response)
	_, e = validate_range_head(206, []Header_Pair{{"Content-Range", "bytes 2-4/10"}, {"ETag", "\"t\""}}, exp)
	testing.expect_value(t, e, Error.Invalid_Response)
	_, e = validate_range_head(206, []Header_Pair{{"Content-Range", "bytes 2-5/10"}, {"Content-Length", "5"}, {"ETag", "\"t\""}}, exp)
	testing.expect_value(t, e, Error.Invalid_Response)
	_, e = validate_range_head(206, []Header_Pair{{"Content-Range", "bytes 2-5/10"}, {"ETag", "W/\"t\""}}, exp) // weak
	testing.expect_value(t, e, Error.Precondition_Failed)
	_, e = validate_range_head(206, []Header_Pair{{"Content-Range", "bytes 2-5/10"}}, exp) // missing tag
	testing.expect_value(t, e, Error.Precondition_Failed)
	_, e = validate_range_head(206, []Header_Pair{{"Content-Range", "bytes 2-5/10"}, {"ETag", "\"t\""}, {"ETag", "\"t\""}}, exp)
	testing.expect_value(t, e, Error.Precondition_Failed)
	_, e = validate_range_head(206, []Header_Pair{{"Content-Range", "bytes 2-5/10"}, {"ETag", "\"u\""}}, exp)
	testing.expect_value(t, e, Error.Precondition_Failed)

	testing.expect_value(t, validate_received(exp, 4), Error.None)
	testing.expect_value(t, validate_received(exp, 3), Error.Invalid_Response)
	testing.expect_value(t, validate_received(exp, 5), Error.Invalid_Response)
}

// ---------------------------------------------------------------- pagination

@(test)
test_budget_guard :: proc(t: ^testing.T) {
	testing.expect(t, budget_ok(10, 0, 10))
	testing.expect(t, !budget_ok(10, 0, 11))
	testing.expect(t, budget_ok(10, 10, 0))
	testing.expect(t, !budget_ok(10, 10, 1))
	testing.expect(t, !budget_ok(10, 11, 0))
	m := max(u64)
	testing.expect(t, !budget_ok(m, m - 1, 2))
	testing.expect(t, budget_ok(m, m - 1, 1))
	// Equivalence with the overflow-free sum for small values.
	for cap in u64(0) ..= 6 {
		for used in u64(0) ..= cap {
			for cost in u64(0) ..= 8 {
				testing.expect_value(t, budget_ok(cap, used, cost), used + cost <= cap)
			}
		}
	}
}

@(private = "file")
small_limits :: proc() -> Walk_Limits {
	return Walk_Limits{max_pages = 3, max_entries = 10, max_decoded = 100, max_tokens = 20, per_response = 50}
}

@(test)
test_walk_pages :: proc(t: ^testing.T) {
	a := context.temp_allocator
	w: Walk
	testing.expect_value(t, walk_init(&w, small_limits(), nil, a), Error.None)
	defer walk_destroy(&w)
	testing.expect_value(t, walk_response_cap(&w), u64(50))

	step, e := walk_accept(&w, 2, 30, true, "A")
	testing.expect(t, e == .None && !step.done && step.token == "A")
	testing.expect_value(t, walk_response_cap(&w), u64(50)) // min(50, 70)
	step, e = walk_accept(&w, 0, 40, true, "B") // empty truncated page is still charged
	testing.expect(t, e == .None && step.token == "B")
	testing.expect_value(t, walk_response_cap(&w), u64(30))
	// Third page may not ask for a fourth: the page budget is spent.
	_, e = walk_accept(&w, 1, 10, true, "C")
	testing.expect_value(t, e, Error.Page_Budget)
	testing.expect_value(t, w.phase, Walk_Phase.Failed)
}

@(test)
test_walk_termination_and_cycles :: proc(t: ^testing.T) {
	a := context.temp_allocator
	{
		// Stray token on a final page is ignored.
		w: Walk
		_ = walk_init(&w, small_limits(), nil, a)
		defer walk_destroy(&w)
		step, e := walk_accept(&w, 1, 5, false, "stray")
		testing.expect(t, e == .None && step.done)
	}
	{
		// Missing and empty tokens on a truncated page.
		w: Walk
		_ = walk_init(&w, small_limits(), nil, a)
		defer walk_destroy(&w)
		_, e := walk_accept(&w, 1, 5, true, nil)
		testing.expect_value(t, e, Error.Page_Missing_Token)
		w2: Walk
		_ = walk_init(&w2, small_limits(), nil, a)
		defer walk_destroy(&w2)
		_, e = walk_accept(&w2, 1, 5, true, "")
		testing.expect_value(t, e, Error.Page_Missing_Token)
	}
	{
		// A -> A
		w: Walk
		_ = walk_init(&w, small_limits(), nil, a)
		defer walk_destroy(&w)
		_, e := walk_accept(&w, 1, 5, true, "A")
		testing.expect_value(t, e, Error.None)
		_, e = walk_accept(&w, 1, 5, true, "A")
		testing.expect_value(t, e, Error.Page_Cycle)
	}
	{
		// A -> B -> A
		w: Walk
		_ = walk_init(&w, Walk_Limits{max_pages = 9, max_entries = 10, max_decoded = 100, max_tokens = 20, per_response = 50}, nil, a)
		defer walk_destroy(&w)
		_, _ = walk_accept(&w, 1, 5, true, "A")
		_, _ = walk_accept(&w, 1, 5, true, "B")
		_, e := walk_accept(&w, 1, 5, true, "A")
		testing.expect_value(t, e, Error.Page_Cycle)
	}
	{
		// The initial cursor participates in cycle detection and the token budget.
		w: Walk
		_ = walk_init(&w, small_limits(), "start", a)
		defer walk_destroy(&w)
		testing.expect_value(t, w.token_bytes, u64(5))
		_, e := walk_accept(&w, 1, 5, true, "start")
		testing.expect_value(t, e, Error.Page_Cycle)
	}
}

@(test)
test_walk_composed_decoded_boundaries :: proc(t: ^testing.T) {
	FIRST_DECODED :: u64(11)
	SECOND_DECODED :: u64(60)
	TOTAL_DECODED :: FIRST_DECODED + SECOND_DECODED
	for cap in ([2]u64{TOTAL_DECODED, TOTAL_DECODED - 1}) {
		limits := Walk_Limits{max_pages = 3, max_entries = 10, max_decoded = cap, max_tokens = 10, per_response = 243}
		w: Walk
		testing.expect_value(t, walk_init(&w, limits, nil, context.temp_allocator), Error.None)
		_, e := walk_accept(&w, 1, FIRST_DECODED, true, "A")
		testing.expect_value(t, e, Error.None)
		_, e = walk_accept(&w, 1, SECOND_DECODED, false, nil)
		if cap == TOTAL_DECODED {
			testing.expect_value(t, e, Error.None)
		} else {
			testing.expect_value(t, e, Error.Page_Budget)
		}
		walk_destroy(&w)
	}
	limits := Walk_Limits{max_pages = 3, max_entries = 10, max_decoded = FIRST_DECODED, max_tokens = 10, per_response = 243}
	w: Walk
	testing.expect_value(t, walk_init(&w, limits, nil, context.temp_allocator), Error.None)
	_, e := walk_accept(&w, 1, FIRST_DECODED, true, "A")
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, walk_response_cap(&w), u64(0))
	walk_destroy(&w)
}

@(test)
test_walk_budget_boundaries :: proc(t: ^testing.T) {
	a := context.temp_allocator
	// Entries: exactly at the cap succeeds, one over fails.
	lim := Walk_Limits{max_pages = 5, max_entries = 4, max_decoded = 100, max_tokens = 100, per_response = 50}
	w: Walk
	_ = walk_init(&w, lim, nil, a)
	_, e := walk_accept(&w, 4, 10, false, nil)
	testing.expect_value(t, e, Error.None)
	walk_destroy(&w)
	_ = walk_init(&w, lim, nil, a)
	_, e = walk_accept(&w, 5, 10, false, nil)
	testing.expect_value(t, e, Error.Page_Budget)
	walk_destroy(&w)
	// Decoded bytes.
	_ = walk_init(&w, lim, nil, a)
	_, e = walk_accept(&w, 1, 100, false, nil)
	testing.expect_value(t, e, Error.None)
	walk_destroy(&w)
	_ = walk_init(&w, lim, nil, a)
	_, e = walk_accept(&w, 1, 101, false, nil)
	testing.expect_value(t, e, Error.Page_Budget)
	walk_destroy(&w)
	// Retained token bytes: 3 + 3 fits in 6, a further byte does not.
	lim2 := Walk_Limits{max_pages = 5, max_entries = 10, max_decoded = 100, max_tokens = 6, per_response = 50}
	_ = walk_init(&w, lim2, nil, a)
	_, e = walk_accept(&w, 0, 1, true, "aaa")
	testing.expect_value(t, e, Error.None)
	_, e = walk_accept(&w, 0, 1, true, "bbb")
	testing.expect_value(t, e, Error.None)
	_, e = walk_accept(&w, 0, 1, true, "c")
	testing.expect_value(t, e, Error.Page_Budget)
	walk_destroy(&w)
	// Invalid limits.
	testing.expect_value(t, walk_init(&w, Walk_Limits{}, nil, a), Error.Invalid_Input)
}

// ---------------------------------------------------------------- machine

@(test)
test_machine_exhaustive_safety :: proc(t: ^testing.T) {
	// Breadth-first over every action sequence of the small instance.
	Node :: struct {
		s:     M_State,
		depth: int,
	}
	seen := make(map[M_State]bool, 1 << 12, context.temp_allocator)
	queue := make([dynamic]Node, 0, 1 << 12, context.temp_allocator)
	reached_success := [M_Kind]bool{}
	reached_exhausted := false
	reached_rejected := false
	reached_cycle := false
	reached_orphan := false
	for k in M_Kind {
		s := m_init(k)
		seen[s] = true
		append(&queue, Node{s, 0})
	}
	for head := 0; head < len(queue); head += 1 {
		n := queue[head]
		testing.expectf(t, m_safe(n.s), "unsafe state %v", n.s)
		if n.s.outcome == .Success { reached_success[n.s.kind] = true }
		if n.s.outcome == .Exhausted { reached_exhausted = true }
		if n.s.outcome == .Rejected { reached_rejected = true }
		if n.s.outcome == .Cycle { reached_cycle = true }
		if n.s.stage == .Orphaned { reached_orphan = true }
		for op in M_Op {
			hi := M_TOKENS if op == .Page_Accept else 0
			for tok in 0 ..= hi {
				for trunc in ([2]bool{false, true}) {
					next, ok := m_step(n.s, op, tok, trunc)
					if !ok || next in seen { continue }
					seen[next] = true
					append(&queue, Node{next, n.depth + 1})
				}
			}
		}
	}
	testing.expect(t, reached_success[.Bytes] && reached_success[.File] && reached_success[.List])
	testing.expect(t, reached_exhausted && reached_rejected && reached_cycle && reached_orphan)
}

@(test)
test_machine_file_publication :: proc(t: ^testing.T) {
	// Publication happens only after accepted head, complete body and close.
	s := m_init(.File)
	run :: proc(s: M_State, op: M_Op, tok := 0, trunc := false) -> M_State {
		n, ok := m_step(s, op, tok, trunc)
		if !ok { return s }
		return n
	}
	s = run(s, .Validate_Ok)
	s = run(s, .Authorize_Ok)
	s = run(s, .Sign)
	testing.expect_value(t, s.phase, M_Phase.Authorized) // no stage, cannot sign
	s = run(s, .Stage_Create)
	s = run(s, .Sign)
	s = run(s, .Send)
	s = run(s, .Rename_Ok) // not closed: refused
	testing.expect(t, !s.published)
	s = run(s, .Head_Accept)
	s = run(s, .Write_Body)
	s = run(s, .Body_Ok)
	s = run(s, .Close_Ok)
	s = run(s, .Rename_Ok)
	testing.expect(t, s.published && s.phase == .Done && s.stage == .None && m_safe(s))
}
