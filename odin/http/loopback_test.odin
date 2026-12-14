package http

// Offline integration tests over real loopback sockets. Every peer is a
// finite scripted thread bound to an ephemeral 127.0.0.1 or ::1 port and is
// joined before its test returns. No external network is used.

import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

Peer_Mode :: enum {
	Reply, // read the request, send the response, wait for the client to close
	Stall, // accept, then neither read nor write
	Hold_Open, // read the request, send the response bytes, keep the stream open
	Reset, // read the request head, then reset the connection
	Trickle, // read the request, send the response one byte at a time
}

// The peer thread never allocates: the request lands in a fixed buffer so no
// allocator crosses a thread boundary.
Peer :: struct {
	listener:      net.TCP_Socket,
	mode:          Peer_Mode,
	response:      []u8,
	chunk:         int,
	hold:          time.Duration,
	authority:     string, // owned by the test thread
	req_buf:       [65536]u8,
	req_len:       int,
	client_closed: bool, // the client closed its end before the peer gave up
}

peer_request :: proc(p: ^Peer) -> []u8 {
	return p.req_buf[:p.req_len]
}

peer_free :: proc(p: ^Peer) {
	delete(p.authority)
	p.authority = ""
}

@(private = "file")
peer_append :: proc(p: ^Peer, b: []u8) {
	n := min(len(b), len(p.req_buf) - p.req_len)
	copy(p.req_buf[p.req_len:], b[:n])
	p.req_len += n
}

@(private = "file")
find_head_end :: proc(b: []u8) -> int {
	for i in 0 ..< max(len(b) - 3, 0) {
		if b[i] == '\r' && b[i + 1] == '\n' && b[i + 2] == '\r' && b[i + 3] == '\n' { return i }
	}
	return -1
}

@(private = "file")
request_content_length :: proc(head: string) -> int {
	i := strings.index(head, "Content-Length: ")
	if i < 0 { return 0 }
	rest := head[i + len("Content-Length: "):]
	if end := strings.index(rest, "\r\n"); end >= 0 { rest = rest[:end] }
	n, ok := strconv.parse_int(rest, 10)
	if !ok { return 0 }
	return n
}

@(private = "file")
peer_read_request :: proc(p: ^Peer, c: net.TCP_Socket, head_only: bool) {
	net.set_option(c, .Receive_Timeout, 5 * time.Second)
	buf: [8192]u8
	head_end := -1
	for head_end < 0 {
		n, e := net.recv_tcp(c, buf[:])
		if e != .None || n == 0 { return }
		peer_append(p, buf[:n])
		head_end = find_head_end(peer_request(p))
	}
	if head_only { return }
	want := request_content_length(string(peer_request(p)[:head_end]))
	have := p.req_len - (head_end + 4)
	for have < want {
		n, e := net.recv_tcp(c, buf[:])
		if e != .None || n == 0 { return }
		peer_append(p, buf[:n])
		have += n
	}
}

@(private = "file")
peer_main :: proc(data: rawptr) {
	p := (^Peer)(data)
	client, _, aerr := net.accept_tcp(p.listener)
	if aerr != nil { return }
	defer net.close(client)
	if p.mode == .Stall {
		time.sleep(p.hold)
		return
	}
	peer_read_request(p, client, p.mode == .Reset)
	switch p.mode {
	case .Reset:
		// SO_LINGER with a zero timeout turns close into a TCP reset.
		net.set_option(client, .Linger, time.Duration(0))
	case .Trickle:
		for i in 0 ..< len(p.response) {
			if _, e := net.send_tcp(client, p.response[i:i + 1]); e != .None { return }
			time.sleep(30 * time.Millisecond)
		}
	case .Reply, .Hold_Open:
		for i := 0; i < len(p.response); i += p.chunk {
			end := min(i + p.chunk, len(p.response))
			net.send_tcp(client, p.response[i:end])
		}
		// Wait for the client to close; a prompt EOF proves the descriptor
		// was released and nothing kept the stream alive.
		net.set_option(client, .Receive_Timeout, p.hold)
		tmp: [16]u8
		n, e := net.recv_tcp(client, tmp[:])
		p.client_closed = (e == .None && n == 0) || e == .Connection_Closed
	case .Stall:
	}
}

// Runs one perform() against a fresh listener and the scripted peer. The
// caller destroys `resp` and calls peer_free.
loopback_exchange :: proc(
	p: ^Peer,
	method: Method,
	path: string,
	extra: []Field,
	body: []u8,
	limits: Limits,
	v6 := false,
) -> (
	resp: Response,
	fail: Failure,
	elapsed: time.Duration,
	ok: bool,
) {
	addr: net.Address = net.IP4_Loopback
	if v6 { addr = net.IP6_Loopback }
	lsock, lerr := net.listen_tcp(net.Endpoint{address = addr, port = 0})
	if lerr != nil { return {}, {}, 0, false }
	defer net.close(lsock)
	ep, _ := net.bound_endpoint(lsock)
	p.listener = lsock
	if p.chunk <= 0 { p.chunk = max(len(p.response), 1) }
	if p.hold <= 0 { p.hold = 1 * time.Second }
	if v6 {
		p.authority = fmt.aprintf("[::1]:%d", ep.port)
	} else {
		p.authority = fmt.aprintf("127.0.0.1:%d", ep.port)
	}
	th := thread.create_and_start_with_data(p, peer_main)
	defer thread.destroy(th)

	hdrs := make([dynamic]Field, context.temp_allocator)
	append(&hdrs, Field{"Host", p.authority})
	append(&hdrs, ..extra)
	req := Request{
		method      = method,
		uri         = fmt.tprintf("http://%s%s", p.authority, path),
		headers     = hdrs[:],
		allow_plain = true,
		limits      = limits,
	}
	if body != nil { req.source = body }
	started := time.tick_now()
	resp, fail = perform(req)
	elapsed = time.tick_since(started)
	thread.join(th)
	return resp, fail, elapsed, true
}

loop_limits :: proc(request, idle: time.Duration) -> Limits {
	l := default_limits()
	l.request = request
	l.idle = idle
	return l
}

// ---------------------------------------------------------- success paths --

@(test)
test_loopback_empty_put :: proc(t: ^testing.T) {
	p := Peer{mode = .Reply, response = transmute([]u8)string(OK_EMPTY)}
	resp, fail, _, ok := loopback_exchange(&p, .PUT, "/k", nil, nil, loop_limits(5 * time.Second, 0))
	defer peer_free(&p)
	defer response_destroy(&resp)
	testing.expect(t, ok)
	testing.expect_value(t, fail.err, Error.None)
	testing.expect(t, resp.body == nil)
	want := fmt.tprintf("PUT /k HTTP/1.1\r\nHost: %s\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", p.authority)
	testing.expect_value(t, string(peer_request(&p)), want)
	testing.expect(t, p.client_closed)
}

@(test)
test_loopback_binary_put_and_get :: proc(t: ^testing.T) {
	data := make([]u8, 256)
	defer delete(data)
	for i in 0 ..< 256 { data[i] = u8(i) } // every byte value, including NUL, CR, LF

	// Binary upload: bytes arrive exactly once, after the head.
	p := Peer{mode = .Reply, response = transmute([]u8)string(OK_EMPTY), chunk = 5}
	resp, fail, _, ok := loopback_exchange(&p, .PUT, "/bin", nil, data, loop_limits(5 * time.Second, 0))
	defer peer_free(&p)
	defer response_destroy(&resp)
	testing.expect(t, ok)
	testing.expect_value(t, fail.err, Error.None)
	got := peer_request(&p)
	testing.expect(t, len(got) > 256)
	testing.expect(t, string(got[len(got) - 256:]) == string(data))
	testing.expect(t, strings.contains(string(got), "Content-Length: 256\r\n"))

	// Binary download of the same bytes.
	wire := make([dynamic]u8)
	defer delete(wire)
	append(&wire, ..transmute([]u8)string("HTTP/1.1 200 OK\r\nContent-Length: 256\r\n\r\n"))
	append(&wire, ..data)
	p2 := Peer{mode = .Reply, response = wire[:], chunk = 3}
	resp2, fail2, _, ok2 := loopback_exchange(&p2, .GET, "/bin", nil, nil, loop_limits(5 * time.Second, 0))
	defer peer_free(&p2)
	defer response_destroy(&resp2)
	testing.expect(t, ok2)
	testing.expect_value(t, fail2.err, Error.None)
	testing.expect(t, string(resp2.body) == string(data))
}

@(test)
test_loopback_interim_then_partial_with_duplicate_etag :: proc(t: ^testing.T) {
	wire := "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 206 Partial Content\r\nETag: \"a\"\r\nETag: \"b\"\r\nContent-Range: bytes 0-2/10\r\nContent-Length: 3\r\n\r\nabc"
	p := Peer{mode = .Reply, response = transmute([]u8)wire, chunk = 7}
	resp, fail, _, ok := loopback_exchange(&p, .GET, "/o", []Field{{"Range", "bytes=0-2"}}, nil, loop_limits(5 * time.Second, 0))
	defer peer_free(&p)
	defer response_destroy(&resp)
	testing.expect(t, ok)
	testing.expect_value(t, fail.err, Error.None)
	testing.expect_value(t, resp.head.status, 206)
	testing.expect_value(t, head_count(&resp.head, "etag"), 2) // the caller can reject duplicates
	testing.expect_value(t, string(resp.body), "abc")
}

@(test)
test_loopback_http_outcomes_are_single_attempt_responses :: proc(t: ^testing.T) {
	xml := "<Error>denied</Err>"
	msgs := []string{
		"HTTP/1.1 301 Moved\r\nLocation: http://127.0.0.1:1/x\r\nContent-Length: 0\r\n\r\n",
		fmt.tprintf("HTTP/1.1 403 Forbidden\r\nContent-Length: %d\r\n\r\n%s", len(xml), xml),
		"HTTP/1.1 429 Slow Down\r\nRetry-After: 1\r\nContent-Length: 0\r\n\r\n",
	}
	want := []int{301, 403, 429}
	for m, i in msgs {
		// One listener accepts exactly one connection: a redirect or a retry
		// would fail to connect.
		p := Peer{mode = .Reply, response = transmute([]u8)m, chunk = 11}
		resp, fail, _, ok := loopback_exchange(&p, .GET, "/o", nil, nil, loop_limits(5 * time.Second, 0))
		testing.expect(t, ok)
		testing.expect_value(t, fail.err, Error.None)
		testing.expect_value(t, resp.head.status, want[i])
		if want[i] == 403 { testing.expect_value(t, string(resp.body), xml) }
		response_destroy(&resp)
		peer_free(&p)
	}
}

// ------------------------------------------------- deadlines on real sockets --

@(test)
test_loopback_head_stall_times_out :: proc(t: ^testing.T) {
	p := Peer{mode = .Stall, hold = 800 * time.Millisecond}
	resp, fail, elapsed, ok := loopback_exchange(&p, .GET, "/o", nil, nil, loop_limits(200 * time.Millisecond, 0))
	defer peer_free(&p)
	defer response_destroy(&resp)
	testing.expect(t, ok)
	// macOS reports an expired SO_RCVTIMEO as EAGAIN; it must still be a timeout.
	testing.expect_value(t, fail.err, Error.Timeout)
	testing.expect_value(t, fail.phase, Phase.Head)
	testing.expect(t, elapsed >= 150 * time.Millisecond && elapsed < 3 * time.Second)
}

@(test)
test_loopback_body_stall_times_out_after_prefix :: proc(t: ^testing.T) {
	wire := "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc"
	p := Peer{mode = .Hold_Open, response = transmute([]u8)wire, hold = 800 * time.Millisecond}
	resp, fail, elapsed, ok := loopback_exchange(&p, .GET, "/o", nil, nil, loop_limits(5 * time.Second, 200 * time.Millisecond))
	defer peer_free(&p)
	defer response_destroy(&resp)
	testing.expect(t, ok)
	testing.expect_value(t, fail.err, Error.Timeout)
	testing.expect_value(t, fail.phase, Phase.Body)
	testing.expect_value(t, fail.committed, u64(3))
	testing.expect(t, elapsed < 3 * time.Second)
	testing.expect(t, p.client_closed)
}

@(test)
test_loopback_trailer_stall_times_out :: proc(t: ^testing.T) {
	wire := "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n"
	p := Peer{mode = .Hold_Open, response = transmute([]u8)wire, hold = 800 * time.Millisecond}
	resp, fail, elapsed, ok := loopback_exchange(&p, .GET, "/o", nil, nil, loop_limits(5 * time.Second, 200 * time.Millisecond))
	defer peer_free(&p)
	defer response_destroy(&resp)
	testing.expect(t, ok)
	testing.expect_value(t, fail.err, Error.Timeout)
	testing.expect_value(t, fail.phase, Phase.Body)
	testing.expect_value(t, fail.committed, u64(3))
	testing.expect(t, elapsed < 3 * time.Second)
}

@(test)
test_loopback_upload_stall_times_out :: proc(t: ^testing.T) {
	body := make([]u8, 32 * 1024 * 1024) // larger than any loopback socket buffering
	defer delete(body)
	p := Peer{mode = .Stall, hold = 1500 * time.Millisecond}
	lim := loop_limits(300 * time.Millisecond, 0)
	lim.max_upload = 64 * 1024 * 1024
	resp, fail, elapsed, ok := loopback_exchange(&p, .PUT, "/big", nil, body, lim)
	defer peer_free(&p)
	defer response_destroy(&resp)
	testing.expect(t, ok)
	testing.expect_value(t, fail.err, Error.Timeout)
	testing.expect_value(t, fail.phase, Phase.Send)
	testing.expect(t, elapsed < 3 * time.Second)
}

@(test)
test_loopback_head_trickle_is_bounded_by_request_deadline :: proc(t: ^testing.T) {
	// One byte every 30 ms never trips a socket timeout, only the deadline.
	wire := "HTTP/1.1 200 OK\r\nX-Slow: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\r\n"
	p := Peer{mode = .Trickle, response = transmute([]u8)wire}
	resp, fail, elapsed, ok := loopback_exchange(&p, .GET, "/o", nil, nil, loop_limits(300 * time.Millisecond, 0))
	defer peer_free(&p)
	defer response_destroy(&resp)
	testing.expect(t, ok)
	testing.expect_value(t, fail.err, Error.Timeout)
	testing.expect_value(t, fail.phase, Phase.Head)
	testing.expect(t, elapsed >= 250 * time.Millisecond && elapsed < 2 * time.Second)
}

@(test)
test_loopback_peer_resets_do_not_kill_the_process :: proc(t: ^testing.T) {
	// A write to a reset peer must surface as an error, never SIGPIPE.
	for _ in 0 ..< 12 {
		p := Peer{mode = .Reset}
		resp, fail, _, ok := loopback_exchange(&p, .GET, "/o", nil, nil, loop_limits(5 * time.Second, 0))
		testing.expect(t, ok)
		testing.expect(t, fail.err == .Socket_Io || fail.err == .Truncated, fmt.tprintf("got %v", fail.err))
		response_destroy(&resp)
		peer_free(&p)
	}
	body := make([]u8, 3 * 1024 * 1024)
	defer delete(body)
	for _ in 0 ..< 4 {
		p := Peer{mode = .Reset}
		resp, fail, _, ok := loopback_exchange(&p, .PUT, "/big", nil, body, loop_limits(5 * time.Second, 0))
		testing.expect(t, ok)
		testing.expect(t, fail.err == .Socket_Io || fail.err == .Truncated, fmt.tprintf("got %v", fail.err))
		response_destroy(&resp)
		peer_free(&p)
	}
}

@(test)
test_loopback_connect_refused_is_a_connect_error :: proc(t: ^testing.T) {
	lsock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	if lerr != nil { return }
	ep, _ := net.bound_endpoint(lsock)
	net.close(lsock) // nothing listens on the port any more
	authority := fmt.tprintf("127.0.0.1:%d", ep.port)
	req := Request{
		method      = .GET,
		uri         = fmt.tprintf("http://%s/o", authority),
		headers     = []Field{{"Host", authority}},
		allow_plain = true,
		limits      = default_limits(),
	}
	resp, fail := perform(req)
	defer response_destroy(&resp)
	testing.expect_value(t, fail.err, Error.Connect)
	testing.expect_value(t, fail.phase, Phase.Dial)
}

@(test)
test_dial_refuses_plaintext_dns_and_non_loopback :: proc(t: ^testing.T) {
	dns := Target{tls = false, kind = .Dns, loopback = true, host = "localhost", port = 80}
	_, e1, _ := net_dial(nil, &dns, default_limits())
	testing.expect_value(t, e1, Error.Policy_Denied)
	remote := Target{tls = false, kind = .Ip4, ip4 = {8, 8, 8, 8}, loopback = false, host = "8.8.8.8", port = 80}
	_, e2, _ := net_dial(nil, &remote, default_limits())
	testing.expect_value(t, e2, Error.Policy_Denied)
}

// ------------------------------------------------- deadline guard lifecycle --

@(private = "file")
connected_pair :: proc(t: ^testing.T) -> (client, server, listener: net.TCP_Socket, ok: bool) {
	lsock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if lerr != nil { return }
	ep, _ := net.bound_endpoint(lsock)
	c, derr := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = ep.port})
	if derr != nil {
		net.close(lsock)
		return
	}
	s, _, aerr := net.accept_tcp(lsock)
	if aerr != nil {
		net.close(c)
		net.close(lsock)
		return
	}
	return c, s, lsock, true
}

@(test)
test_guard_shutdown_interrupts_blocked_recv :: proc(t: ^testing.T) {
	c, s, l, ok := connected_pair(t)
	testing.expect(t, ok)
	if !ok { return }
	defer net.close(l)
	defer net.close(s)
	defer net.close(c)
	g: Guard
	guard_start(&g, c, time.tick_now()._nsec + i64(150 * time.Millisecond))
	started := time.tick_now()
	buf: [16]u8
	n, _ := net.recv_tcp(c, buf[:]) // the peer is silent; only the guard can end this
	elapsed := time.tick_since(started)
	testing.expect_value(t, n, 0)
	testing.expect(t, elapsed >= 100 * time.Millisecond && elapsed < 3 * time.Second)
	testing.expect(t, guard_fired(&g))
	guard_stop(&g)
	testing.expect(t, g.th == nil)
}

@(test)
test_guard_cancel_and_join_before_close :: proc(t: ^testing.T) {
	c, s, l, ok := connected_pair(t)
	testing.expect(t, ok)
	if !ok { return }
	defer net.close(l)
	defer net.close(s)
	defer net.close(c)
	// Many start/cancel cycles: none fires, each joins promptly, and a second
	// stop is a no-op, so no helper thread can touch a recycled descriptor.
	started := time.tick_now()
	for _ in 0 ..< 25 {
		g: Guard
		guard_start(&g, c, time.tick_now()._nsec + i64(30 * time.Second))
		guard_stop(&g)
		testing.expect(t, g.th == nil)
		testing.expect(t, !guard_fired(&g))
		guard_stop(&g)
	}
	testing.expect(t, time.tick_since(started) < 5 * time.Second)
	// The socket is still usable: nothing shut it down.
	_, serr := net.send_tcp(c, []u8{1})
	testing.expect(t, serr == .None)
}

@(test)
test_tiny_timeout_is_not_zero :: proc(t: ^testing.T) {
	c, s, l, ok := connected_pair(t)
	testing.expect(t, ok)
	if !ok { return }
	defer net.close(l)
	defer net.close(s)
	// A positive sub-microsecond budget must not disable the timeout.
	conn := Tcp_Conn{sock = c, allocator = context.allocator}
	defer net.close(c)
	testing.expect(t, tcp_set_timeout(&conn, 500 * time.Nanosecond))
	guard_start(&conn.guard, c, time.tick_now()._nsec + i64(2 * time.Second)) // safety net
	buf: [8]u8
	n, st := tcp_read(&conn, buf[:])
	guarded := guard_fired(&conn.guard)
	guard_stop(&conn.guard)
	testing.expect_value(t, n, 0)
	testing.expect_value(t, st, Io_Status.Timeout)
	testing.expect(t, !guarded)
	testing.expect(t, !tcp_set_timeout(&conn, 0))
	testing.expect(t, !tcp_set_timeout(&conn, -1))
}
