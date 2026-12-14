package http

import "core:fmt"
import "core:net"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:thread"

// ---------------------------------------------------------------- numeric --

@(test)
test_numeric_vectors :: proc(t: ^testing.T) {
	v, ok := parse_u64("0", 10)
	testing.expect(t, ok && v == 0)
	v, ok = parse_u64("18446744073709551615", 10)
	testing.expect(t, ok && v == max(u64))
	_, ok = parse_u64("18446744073709551616", 10)
	testing.expect(t, !ok) // first overflow
	v, ok = parse_u64("FfFfFfFfFfFfFfFf", 16)
	testing.expect(t, ok && v == max(u64))
	_, ok = parse_u64("10000000000000000", 16)
	testing.expect(t, !ok)
	for bad in ([]string{"", "+1", "-1", " 1", "1 ", "1,2", "0x1", "1_0", "a"}) {
		_, ok = parse_u64(bad, 10)
		testing.expect(t, !ok, "bad decimal accepted")
	}
	_, ok = parse_u64("g", 16)
	testing.expect(t, !ok)
}

@(test)
test_consume :: proc(t: ^testing.T) {
	c, ok := consume(10, 4, 6)
	testing.expect(t, ok && c == 10)
	_, ok = consume(10, 4, 7)
	testing.expect(t, !ok)
	_, ok = consume(max(u64), max(u64), 1)
	testing.expect(t, !ok)
	c, ok = consume(0, 0, 0)
	testing.expect(t, ok && c == 0)
}

// -------------------------------------------------------------------- uri --

@(test)
test_uri_policy :: proc(t: ^testing.T) {
	_, e := parse_uri("http://127.0.0.1:8080/x", false)
	testing.expect_value(t, e, Error.Policy_Denied)
	_, e = parse_uri("http://localhost:8080/x", true)
	testing.expect_value(t, e, Error.Policy_Denied)
	_, e = parse_uri("http://10.0.0.1/x", true)
	testing.expect_value(t, e, Error.Policy_Denied)
	_, e = parse_uri("http://[::ffff:127.0.0.1]/x", true)
	testing.expect_value(t, e, Error.Invalid_Input)
	_, e = parse_uri("http://[::2]/x", true)
	testing.expect_value(t, e, Error.Policy_Denied)
	tg: Target
	tg, e = parse_uri("http://127.0.0.1:8080/a//../%2f+%20?k=&k=2&z", true)
	testing.expect_value(t, e, Error.None)
	testing.expect(t, tg.loopback && tg.port == 8080 && tg.authority == "127.0.0.1:8080")
	testing.expect_value(t, tg.origin, "/a//../%2f+%20?k=&k=2&z")
	tg, e = parse_uri("http://[::1]:9/", true)
	testing.expect(t, e == .None && tg.loopback && tg.kind == .Ip6 && tg.host == "::1")
	tg, e = parse_uri("https://bucket.example.com/key", false)
	testing.expect(t, e == .None && tg.tls && tg.port == 443 && tg.kind == .Dns)
	for bad in ([]string{
			"https://h/x#f", "https://u@h/x", "https://h", "https://h?x", "https://h/ x", "https://h/x\r\n",
			"https://h/\\x", "https://h:0/", "https://h:65536/", "https://h:/", "https://h/%zz", "https://h/%2",
			"https://-h/", "https://h-/", "https://a..b/", "https://1.2.3/", "https://01.2.3.4/",
			"https://256.1.1.1/", "https://[::1/", "https://[::1]x/", "https://[1:2:3]/", "ftp://h/", "https:///x",
		}) {
		_, e = parse_uri(bad, true)
		testing.expect(t, e != .None, fmt.tprintf("accepted: %q", bad))
	}
}

// ---------------------------------------------------------------- request --

@(test)
test_request_wire_bytes :: proc(t: ^testing.T) {
	tg, _ := parse_uri("http://127.0.0.1:8080/a//../%2f+%20?k=&k=2&z", true)
	hdrs := []Field{
		{"Host", "127.0.0.1:8080"},
		{"x-amz-b", " Z  "},
		{"X-AMZ-A", "1"},
		{"x-amz-b", "dup"},
		{"Range", "bytes=0-9"},
	}
	head, e := build_request_head(.GET, &tg, hdrs, 0, context.allocator)
	defer delete(head)
	testing.expect_value(t, e, Error.None)
	want := "GET /a//../%2f+%20?k=&k=2&z HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nx-amz-b:  Z  \r\nX-AMZ-A: 1\r\nx-amz-b: dup\r\nRange: bytes=0-9\r\nConnection: close\r\n\r\n"
	testing.expect_value(t, string(head), want)

	tg2, _ := parse_uri("http://127.0.0.1:1/p?", true)
	h2, e2 := build_request_head(.PUT, &tg2, []Field{{"Host", "127.0.0.1:1"}}, 3, context.allocator)
	defer delete(h2)
	testing.expect_value(t, e2, Error.None)
	testing.expect_value(t, string(h2), "PUT /p? HTTP/1.1\r\nHost: 127.0.0.1:1\r\nContent-Length: 3\r\nConnection: close\r\n\r\n")
}

@(test)
test_request_rejections :: proc(t: ^testing.T) {
	tg, _ := parse_uri("http://127.0.0.1:1/", true)
	h := Field{"Host", "127.0.0.1:1"}
	cases := [][]Field{
		{},
		{h, h},
		{{"Host", "127.0.0.1:2"}},
		{h, {"Connection", "keep-alive"}},
		{h, {"transfer-encoding", "chunked"}},
		{h, {"Expect", "100-continue"}},
		{h, {"X", "a\r\nInjected: 1"}},
		{h, {"X Y", "a"}},
		{h, {"X", "a\x00b"}},
		{h, {"Content-Length", "4"}},
	}
	for c, i in cases {
		hd, e := build_request_head(.PUT, &tg, c, 3, context.allocator)
		testing.expect(t, e != .None, fmt.tprintf("case %d accepted", i))
		delete(hd)
	}
	hd, e := build_request_head(.HEAD, &tg, []Field{h}, 1, context.allocator)
	testing.expect(t, e != .None)
	delete(hd)
}

// ----------------------------------------------------------- fake streams --

Fake :: struct {
	piece_offset: int,
	armed_until: i64,
	pieces:    [][]u8,
	idx:       int,
	then:      Io_Status, // status once pieces are exhausted
	out:       [dynamic]u8,
	dials:     int,
	closes:    int,
	max_wr:    int, // short writes when > 0
	clock:     i64,
	read_adv:  i64, // clock advance per read call
	write_adv: i64, // clock advance per write call
	hook:      proc(f: ^Fake), // runs once, before the first write
	hooked:    bool,
	fd:        i32, // for hooks
}

fake_read :: proc(user: rawptr, buf: []u8) -> (int, Io_Status) {
	f := (^Fake)(user)
	f.clock += f.read_adv
	for f.idx < len(f.pieces) && len(f.pieces[f.idx]) == 0 { f.idx += 1 }
	if f.idx >= len(f.pieces) { return 0, f.then }
	p := f.pieces[f.idx][f.piece_offset:]
	n := copy(buf, p)
	f.piece_offset += n
	if n == len(p) {
		f.idx += 1
		f.piece_offset = 0
	}
	return n, .Ok
}

fake_write :: proc(user: rawptr, buf: []u8) -> (int, Io_Status) {
	f := (^Fake)(user)
	f.clock += f.write_adv
	if f.hook != nil && !f.hooked {
		f.hooked = true
		f.hook(f)
	}
	n := len(buf)
	if f.max_wr > 0 && n > f.max_wr { n = f.max_wr }
	append(&f.out, ..buf[:n])
	return n, .Ok
}

fake_close :: proc(user: rawptr) {
	f := (^Fake)(user)
	f.closes += 1
}

fake_now :: proc(user: rawptr) -> i64 {
	f := (^Fake)(user)
	return f.clock
}

fake_arm :: proc(user: rawptr, deadline: i64) {
	f := (^Fake)(user)
	f.armed_until = deadline
}

fake_dial :: proc(user: rawptr, tg: ^Target, l: Limits) -> (Conn, Error, Phase) {
	f := (^Fake)(user)
	f.dials += 1
	return Conn{user = f, read = fake_read, write = fake_write, close = fake_close, now = fake_now, set_deadline = fake_arm}, .None, .Dial
}

split_every :: proc(data: []u8, k: int) -> [][]u8 {
	out := make([dynamic][]u8)
	for i := 0; i < len(data); i += k {
		append(&out, data[i:min(i + k, len(data))])
	}
	return out[:]
}

plain_headers := [1]Field{{"Host", "127.0.0.1:9"}}
plain_req :: proc(m: Method = .GET) -> Request {
	return Request{
		method = m,
		uri = "http://127.0.0.1:9/obj",
		headers = plain_headers[:],
		allow_plain = true,
		limits = default_limits(),
	}
}

run_fake :: proc(f: ^Fake, req: Request) -> (Response, Failure) {
	return perform_with(req, Dialer{user = f, dial = fake_dial})
}

CHUNKED :: "HTTP/1.1 200 OK\r\nTransfer-Encoding: Chunked\r\n\r\n4\r\nWiki\r\nA\r\npedia in c\r\n0\r\nX-Sum: 1\r\n\r\n"

@(test)
test_fixed_every_partition :: proc(t: ^testing.T) {
	msg := "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nETag: \"a\"\r\n\r\nhello"
	data := transmute([]u8)string(msg)
	for k in 1 ..= len(data) {
		pieces := split_every(data, k)
		f := Fake{pieces = pieces, then = .Eof}
		resp, fail := run_fake(&f, plain_req())
		testing.expect_value(t, fail.err, Error.None)
		testing.expect_value(t, string(resp.body), "hello")
		testing.expect_value(t, resp.head.status, 200)
		testing.expect_value(t, f.closes, 1)
		testing.expect_value(t, f.dials, 1)
		response_destroy(&resp)
		delete(f.out)
		delete(pieces)
	}
	// Every two-way split, including head/body coalescing.
	for cut in 0 ..= len(data) {
		pieces := [][]u8{data[:cut], data[cut:]}
		f := Fake{pieces = pieces, then = .Eof}
		resp, fail := run_fake(&f, plain_req())
		testing.expect_value(t, fail.err, Error.None)
		testing.expect_value(t, string(resp.body), "hello")
		response_destroy(&resp)
		delete(f.out)
	}
}

@(test)
test_chunked_every_partition :: proc(t: ^testing.T) {
	data := transmute([]u8)string(CHUNKED)
	for k in 1 ..= len(data) {
		pieces := split_every(data, k)
		f := Fake{pieces = pieces, then = .Eof}
		resp, fail := run_fake(&f, plain_req())
		testing.expect_value(t, fail.err, Error.None)
		testing.expect_value(t, string(resp.body), "Wikipedia in c")
		testing.expect_value(t, resp.count, u64(14))
		response_destroy(&resp)
		delete(f.out)
		delete(pieces)
	}
}

@(test)
test_truncation_never_succeeds :: proc(t: ^testing.T) {
	msgs := []string{CHUNKED, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello"}
	for m in msgs {
		data := transmute([]u8)m
		for cut in 0 ..< len(data) {
			pieces := [][]u8{data[:cut]}
			f := Fake{pieces = pieces, then = .Eof}
			resp, fail := run_fake(&f, plain_req())
			testing.expect(t, fail.err == .Truncated, fmt.tprintf("cut %d: %v", cut, fail.err))
			testing.expect_value(t, f.closes, 1)
			response_destroy(&resp)
			delete(f.out)
		}
	}
}

@(test)
test_invalid_framing :: proc(t: ^testing.T) {
	bad := []string{
		"HTTP/1.1 200 OK\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\nx",
		"HTTP/1.1 200 OK\r\nContent-Length: 1, 1\r\n\r\nx",
		"HTTP/1.1 200 OK\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\nx",
		"HTTP/1.1 200 OK\r\nContent-Length: +1\r\n\r\nx",
		"HTTP/1.1 200 OK\r\nContent-Length: 18446744073709551616\r\n\r\n",
		"HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip, chunked\r\n\r\n",
		"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n",
		"HTTP/1.1 200 OK\r\n\r\n", // close-delimited
		"HTTP/1.1 200 OK\nContent-Length: 0\r\n\r\n",
		"HTTP/1.1 200 OK\r\nContent-Length: 0\n\r\n",
		"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n folded\r\n\r\n",
		"HTTP/1.1 200 OK\r\nBad Name: 1\r\n\r\n",
		"HTTP/1.1 200 OK\r\nName : 1\r\n\r\n",
		"HTTP/1.0 200 OK\r\nContent-Length: 0\r\n\r\n",
		"HTTP/1.1 20 OK\r\nContent-Length: 0\r\n\r\n",
		"HTTP/1.1 600 X\r\nContent-Length: 0\r\n\r\n",
		"HTTP/1.1 204 No\r\nContent-Length: 0\r\n\r\n",
		"HTTP/1.1 101 Sw\r\n\r\n",
		"\r\nHTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n",
		"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nz\r\n",
		"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1;ext=1\r\nx\r\n0\r\n\r\n",
		"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nxx\r\n0\r\n\r\n",
		"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1\nx\r\n0\r\n\r\n",
		"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\nContent-Length: 1\r\n\r\n",
		"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\nbad trailer\r\n\r\n",
		"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nFFFFFFFFFFFFFFFFF\r\n",
	}
	for m, i in bad {
		pieces := [][]u8{transmute([]u8)m}
		f := Fake{pieces = pieces, then = .Eof}
		resp, fail := run_fake(&f, plain_req())
		testing.expect(t, fail.err != .None && fail.err != .Truncated, fmt.tprintf("case %d: %v", i, fail.err))
		testing.expect_value(t, f.closes, 1)
		response_destroy(&resp)
		delete(f.out)
	}
}

@(test)
test_bodyless_and_interim :: proc(t: ^testing.T) {
	// HEAD with a huge length and an open peer finishes at the blank line.
	head := "HTTP/1.1 200 OK\r\nContent-Length: 99999999999\r\nETag: x\r\n\r\n"
	f := Fake{pieces = [][]u8{transmute([]u8)head}, then = .Timeout}
	resp, fail := run_fake(&f, plain_req(.HEAD))
	testing.expect_value(t, fail.err, Error.None)
	testing.expect_value(t, resp.count, u64(0))
	testing.expect(t, resp.body == nil)
	response_destroy(&resp)
	delete(f.out)

	for m in ([]string{"HTTP/1.1 204 No Content\r\n\r\n", "HTTP/1.1 304 NM\r\nContent-Length: 77\r\n\r\n"}) {
		f2 := Fake{pieces = [][]u8{transmute([]u8)m}, then = .Timeout}
		r2, fl2 := run_fake(&f2, plain_req())
		testing.expect_value(t, fl2.err, Error.None)
		response_destroy(&r2)
		delete(f2.out)
	}

	two := "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
	f3 := Fake{pieces = [][]u8{transmute([]u8)two}, then = .Eof}
	r3, fl3 := run_fake(&f3, plain_req())
	testing.expect_value(t, fl3.err, Error.None)
	testing.expect_value(t, string(r3.body), "ok")
	response_destroy(&r3)
	delete(f3.out)

	// Too many interim heads.
	many := "HTTP/1.1 100 C\r\n\r\nHTTP/1.1 100 C\r\n\r\nHTTP/1.1 100 C\r\n\r\nHTTP/1.1 100 C\r\n\r\nHTTP/1.1 100 C\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"
	f4 := Fake{pieces = [][]u8{transmute([]u8)many}, then = .Eof}
	r4, fl4 := run_fake(&f4, plain_req())
	testing.expect_value(t, fl4.err, Error.Limit)
	response_destroy(&r4)
	delete(f4.out)
}

@(test)
test_http_outcomes_are_responses :: proc(t: ^testing.T) {
	// Redirects and errors are returned as responses; one attempt only.
	msgs := []string{
		"HTTP/1.1 307 TR\r\nLocation: http://127.0.0.1:1/\r\nContent-Length: 0\r\n\r\n",
		"HTTP/1.1 404 NF\r\nContent-Length: 3\r\n\r\nabc",
		"HTTP/1.1 503 SU\r\nContent-Length: 0\r\n\r\n",
	}
	want := []int{307, 404, 503}
	for m, i in msgs {
		f := Fake{pieces = [][]u8{transmute([]u8)m}, then = .Eof}
		resp, fail := run_fake(&f, plain_req())
		testing.expect_value(t, fail.err, Error.None)
		testing.expect_value(t, resp.head.status, want[i])
		testing.expect_value(t, f.dials, 1)
		response_destroy(&resp)
		delete(f.out)
	}
	// Oversized error body is capped.
	big := make([dynamic]u8)
	defer delete(big)
	append(&big, ..transmute([]u8)string("HTTP/1.1 500 E\r\nContent-Length: 2000000\r\n\r\n"))
	f := Fake{pieces = [][]u8{big[:]}, then = .Timeout}
	resp, fail := run_fake(&f, plain_req())
	testing.expect_value(t, fail.err, Error.Limit)
	response_destroy(&resp)
	delete(f.out)
}

reject_all :: proc(user: rawptr, h: ^Head) -> Decision {
	n := (^int)(user)
	n^ += 1
	return Decision{action = .Reject}
}

@(test)
test_head_gate_rejects_before_delivery :: proc(t: ^testing.T) {
	m := "HTTP/1.1 206 PC\r\nContent-Length: 3\r\n\r\nabc"
	seen := 0
	req := plain_req()
	req.decide = reject_all
	req.user = &seen
	f := Fake{pieces = [][]u8{transmute([]u8)m}, then = .Eof}
	resp, fail := run_fake(&f, req)
	testing.expect_value(t, fail.err, Error.Head_Rejected)
	testing.expect_value(t, fail.status, 206)
	testing.expect_value(t, fail.committed, u64(0))
	testing.expect_value(t, seen, 1)
	response_destroy(&resp)
	delete(f.out)
}

@(test)
test_local_policy_never_dials :: proc(t: ^testing.T) {
	f := Fake{then = .Eof}
	cases := []Request{
		{method = .GET, uri = "http://127.0.0.1:9/", headers = []Field{{"Host", "127.0.0.1:9"}}}, // no opt-in
		{method = .GET, uri = "http://localhost:9/", headers = []Field{{"Host", "localhost:9"}}, allow_plain = true},
		{method = .GET, uri = "http://8.8.8.8/", headers = []Field{{"Host", "8.8.8.8"}}, allow_plain = true},
		{method = .GET, uri = "http://127.0.0.1:9/", headers = []Field{{"Host", "other"}}, allow_plain = true},
		{method = .GET, uri = "http://127.0.0.1:9/\r\nX: y", headers = plain_headers[:], allow_plain = true},
		{method = .PUT, uri = "http://127.0.0.1:9/", headers = []Field{{"Host", "127.0.0.1:9"}, {"Content-Length", "5"}}, source = []u8{1, 2, 3}, allow_plain = true},
	}
	for c in cases {
		r := c
		r.limits = default_limits()
		resp, fail := run_fake(&f, r)
		testing.expect(t, fail.err != .None && fail.phase == .Validate)
		response_destroy(&resp)
	}
	testing.expect_value(t, f.dials, 0)
}

@(test)
test_https_authority_mismatch_never_dials :: proc(t: ^testing.T) {
	req := Request{method = .GET, uri = "https://localhost:9/", headers = plain_headers[:], limits = default_limits()}
	f: Fake
	_, fail := run_fake(&f, req)
	testing.expect(t, fail.phase == .Validate && fail.err != .None)
	testing.expect_value(t, f.dials, 0)
}

@(test)
test_deadline_and_idle :: proc(t: ^testing.T) {
	f := Fake{then = .Timeout}
	_, fail := run_fake(&f, plain_req())
	testing.expect_value(t, fail.err, Error.Timeout)
	delete(f.out)
	// The request budget expires before the first byte is sent: the clock
	// advances on every write, so the very first wait is already past it.
	req := plain_req()
	req.limits.request = 5 // ns
	f2 := Fake{then = .Eof, write_adv = 10}
	_, fail2 := run_fake(&f2, req)
	// Head write happens at clock 0 (< 5), then the clock reaches 10.
	testing.expect_value(t, fail2.err, Error.Timeout)
	testing.expect_value(t, f2.closes, 1)
	delete(f2.out)

	// A stalled upload hits the request deadline in the Send phase.
	body := make([]u8, 70000)
	defer delete(body)
	ureq := plain_req(.PUT)
	ureq.source = body
	ureq.limits.request = 500
	f3 := Fake{then = .Eof, max_wr = 1000, write_adv = 10}
	_, fail3 := run_fake(&f3, ureq)
	testing.expect_value(t, fail3.err, Error.Timeout)
	testing.expect_value(t, fail3.phase, Phase.Send)
	delete(f3.out)
}

@(test)
test_head_deadline_is_not_extended_by_trickle :: proc(t: ^testing.T) {
	// One head byte per read, 60ns each: the 100ns request budget runs out in
	// the Head phase even though every read makes progress.
	m := "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"
	pieces := split_every(transmute([]u8)m, 1)
	defer delete(pieces)
	req := plain_req()
	req.limits.request = 100
	f := Fake{pieces = pieces, then = .Eof, read_adv = 60}
	_, fail := run_fake(&f, req)
	testing.expect_value(t, fail.err, Error.Timeout)
	testing.expect_value(t, fail.phase, Phase.Head)
	delete(f.out)
}

@(test)
test_idle_resets_only_on_payload :: proc(t: ^testing.T) {
	// Payload progress every 60ns with a 100ns idle budget never times out.
	m := "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nabcdef"
	pieces := split_every(transmute([]u8)m, 1)
	defer delete(pieces)
	req := plain_req()
	req.limits.request = 100000
	req.limits.idle = 100
	f := Fake{pieces = pieces, then = .Eof, read_adv = 60}
	resp, fail := run_fake(&f, req)
	testing.expect_value(t, fail.err, Error.None)
	testing.expect_value(t, string(resp.body), "abcdef")
	// The last byte must rearm the guard before completion, even without another read.
	testing.expect_value(t, f.armed_until, f.clock + 100)
	response_destroy(&resp)
	delete(f.out)

	// Chunk-size metadata trickle does not reset it.
	head := "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
	meta := "00000000000000000000000000000000000001\r\nx\r\n0\r\n\r\n"
	both := strings.concatenate({head, meta}, context.temp_allocator)
	p2 := split_every(transmute([]u8)both, 1)
	defer delete(p2)
	// The head costs 60ns per byte too, but only the request budget applies
	// there; the idle budget starts at the final head.
	f2 := Fake{pieces = p2, then = .Eof, read_adv = 60}
	req2 := plain_req()
	req2.limits.request = 100000
	req2.limits.idle = 100
	_, fail2 := run_fake(&f2, req2)
	testing.expect_value(t, fail2.err, Error.Timeout)
	testing.expect_value(t, fail2.phase, Phase.Body)
	delete(f2.out)

	// Trailer trickle does not reset it either: the head and the zero chunk
	// arrive together, then the trailer line dribbles in one byte per read.
	lead := "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n"
	trailer := "X-A: 1111111111111111\r\n\r\n"
	p3 := make([dynamic][]u8)
	defer delete(p3)
	append(&p3, transmute([]u8)lead)
	rest := split_every(transmute([]u8)trailer, 1)
	defer delete(rest)
	append(&p3, ..rest)
	f3 := Fake{pieces = p3[:], then = .Eof, read_adv = 30}
	_, fail3 := run_fake(&f3, req2)
	testing.expect_value(t, fail3.err, Error.Timeout)
	testing.expect_value(t, fail3.phase, Phase.Body)
	delete(f3.out)
}

@(test)
test_duration_validation :: proc(t: ^testing.T) {
	for i in 0 ..< 3 {
		req := plain_req()
		switch i {
		case 0: req.limits.connect = -1
		case 1: req.limits.request = -1
		case 2: req.limits.idle = -5
		}
		f := Fake{then = .Eof}
		_, fail := run_fake(&f, req)
		testing.expect_value(t, fail.err, Error.Invalid_Input)
		testing.expect_value(t, fail.phase, Phase.Validate)
		testing.expect_value(t, f.dials, 0)
	}
	// Deadline arithmetic that would overflow i64 is rejected, not wrapped.
	req := plain_req()
	req.limits.request = 100
	f := Fake{then = .Eof, clock = max(i64) - 5}
	_, fail := run_fake(&f, req)
	testing.expect_value(t, fail.err, Error.Invalid_Input)
	delete(f.out)
	_, ok := deadline_add(max(i64), 1)
	testing.expect(t, !ok)
	d, ok2 := deadline_add(10, 5)
	testing.expect(t, ok2 && d == 15)
	_, ok3 := deadline_add(10, -1)
	testing.expect(t, !ok3)
}

@(test)
test_upload_memory_short_writes :: proc(t: ^testing.T) {
	body := make([]u8, 70000)
	defer delete(body)
	for i in 0 ..< len(body) { body[i] = u8(i * 7) } // includes NUL bytes
	req := plain_req(.PUT)
	req.source = body
	m := "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"
	f := Fake{pieces = [][]u8{transmute([]u8)m}, then = .Eof, max_wr = 1000}
	resp, fail := run_fake(&f, req)
	testing.expect_value(t, fail.err, Error.None)
	// Head, then the exact body once, with no duplication.
	hdr := "PUT /obj HTTP/1.1\r\nHost: 127.0.0.1:9\r\nContent-Length: 70000\r\nConnection: close\r\n\r\n"
	testing.expect_value(t, len(f.out), len(hdr) + len(body))
	testing.expect_value(t, string(f.out[:len(hdr)]), hdr)
	testing.expect(t, string(f.out[len(hdr):]) == string(body))
	response_destroy(&resp)
	delete(f.out)
}

// ------------------------------------------------------------- file regions --

open_scratch :: proc(name: cstring) -> posix.FD {
	posix.mkdir(".raven", {.IRUSR, .IWUSR, .IXUSR})
	posix.mkdir(".raven/http", {.IRUSR, .IWUSR, .IXUSR})
	return posix.open(name, {.RDWR, .CREAT, .TRUNC}, {.IRUSR, .IWUSR})
}

@(test)
test_file_upload_and_download_regions :: proc(t: ^testing.T) {
	name: cstring = ".raven/http/region.bin"
	fd := open_scratch(name)
	testing.expect(t, fd >= 0)
	if fd < 0 { return }
	defer posix.unlink(name)
	defer posix.close(fd)
	data := make([]u8, 200000)
	defer delete(data)
	for i in 0 ..< len(data) { data[i] = u8(i * 31 + 5) }
	w := posix.pwrite(fd, raw_data(data), uint(len(data)), 0)
	testing.expect_value(t, int(w), len(data))

	// Upload a region larger than the scratch buffer.
	req := plain_req(.PUT)
	req.source = File_Region{fd = i32(fd), offset = 1000, length = 130000}
	m := "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"
	f := Fake{pieces = [][]u8{transmute([]u8)m}, then = .Eof, max_wr = 4096}
	resp, fail := run_fake(&f, req)
	testing.expect_value(t, fail.err, Error.None)
	hdr_end := len(f.out) - 130000
	testing.expect(t, string(f.out[hdr_end:]) == string(data[1000:131000]))
	response_destroy(&resp)
	delete(f.out)

	// Region beyond end of file is rejected before dialing.
	req.source = File_Region{fd = i32(fd), offset = 150000, length = 100000}
	f2 := Fake{then = .Eof}
	_, fail2 := run_fake(&f2, req)
	testing.expect(t, fail2.err != .None)
	testing.expect_value(t, f2.dials, 0)

	// Download into a region; neighbours stay untouched.
	for i in 0 ..< len(data) { data[i] = 0xAA }
	posix.pwrite(fd, raw_data(data), uint(len(data)), 0)
	payload := make([]u8, 100000)
	defer delete(payload)
	for i in 0 ..< len(payload) { payload[i] = u8(i) }
	wire := make([dynamic]u8)
	defer delete(wire)
	append(&wire, ..transmute([]u8)string("HTTP/1.1 200 OK\r\nContent-Length: 100000\r\n\r\n"))
	append(&wire, ..payload)
	pieces := split_every(wire[:], 7777)
	defer delete(pieces)
	Sink :: struct { region: File_Region }
	sink := Sink{File_Region{fd = i32(fd), offset = 7, length = 100000}}
	dreq := plain_req()
	dreq.user = &sink
	dreq.decide = proc(user: rawptr, h: ^Head) -> Decision {
		s := (^Sink)(user)
		return Decision{action = .File, limit = 100000, expected = u64(100000), region = s.region}
	}
	f3 := Fake{pieces = pieces, then = .Eof}
	r3, fail3 := run_fake(&f3, dreq)
	testing.expect_value(t, fail3.err, Error.None)
	testing.expect_value(t, r3.count, u64(100000))
	back := make([]u8, 100020)
	defer delete(back)
	posix.pread(fd, raw_data(back), uint(len(back)), 0)
	testing.expect(t, back[6] == 0xAA && back[100007] == 0xAA && back[100019] == 0xAA)
	testing.expect(t, string(back[7:100007]) == string(payload))
	response_destroy(&r3)
	delete(f3.out)
}

@(test)
test_expected_length_mismatch_before_delivery :: proc(t: ^testing.T) {
	m := "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabc"
	req := plain_req()
	req.decide = proc(user: rawptr, h: ^Head) -> Decision {
		return Decision{action = .Memory, limit = 100, expected = u64(4)}
	}
	f := Fake{pieces = [][]u8{transmute([]u8)m}, then = .Eof}
	_, fail := run_fake(&f, req)
	testing.expect_value(t, fail.err, Error.Length_Mismatch)
	testing.expect_value(t, fail.committed, u64(0))
	delete(f.out)
}

@(test)
test_bounds_exact_limit :: proc(t: ^testing.T) {
	m := "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nabcd"
	for cap in 3 ..= 5 {
		req := plain_req()
		req.limits.max_response = u64(cap)
		f := Fake{pieces = [][]u8{transmute([]u8)m}, then = .Eof}
		resp, fail := run_fake(&f, req)
		if cap >= 4 {
			testing.expect_value(t, fail.err, Error.None)
		} else {
			testing.expect_value(t, fail.err, Error.Limit)
		}
		response_destroy(&resp)
		delete(f.out)
	}
	// Chunk exceeding the cap is rejected before delivery.
	ch := "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n"
	req := plain_req()
	req.limits.max_response = 4
	f := Fake{pieces = [][]u8{transmute([]u8)ch}, then = .Eof}
	_, fail := run_fake(&f, req)
	testing.expect_value(t, fail.err, Error.Limit)
	testing.expect_value(t, fail.committed, u64(3))
	delete(f.out)
}

// ------------------------------------------------------------------ model --

@(test)
test_model_exhaustive_safety :: proc(t: ^testing.T) {
	// Exhaustive reachability over the finite state space, deduplicated.
	seen := make(map[Mstate]bool)
	defer delete(seen)
	frontier := make([dynamic]Mstate)
	defer delete(frontier)
	// The cap is chosen at init: zero up to the maximum are all explored.
	for cap in 0 ..= M_MAX_CAP {
		init_state := Mstate{cap = cap}
		append(&frontier, init_state)
		seen[init_state] = true
	}
	reached_fixed, reached_chunked, reached_zero_cap_done, reached_close_after_open := false, false, false, false
	for len(frontier) > 0 {
		s := pop(&frontier)
		testing.expect(t, m_safe(s), "unsafe state reachable")
		if s.phase == .Done && s.chunked { reached_chunked = true }
		if s.phase == .Done && !s.chunked && s.committed > 0 { reached_fixed = true }
		if s.phase == .Done && s.cap == 0 { reached_zero_cap_done = true }
		if s.phase == .Failed && s.opened == 1 && s.closed == 1 { reached_close_after_open = true }
		for op in Mop {
			for arg in 0 ..= M_MAX_CAP + 1 {
				for bl in ([]bool{false, true}) {
					ns, ok := m_step(s, op, arg, bl)
					if ok && ns not_in seen {
						seen[ns] = true
						append(&frontier, ns)
					}
				}
			}
		}
	}
	testing.expect(t, reached_fixed && reached_chunked && reached_zero_cap_done && reached_close_after_open)
	testing.expect(t, len(seen) < 1000000)
}

// -------------------------------------------------------- loopback sockets --

Server :: struct {
	listener: net.TCP_Socket,
	response: []u8,
	chunk:    int,
	request:  [dynamic]u8,
}

server_main :: proc(data: rawptr) {
	s := (^Server)(data)
	client, _, aerr := net.accept_tcp(s.listener)
	if aerr != nil { return }
	defer net.close(client)
	buf: [4096]u8
	for {
		n, rerr := net.recv_tcp(client, buf[:])
		if rerr != .None || n == 0 { break }
		append(&s.request, ..buf[:n])
		if len(s.request) >= 4 && string(s.request[len(s.request) - 4:]) == "\r\n\r\n" { break }
	}
	for i := 0; i < len(s.response); i += s.chunk {
		end := min(i + s.chunk, len(s.response))
		net.send_tcp(client, s.response[i:end])
	}
}

run_loopback :: proc(t: ^testing.T, listen_addr: net.Address, host_fmt: string, response: string, chunk: int) {
	lsock, lerr := net.listen_tcp(net.Endpoint{address = listen_addr, port = 0})
	if lerr != nil {
		testing.expect(t, false, "listen failed")
		return
	}
	defer net.close(lsock)
	ep, _ := net.bound_endpoint(lsock)
	srv := Server{listener = lsock, response = transmute([]u8)response, chunk = chunk}
	defer delete(srv.request)
	th := thread.create_and_start_with_data(&srv, server_main)
	defer thread.destroy(th)

	authority := fmt.tprintf(host_fmt, ep.port)
	uri := fmt.tprintf("http://%s/a//../%%2f+%%20?k=&k=2&z", authority)
	req := Request{
		method = .GET,
		uri = uri,
		headers = []Field{{"Host", authority}, {"Authorization", "AWS4 x"}, {"Range", "bytes=0-4"}},
		allow_plain = true,
		limits = default_limits(),
	}
	req.limits.request = 5e9 // 5 s
	resp, fail := perform(req)
	thread.join(th)
	testing.expect_value(t, fail.err, Error.None)
	testing.expect_value(t, string(resp.body), "hello")
	want := fmt.tprintf(
		"GET /a//../%%2f+%%20?k=&k=2&z HTTP/1.1\r\nHost: %s\r\nAuthorization: AWS4 x\r\nRange: bytes=0-4\r\nConnection: close\r\n\r\n",
		authority,
	)
	testing.expect_value(t, string(srv.request[:]), want)
	response_destroy(&resp)
}

@(test)
test_loopback_ipv4_fragmented :: proc(t: ^testing.T) {
	run_loopback(t, net.IP4_Loopback, "127.0.0.1:%d", "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello", 3)
}

@(test)
test_loopback_ipv6_chunked :: proc(t: ^testing.T) {
	run_loopback(t, net.IP6_Loopback, "[::1]:%d", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhe\r\n3\r\nllo\r\n0\r\n\r\n", 5)
}
