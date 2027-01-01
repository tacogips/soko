#+build darwin
#+test
package s3

import "core:fmt"
import "core:mem"
import "core:net"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/darwin"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import "../s3xml"
import "../../vendor/odin-http-client/odin/http"

foreign import listener_libsystem "system:System.framework"

@(private = "file")
CANCEL_CREATED :: `<InitiateMultipartUploadResult><Bucket>example-bucket</Bucket><Key>k</Key><UploadId>u</UploadId></InitiateMultipartUploadResult>`

@(private = "file")
CONNECT_WAIT :: #config(HTTP_CONNECT_WAIT_FIXTURE, false)

@(private = "file")
LISTENER_FLAVOR :: 3 // PROC_PIDFDSOCKETINFO
@(private = "file")
LISTENER_SIZE :: 792
@(private = "file")
LISTENER_TYPE_AT :: 176
@(private = "file")
LISTENER_PROTOCOL_AT :: 180
@(private = "file")
LISTENER_FAMILY_AT :: 184
@(private = "file")
LISTENER_OPTIONS_AT :: 188
@(private = "file")
LISTENER_QLIMIT_AT :: 198
@(private = "file")
LISTENER_KIND_AT :: 256
@(private = "file")
LISTENER_STATE_AT :: 344
@(private = "file")
LISTENER_TYPE :: 1 // SOCK_STREAM
@(private = "file")
LISTENER_PROTOCOL :: 6 // IPPROTO_TCP
@(private = "file")
LISTENER_FAMILY :: 2 // AF_INET
@(private = "file")
LISTENER_OPTION :: 2 // SO_ACCEPTCONN
@(private = "file")
LISTENER_KIND :: 2 // SOCKINFO_TCP
@(private = "file")
LISTENER_STATE :: 1 // TSI_S_LISTEN

// Fields of struct socket_fdinfo used by the listener check.
@(private = "file")
Listener_Info :: struct #align(8) {
	before_type: [LISTENER_TYPE_AT]u8,
	type, protocol, family: i32,
	options: i16,
	before_qlimit: [LISTENER_QLIMIT_AT - LISTENER_OPTIONS_AT - 2]u8,
	qlimit: i16,
	before_kind: [LISTENER_KIND_AT - LISTENER_QLIMIT_AT - 2]u8,
	kind: i32,
	before_state: [LISTENER_STATE_AT - LISTENER_KIND_AT - 4]u8,
	state: i32,
	rest: [LISTENER_SIZE - LISTENER_STATE_AT - 4]u8,
}
#assert(size_of(Listener_Info) == LISTENER_SIZE)
#assert(offset_of(Listener_Info, type) == LISTENER_TYPE_AT)
#assert(offset_of(Listener_Info, protocol) == LISTENER_PROTOCOL_AT)
#assert(offset_of(Listener_Info, family) == LISTENER_FAMILY_AT)
#assert(offset_of(Listener_Info, options) == LISTENER_OPTIONS_AT)
#assert(offset_of(Listener_Info, qlimit) == LISTENER_QLIMIT_AT)
#assert(offset_of(Listener_Info, kind) == LISTENER_KIND_AT)
#assert(offset_of(Listener_Info, state) == LISTENER_STATE_AT)

@(default_calling_convention = "c")
foreign listener_libsystem {
	@(private = "file")
	proc_pidfdinfo :: proc(pid, fd, flavor: i32, buffer: rawptr, size: i32) -> i32 ---
}

@(private = "file")
listener_record_ok :: proc(info: Listener_Info, n: i32) -> bool {
	return n == size_of(Listener_Info) &&
		info.family == LISTENER_FAMILY && info.type == LISTENER_TYPE && info.protocol == LISTENER_PROTOCOL &&
		info.kind == LISTENER_KIND && info.options & LISTENER_OPTION != 0 &&
		info.state == LISTENER_STATE && info.qlimit > 0
}

@(private = "file")
still_listening :: proc(fd: posix.FD) -> bool {
	info: Listener_Info
	n := proc_pidfdinfo(i32(posix.getpid()), i32(fd), LISTENER_FLAVOR, &info, size_of(info))
	return listener_record_ok(info, n)
}

// Loopback peer: one thread, one poll loop, one request for each connection.
@(private = "file")
Peer_Mode :: enum { Backlog, Handshake, Busy, Part, Complete, List, Create, Single, Upload_Part, Abort_Limit, Connect_Wait }

@(private = "file")
Backlog_Dial :: enum { Idle, In_Transport, Returned, Fallback }

@(private = "file")
Connect_Wait_Observation :: struct {
	begun: int, // atomic, the peer requests the signal after the third wait starts
	min_ms, max_ms: i32,
	after_asked: int,
	fd: posix.FD,
	bad_fd: bool,
	kernel_ready_at: int,
	kernel_ready: posix.pollfd,
	forwarded_signal: bool,
	dispatches, closes: int,
	dispatch_errno: posix.Errno,
}

@(private = "file")
Peer :: struct {
	mode:     Peer_Mode,
	listener: net.TCP_Socket,
	signal:   ^Cancel, // lifetime: the test owns it and joins the peer first
	stop:     bool, // atomic
	at:       i64, // when the signal was requested, read after join
	accepted, heads, gets, parts, posts, deletes: int, // read after the join
	waiting:  bool, // atomic: client entered retry sleep
	creates: int, // read after join
	asked:     bool, // atomic: the backlog or connect-wait peer has called cancel_request
	dial:      Backlog_Dial, // atomic: transport return and fallback compete for In_Transport
	entered:   i64, // atomic: first transport entry tick
	view:      ^Client, // borrowed by the transport through the call
	entries:   int, // request thread only
	returned:  i64, // request thread only: first raw transport return tick
	raw:       http.Failure, // request thread only: first raw transport failure
	wait_timed_out: bool, // request thread only
	connect_wait: Connect_Wait_Observation, // only begun is read by the peer
}

@(private = "file")
Peer_Job :: struct { p: ^Peer } // lifetime: cancel_case joins before its frame ends

@(private = "file")
Line :: struct { sock: net.TCP_Socket, buf: [4096]u8, n: int, quiet: bool, open: bool }

@(private = "file")
ask :: proc(p: ^Peer) { // lifetime: the test owns the peer through the join
	if p.at != 0 { return }
	p.at = time.tick_now()._nsec
	cancel_request(p.signal)
}

@(private = "file")
answer :: proc(p: ^Peer, l: ^Line) { // lifetime: the test owns p and peer_run owns l
	text := string(l.buf[:l.n])
	say :: proc(l: ^Line, status: string, head: string, body: string, length: Maybe(int) = nil) {
		// lifetime: peer_run owns l
		b: [2048]u8
		out := "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n"
		if status != "204 No Content" {
			out = fmt.bprintf(b[:], "HTTP/1.1 %s\r\n%sContent-Length: %d\r\nConnection: close\r\n\r\n%s",
				status, head, length.? or_else len(body), body)
		}
		for rest := transmute([]u8)out; len(rest) > 0; {
			n, e := net.send_tcp(l.sock, rest)
			if e != nil || n <= 0 { break }
			rest = rest[n:]
		}
		net.close(l.sock)
		l.open = false
	}
	switch {
	case strings.has_prefix(text, "HEAD"):
		p.heads += 1
		if p.mode == .Busy {
			say(l, "503 Busy", "", "")
			return
		}
		say(l, "200 OK", "ETag: \"v1\"\r\n", "", 300)
	case strings.has_prefix(text, "GET"):
		p.gets += 1
		if p.mode == .List && p.gets == 1 {
			say(l, "200 OK", "", `<ListBucketResult><Name>example-bucket</Name><KeyCount>1</KeyCount><MaxKeys>1000</MaxKeys><IsTruncated>true</IsTruncated><NextContinuationToken>t</NextContinuationToken><Contents><Key>k</Key><LastModified>2026-01-01T00:00:00Z</LastModified><ETag>"v1"</ETag><Size>1</Size></Contents></ListBucketResult>`)
			return
		}
		l.quiet = true
		if p.mode == .List || p.gets == 2 { ask(p) }
	case strings.has_prefix(text, "POST") && strings.contains(text, "uploads="):
		p.creates += 1
		if p.mode == .Create { l.quiet = true; ask(p); return }
		say(l, "200 OK", "", CANCEL_CREATED)
	case strings.has_prefix(text, "PUT"):
		p.parts += 1
		if p.mode == .Single || p.mode == .Upload_Part { l.quiet = true; ask(p); return }
		say(l, "200 OK", "ETag: \"e\"\r\n", "")
	case strings.has_prefix(text, "POST"):
		p.posts += 1
		l.quiet = true
		ask(p)
	case strings.has_prefix(text, "DELETE"):
		p.deletes += 1
		if p.mode == .Abort_Limit { l.quiet = true; return }
		say(l, "204 No Content", "", "")
	}
}

@(private = "file")
header_body_length :: proc(head: string) -> int {
	rest := head
	for line in strings.split_iterator(&rest, "\r\n") {
		name, colon, value := strings.partition(line, ":")
		if colon == "" || !strings.equal_fold(name, "content-length") { continue }
		n, ok := parse_u64_dec(trim_ows(value))
		if ok && n <= 4096 { return int(n) }
		return max(int)
	}
	return 0
}

@(private = "file")
peer_run :: proc(j: Peer_Job) {
	p := j.p
	if p.mode == .Backlog {
		for !sync.atomic_load(&p.stop) {
			if sync.atomic_load(&p.waiting) { break }
			tick := sync.atomic_load(&p.entered)
			if tick != 0 && time.tick_since(time.Tick{_nsec = tick}) >= 50 * time.Millisecond {
				if _, won := sync.atomic_compare_exchange_strong(&p.dial, .In_Transport, .Fallback); won { break }
			}
			time.sleep(time.Millisecond)
		}
		if !sync.atomic_load(&p.stop) {
			ask(p)
			sync.atomic_store(&p.asked, true)
		}
		return
	}
	if p.mode == .Connect_Wait {
		for !sync.atomic_load(&p.stop) {
			if sync.atomic_load(&p.connect_wait.begun) >= 3 { break }
			time.sleep(time.Millisecond)
		}
		if !sync.atomic_load(&p.stop) {
			ask(p)
			sync.atomic_store(&p.asked, true)
		}
		return
	}
	lines: [16]Line
	defer for l in lines { if l.open { net.close(l.sock) } }
	for !sync.atomic_load(&p.stop) {
		if p.mode == .Busy && sync.atomic_load(&p.waiting) { ask(p) }
		fds: [17]posix.pollfd
		at: [17]int
		fds[0] = {fd = posix.FD(p.listener), events = {.IN}}
		n := 1
		for l, i in lines { if l.open { fds[n], at[n] = {fd = posix.FD(l.sock), events = {.IN}}, i; n += 1 } }
		if posix.poll(&fds[0], posix.nfds_t(n), 5) <= 0 { continue }
		for k in 1 ..< n {
			if fds[k].revents == {} { continue }
			l := &lines[at[k]]
			got, e := net.recv_tcp(l.sock, l.buf[l.n:] if !l.quiet else l.buf[:])
			if e != nil || got <= 0 { net.close(l.sock); l.open = false; continue }
			if l.quiet { continue }
			l.n += got
			if p.mode == .Handshake { l.quiet = true; ask(p); continue }
			text := string(l.buf[:l.n])
			end := strings.index(text, "\r\n\r\n")
			if end < 0 { continue }
			want := header_body_length(text[:end])
			if want <= l.n - (end + 4) { answer(p, l) }
		}
		if fds[0].revents != {} {
			s, _, e := net.accept_tcp(p.listener)
			if e == nil {
				p.accepted += 1
				placed := false
				for &l in lines {
					if !l.open {
						l.sock, l.n, l.quiet, l.open = s, 0, false, true
						placed = true
						break
					}
				}
				if !placed { net.close(s) }
			}
		}
	}
}

// For Busy, start the signal only after run has received the 503 and elected to wait.
// Connect_Wait records a retry sleep as a test failure.
@(private = "file")
peer_wait :: proc(user: rawptr, ms: u64) {
	p := (^Peer)(user) // lifetime: cancel_case owns the peer until the client returns
	sync.atomic_store(&p.waiting, true)
	time.sleep(time.Duration(ms) * time.Millisecond)
}

@(private = "file")
backlog_transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	p := (^Peer)(user) // lifetime: cancel_case owns p and its view through the call
	p.entries += 1
	first := p.entries == 1
	if first {
		sync.atomic_store(&p.dial, Backlog_Dial.In_Transport)
		sync.atomic_store(&p.entered, time.tick_now()._nsec)
	}
	resp, failure := client_transport(p.view, req, allocator)
	if first {
		p.returned = time.tick_now()._nsec
		_, _ = sync.atomic_compare_exchange_strong(&p.dial, .In_Transport, .Returned)
		p.raw = failure
	}
	return resp, failure
}

@(private = "file")
backlog_wait :: proc(user: rawptr, ms: u64) {
	p := (^Peer)(user) // lifetime: cancel_case owns p until the call and peer finish
	if !sync.atomic_load(&p.waiting) {
		start := time.tick_now()
		sync.atomic_store(&p.waiting, true)
		for !sync.atomic_load(&p.asked) && time.tick_since(start) < time.Second {
			time.sleep(time.Millisecond)
		}
		if sync.atomic_load(&p.asked) { return }
		p.wait_timed_out = true
	}
	time.sleep(time.Duration(ms) * time.Millisecond)
}

when CONNECT_WAIT {
	@(private = "file")
	connect_wait_poll :: proc(user: rawptr, pfd: posix.pollfd, ms: i32) -> i32 {
		p := (^Peer)(user) // lifetime: cancel_case owns p through the transport and peer join
		w := &p.connect_wait
		after_asked := sync.atomic_load(&p.asked)
		wait := sync.atomic_load(&w.begun) + 1
		w.min_ms = ms if wait == 1 else min(w.min_ms, ms)
		w.max_ms = ms if wait == 1 else max(w.max_ms, ms)
		if after_asked { w.after_asked += 1 }
		sync.atomic_store(&w.begun, wait)

		if wait == 1 { w.fd = pfd.fd }
		flags := posix.fcntl(pfd.fd, .GETFL, 0)
		if pfd.fd != w.fd || flags < 0 || .NONBLOCK not_in transmute(posix.O_Flags)flags {
			w.bad_fd = true
		}
		probe := pfd
		if posix.poll(&probe, 1, 0) > 0 && w.kernel_ready_at == 0 {
			w.kernel_ready_at = wait
			w.kernel_ready = probe
		}
		time.sleep(time.Duration(ms) * time.Millisecond)
		return 0
	}
}

@(private = "file")
connect_wait_transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	when CONNECT_WAIT {
		p := (^Peer)(user) // lifetime: cancel_case owns p and the signal through the call
		p.entries += 1
		sync.atomic_store(&p.entered, time.tick_now()._nsec)
		p.connect_wait.forwarded_signal = req.limits.cancel == p.signal
		w := http.Connect_Wait{user = p, poll = connect_wait_poll}
		resp, failure := http.perform_connect_wait_fixture(req, &w, allocator)
		p.returned = time.tick_now()._nsec
		p.raw = failure
		p.connect_wait.dispatches, p.connect_wait.dispatch_errno, p.connect_wait.closes = w.dispatches, w.dispatch_errno, w.closes
		return resp, failure
	} else {
		return {}, {err = .Invalid_Input, phase = .Validate}
	}
}

@(private = "file")
backlog_fill :: proc(t: ^testing.T, fill: ^[16]net.Any_Socket, port: int) -> bool {
	addr := posix.sockaddr_in{
		sin_len = size_of(posix.sockaddr_in), sin_family = .INET,
		sin_port = u16be(port), sin_addr = transmute(posix.in_addr)net.IP4_Loopback,
	}
	for &slot, i in fill^ {
		s, socket_error := net.create_socket(.IP4, .TCP)
		if !testing.expect(t, socket_error == nil) { return false }
		slot = s
		if !testing.expect(t, net.set_blocking(s, false) == nil) { return false }
		result := posix.connect(posix.FD(s.(net.TCP_Socket)), (^posix.sockaddr)(&addr), size_of(addr))
		connect_errno: posix.Errno
		if result != .OK { connect_errno = posix.errno() }
		if !testing.expectf(t, result == .OK || connect_errno == .EINPROGRESS,
			"backlog filler %d: connect returned %v (errno %v)", i, result, connect_errno) {
			return false
		}
		time.sleep(5 * time.Millisecond)
	}
	// These later observations are diagnostic. A kernel can reset the queued connects.
	opened, closed, pending, unknown := 0, 0, 0, 0
	for s in fill^ {
		fd := posix.pollfd{fd = posix.FD(s.(net.TCP_Socket)), events = {.OUT}}
		switch posix.poll(&fd, 1, 0) {
		case 0:
			pending += 1
		case 1:
			if .NVAL in fd.revents {
				unknown += 1
			} else if .HUP in fd.revents || .ERR in fd.revents {
				closed += 1
			} else if .OUT in fd.revents {
				socket_error: i32
				length := posix.socklen_t(size_of(socket_error))
				if posix.getsockopt(fd.fd, posix.SOL_SOCKET, .ERROR, &socket_error, &length) != .OK {
					unknown += 1
				} else if socket_error != 0 {
					closed += 1
				} else {
					opened += 1
				}
			} else {
				unknown += 1
			}
		case:
			unknown += 1
		}
	}
	fmt.eprintf("backlog fillers: %d open, %d closed, %d pending, %d unknown\n", opened, closed, pending, unknown)
	return true
}

@(private = "file")
backlog_verdict :: proc(t: ^testing.T, p: ^Peer, ep: net.Endpoint, end: time.Tick, without_signal: bool) {
	testing.expect(t, still_listening(posix.FD(p.listener)), "backlog listener must still be listening")
	bound, err := net.bound_endpoint(p.listener)
	testing.expect(t, err == nil && bound == ep, "backlog listener must keep its loopback endpoint")
	testing.expect_value(t, p.accepted, 0)
	testing.expect_value(t, p.entries, 1)
	entered := sync.atomic_load(&p.entered)
	testing.expect(t, entered != 0 && entered <= p.returned && p.returned <= end._nsec)
	raw := p.raw
	if !testing.expectf(t, raw.phase == .Dial && raw.status == 0 && raw.committed == 0, "raw backlog result: %v", raw) {
		return
	}
	waiting := sync.atomic_load(&p.waiting)
	asked := sync.atomic_load(&p.asked)
	if without_signal {
		testing.expect(t, !waiting && !asked && p.at == 0 && !cancel_requested(p.signal))
		testing.expectf(t, raw.err == .Connect || raw.err == .Timeout, "raw backlog result without a signal: %v", raw)
		fmt.eprintf("backlog without a signal: %v\n", raw)
		return
	}

	testing.expect(t, asked && cancel_requested(p.signal) && p.at >= entered, "backlog peer must request the signal")
	testing.expect(t, !p.wait_timed_out, "backlog peer must request the signal within the retry hook's wait")
	fallback := sync.atomic_load(&p.dial) == .Fallback
	switch {
	case raw.err == .Connect && waiting:
		fmt.eprintln("backlog: connect failed, cancelled in the retry wait")
	case raw.err == .Connect && !waiting && fallback && p.returned <= p.at && p.at <= end._nsec:
		// The fallback won arbitration but was delayed until after the raw return.
		fmt.eprintln("backlog: connect failed, cancelled before the retry wait")
	case raw.err == .Cancelled && !waiting && fallback && p.at <= p.returned:
		fmt.eprintln("backlog: cancelled during the dial")
	case:
		testing.expectf(t, false, "unexpected raw backlog result %v (retry wait entered: %v)", raw, waiting)
	}
}

@(private = "file")
connect_wait_verdict :: proc(t: ^testing.T, p: ^Peer, ep: net.Endpoint, end: time.Tick, without_signal: bool) {
	testing.expect(t, still_listening(posix.FD(p.listener)), "connect-wait listener must still be listening")
	bound, err := net.bound_endpoint(p.listener)
	testing.expect(t, err == nil && bound == ep, "connect-wait listener must keep its loopback endpoint")
	testing.expect_value(t, p.accepted, 0)
	testing.expect_value(t, p.entries, 1)
	testing.expect(t, !sync.atomic_load(&p.waiting), "connect wait must never enter the retry sleep hook")
	w := &p.connect_wait
	testing.expect(t, w.forwarded_signal, "connect wait must receive the client's signal")
	testing.expect_value(t, w.dispatches, 1)
	testing.expect_value(t, w.dispatch_errno, posix.Errno.EINPROGRESS)
	testing.expect_value(t, w.closes, 1)
	waits := sync.atomic_load(&w.begun)
	testing.expect(t, waits >= (1 if without_signal else 3))
	testing.expectf(t, w.min_ms >= 1 && w.max_ms <= 10, "connect wait slices: %d to %d ms", w.min_ms, w.max_ms)
	testing.expect(t, !w.bad_fd, "connect waits must use the same open nonblocking descriptor")
	entered := sync.atomic_load(&p.entered)
	testing.expect(t, entered != 0 && entered <= p.returned && p.returned <= end._nsec)
	raw := p.raw
	asked := sync.atomic_load(&p.asked)
	if without_signal {
		testing.expectf(t, raw.err == .Timeout && raw.phase == .Dial && raw.status == 0 && raw.committed == 0,
			"connect wait without signal: expected raw Timeout / Dial / 0 / 0, got %v", raw)
		testing.expect(t, !asked && p.at == 0 && !cancel_requested(p.signal))
		took := time.Duration(p.returned - entered)
		testing.expect(t, took >= 250 * time.Millisecond && time.Duration(end._nsec - entered) < time.Second)
		fmt.eprintf("connect wait without signal: %d waits, entry to return %v, kernel ready at wait %d, flags %v\n",
			waits, took, w.kernel_ready_at, w.kernel_ready.revents)
		return
	}
	testing.expectf(t, raw.err == .Cancelled && raw.phase == .Dial && raw.status == 0 && raw.committed == 0,
		"connect wait: expected raw Cancelled / Dial / 0 / 0, got %v", raw)
	testing.expect(t, asked && cancel_requested(p.signal) && entered <= p.at && p.at <= p.returned,
		"connect-wait peer must request the signal during transport")
	testing.expectf(t, w.after_asked <= 1, "connect waits begun after signal publication: %d", w.after_asked)
	fmt.eprintf("connect wait: %d waits, signal to return %v, kernel ready at wait %d, flags %v\n",
		waits, time.Duration(end._nsec - p.at), w.kernel_ready_at, w.kernel_ready.revents)
}

@(private = "file")
cancel_case :: proc(t: ^testing.T, mode: Peer_Mode, without_signal := false) -> time.Duration {
	signal: Cancel
	p := Peer{mode = mode, signal = &signal}
	full_backlog := mode == .Backlog || mode == .Connect_Wait
	listener, le := net.listen_tcp({net.IP4_Loopback, 0}, 1 if full_backlog else 16)
	if !testing.expect(t, le == nil) { return max(time.Duration) }
	defer net.close(listener)
	ep, bound_error := net.bound_endpoint(listener)
	if !testing.expect(t, bound_error == nil) { return max(time.Duration) }
	p.listener = listener
	fill: [16]net.Any_Socket
	defer for s in fill { if s != nil { net.close(s) } }
	if full_backlog && !backlog_fill(t, &fill, ep.port) { return max(time.Duration) }
	cfg := test_config()
	cfg.endpoint = fmt.tprintf("%s://127.0.0.1:%d", "https" if mode == .Handshake else "http", ep.port)
	cfg.allow_plain_http = mode != .Handshake
	limit := 30 * time.Second if mode == .Abort_Limit else 5 * time.Second
	if without_signal {
		cfg.retries = 0
		limit = time.Second
	}
	cfg.connect_timeout, cfg.request_timeout, cfg.idle_timeout = limit, limit, limit
	if mode == .Connect_Wait && without_signal { cfg.connect_timeout = 250 * time.Millisecond }
	hooks: Hooks
	if mode == .Busy { hooks = {user = &p, sleep = peer_wait} }
	if mode == .Backlog { hooks = {user = &p, transport = backlog_transport, sleep = backlog_wait} }
	if mode == .Connect_Wait { hooks = {user = &p, transport = connect_wait_transport, sleep = peer_wait} }
	c: Client
	if !testing.expect_value(t, client_init(&c, cfg, hooks), Error.None) { return max(time.Duration) }
	defer client_destroy(&c)
	view := client_with_cancel(&c, nil if without_signal && mode != .Connect_Wait else &signal)
	defer client_destroy(&view)
	p.view = &view
	dir, dest: string
	if mode == .Part {
		dir = fresh_dir("cancel-parallel")
		dest = fmt.tprintf("%s/dest", dir)
		if !testing.expect(t, os.write_entire_file(dest, transmute([]u8)string("old")) == nil) {
			os.remove_all(dir)
			return max(time.Duration)
		}
	}
	defer if dir != "" { os.remove_all(dir) }

	// lifetime: this frame owns p and signal until worker is destroyed below.
	worker: ^thread.Thread
	if !without_signal {
		worker = thread.create_and_start_with_poly_data(Peer_Job{&p}, peer_run)
		if !testing.expect(t, worker != nil) { return max(time.Duration) }
	}
	f: Failure
	defer failure_destroy(&f)
	e: Error
	uf: Upload_Failure
	end: time.Tick
	#partial switch mode {
	case .Part:
		r: Parallel_Result
		r, e = download_parallel_limits(&view, "example-bucket", "k", dest,
			{part_size = 150, parallel_above = 1, workers = 2}, 1, &f)
		end = time.tick_now()
		parallel_result_destroy(&r, c.allocator)
		data, read_error := os.read_entire_file(dest, context.temp_allocator)
		testing.expect(t, read_error == nil)
		testing.expect_value(t, string(data), "old")
		testing.expect_value(t, dir_count(dir), 1)
	case .List:
		l: Listing
		l, e = list_all(&view, "example-bucket", {}, &f)
		end = time.tick_now()
		testing.expect_value(t, len(l.objects), 0)
		listing_destroy(&l, c.allocator)
	case .Complete, .Create, .Single, .Upload_Part, .Abort_Limit:
		o := default_upload_options()
		o.part_size, o.multipart_threshold, o.concurrency = 64, 0, 2
		if mode == .Single { o.multipart_threshold = 200 }
		if mode == .Upload_Part { o.concurrency = 1 }
		data: [150]u8
		_, uf = upload_bytes_limits(&view, "example-bucket", "k", data[:], o,
			{min_part = 16, max_part = 1 << 20, max_parts = 3, max_workers = 4})
		end = time.tick_now()
		e, f.cancelled = uf.err, uf.cancelled
	case:
		meta: Object_Meta
		meta, e = head_object(&view, "example-bucket", "k", nil, &f)
		end = time.tick_now()
		object_meta_destroy(&meta, c.allocator)
	}

	sync.atomic_store(&p.stop, true)
	if worker != nil { thread.destroy(worker) }
	if mode == .Backlog {
		backlog_verdict(t, &p, ep, end, without_signal)
		testing.expect_value(t, f.status, 0)
	}
	if mode == .Connect_Wait {
		connect_wait_verdict(t, &p, ep, end, without_signal)
		testing.expect_value(t, f.status, 0)
	}
	if without_signal {
		testing.expect_value(t, e, Error.Unavailable)
		testing.expect(t, !f.cancelled)
		testing.expect_value(t, f.attempts, 1)
		testing.expect_value(t, f.retries, 0)
		return 0
	}
	testing.expect(t, p.at != 0 && end._nsec >= p.at, "peer must cancel before the operation returns")
	took := time.Duration(end._nsec - p.at)
	testing.expect_value(t, e, Error.Invalid_Input)
	testing.expect(t, f.cancelled)
	#partial switch mode {
	case .Backlog, .Connect_Wait, .Handshake, .Busy:
		testing.expect_value(t, f.attempts, 1)
		testing.expect_value(t, f.retries, 0)
		if mode == .Handshake { testing.expect_value(t, p.accepted, 1) }
		if mode == .Busy {
			testing.expect_value(t, f.status, 503)
			testing.expect_value(t, p.heads, 1)
		}
	case .Part, .List:
		testing.expect_value(t, p.gets, 2)
		testing.expect_value(t, p.heads, 1 if mode == .Part else 0)
	case .Create:
		testing.expect_value(t, p.creates, 1)
		testing.expect_value(t, p.deletes, 0)
		testing.expect_value(t, uf.effect, Upload_Effect.Session_Unknown)
	case .Single:
		testing.expect_value(t, p.parts, 1)
		testing.expect_value(t, p.deletes, 0)
		testing.expect_value(t, uf.effect, Upload_Effect.Commit_Unknown)
	case .Upload_Part:
		testing.expect_value(t, p.parts, 1)
		testing.expect_value(t, p.deletes, 1)
		testing.expect_value(t, uf.effect, Upload_Effect.None)
		testing.expect_value(t, uf.abort, Upload_Abort.Succeeded)
	case .Complete, .Abort_Limit:
		testing.expect_value(t, p.parts, 3)
		testing.expect_value(t, p.posts, 1)
		testing.expect_value(t, p.deletes, 1)
		testing.expect_value(t, uf.effect, Upload_Effect.Commit_Unknown)
		testing.expect_value(t, uf.stage, Upload_Stage.Complete)
		if mode == .Abort_Limit {
			testing.expect(t, uf.abort != .Succeeded)
			testing.expect(t, took >= 4900 * time.Millisecond && took <= 6500 * time.Millisecond)
		} else {
			testing.expect_value(t, uf.abort, Upload_Abort.Succeeded)
		}
	}
	if mode != .Abort_Limit { testing.expect(t, took < time.Second) }
	return took
}

@(private = "file")
scheduler_lateness :: proc() -> time.Duration {
	samples: [21]time.Duration
	for &sample in samples {
		start := time.tick_now()
		time.sleep(time.Millisecond)
		sample = time.tick_since(start) - time.Millisecond
	}
	slice.sort(samples[:])
	return samples[len(samples) / 2]
}

@(test)
test_cancel_is_prompt :: proc(t: ^testing.T) {
	if os.get_env("S3_CANCEL_ALONE", context.temp_allocator) != "1" { return }
	cancel_prompt(t, false)
}

@(private = "file")
cancel_prompt :: proc(t: ^testing.T, connect_wait_only: bool) {
	start := time.tick_now()
	for mode in Peer_Mode {
		if mode == .Abort_Limit || (mode == .Connect_Wait) != connect_wait_only { continue }
		for {
			before := scheduler_lateness()
			samples: [5]time.Duration
			for &sample in samples { sample = cancel_case(t, mode) }
			after := scheduler_lateness()
			slice.sort(samples[:])
			median := samples[len(samples) / 2]
			busy := max(before, after) > 5 * time.Millisecond
			fmt.eprintf("%v cancel to return %v, median %v, control before %v after %v, busy %v\n",
				mode, samples, median, before, after, busy)
			if median < 100 * time.Millisecond { break }
			if !busy {
				testing.expectf(t, false, "%v: cancel-to-return median %v must be below 100 ms", mode, median)
				break
			}
			if time.tick_since(start) < 20 * time.Second {
				time.sleep(500 * time.Millisecond)
			}
			if time.tick_since(start) >= 20 * time.Second {
				testing.expectf(t, false, "%v: machine was busy and cancel-to-return median %v did not meet 100 ms",
					mode, median)
				break
			}
		}
	}
}

@(test)
test_cancel_full_backlog :: proc(t: ^testing.T) { cancel_case(t, .Backlog) }
@(test)
test_full_backlog_without_signal :: proc(t: ^testing.T) { cancel_case(t, .Backlog, without_signal = true) }

@(test)
test_listener_check :: proc(t: ^testing.T) {
	socket, socket_error := net.create_socket(.IP4, .TCP)
	if !testing.expect(t, socket_error == nil, "create listener socket") { return }
	defer net.close(socket)
	listener := socket.(net.TCP_Socket)
	fd := posix.FD(listener)
	addr := posix.sockaddr_in{
		sin_len = size_of(posix.sockaddr_in), sin_family = .INET,
		sin_addr = transmute(posix.in_addr)net.IP4_Loopback,
	}
	if !testing.expect(t, posix.bind(fd, (^posix.sockaddr)(&addr), size_of(addr)) == .OK, "bind listener socket") { return }
	if !testing.expect(t, !still_listening(fd), "bound-only socket must be rejected") { return }
	if !testing.expect(t, posix.listen(fd, 1) == .OK, "listen on bound socket") { return }
	if !testing.expect(t, still_listening(fd), "live listener must be recognized") { return }

	ep, bound_error := net.bound_endpoint(listener)
	if !testing.expect(t, bound_error == nil, "read listener endpoint") { return }
	addr.sin_port = u16be(ep.port)
	client, client_error := net.create_socket(.IP4, .TCP)
	if !testing.expect(t, client_error == nil, "create TCP client socket") { return }
	defer net.close(client)
	client_fd := posix.FD(client.(net.TCP_Socket))
	if !testing.expect(t, posix.connect(client_fd, (^posix.sockaddr)(&addr), size_of(addr)) == .OK, "connect loopback client") {
		return
	}
	if !testing.expect(t, still_listening(fd), "listener with a queued connection must be recognized") { return }
	if !testing.expect(t, !still_listening(client_fd), "connected client socket must be rejected") { return }
	accepted, _, accept_error := net.accept_tcp(listener)
	if !testing.expect(t, accept_error == nil, "accept queued client") { return }
	defer net.close(accepted)
	if !testing.expect(t, !still_listening(posix.FD(accepted)), "accepted socket must be rejected") { return }

	udp, udp_error := net.create_socket(.IP4, .UDP)
	if !testing.expect(t, udp_error == nil, "create UDP socket") { return }
	defer net.close(udp)
	if !testing.expect(t, !still_listening(posix.FD(udp.(net.UDP_Socket))), "UDP socket must be rejected") { return }
	pipe_fds: [2]posix.FD
	if !testing.expect(t, posix.pipe(&pipe_fds) == .OK, "create pipe") { return }
	defer posix.close(pipe_fds[0])
	defer posix.close(pipe_fds[1])
	if !testing.expect(t, !still_listening(pipe_fds[0]), "pipe descriptor must be rejected") { return }
	if !testing.expect(t, !still_listening(-1), "descriptor -1 must be rejected") { return }

	info: Listener_Info
	n := proc_pidfdinfo(i32(posix.getpid()), i32(fd), LISTENER_FLAVOR, &info, size_of(info))
	if !testing.expect(t, listener_record_ok(info, n), "live listener record must be recognized") { return }
	for length in ([?]i32{-1, 0, LISTENER_SIZE - 1, LISTENER_SIZE + 1}) {
		if !testing.expectf(t, !listener_record_ok(info, length), "record length %d must be rejected", length) { return }
	}
	changed := info
	changed.family = 30 // AF_INET6
	if !testing.expect(t, !listener_record_ok(changed, n), "changed family must be rejected") { return }
	changed = info
	changed.type = 2 // SOCK_DGRAM
	if !testing.expect(t, !listener_record_ok(changed, n), "changed type must be rejected") { return }
	changed = info
	changed.protocol = 17 // IPPROTO_UDP
	if !testing.expect(t, !listener_record_ok(changed, n), "changed protocol must be rejected") { return }
	changed = info
	changed.kind = 1 // SOCKINFO_IN
	if !testing.expect(t, !listener_record_ok(changed, n), "changed kind must be rejected") { return }
	changed = info
	changed.options &~= LISTENER_OPTION
	if !testing.expect(t, !listener_record_ok(changed, n), "missing SO_ACCEPTCONN must be rejected") { return }
	for state in ([?]i32{0, 4}) {
		changed = info
		changed.state = state
		if !testing.expectf(t, !listener_record_ok(changed, n), "TCP state %d must be rejected", state) { return }
	}
	for qlimit in ([?]i16{0, -1}) {
		changed = info
		changed.qlimit = qlimit
		if !testing.expectf(t, !listener_record_ok(changed, n), "queue limit %d must be rejected", qlimit) { return }
	}
	fmt.eprintln("s3.test_listener_check: passed")
}

@(private = "file")
connect_wait_enabled :: proc(t: ^testing.T) -> bool {
	selected := os.get_env("S3_CONNECT_WAIT", context.temp_allocator) == "1"
	return testing.expect(t, CONNECT_WAIT == selected, "HTTP_CONNECT_WAIT_FIXTURE and S3_CONNECT_WAIT=1 must agree") && selected
}

@(test)
test_cancel_connect_wait :: proc(t: ^testing.T) {
	if connect_wait_enabled(t) { cancel_case(t, .Connect_Wait) }
}

@(test)
test_connect_wait_without_signal :: proc(t: ^testing.T) {
	if connect_wait_enabled(t) { cancel_case(t, .Connect_Wait, without_signal = true) }
}

@(test)
test_connect_wait_leaves_nothing :: proc(t: ^testing.T) {
	if connect_wait_enabled(t) { cancel_leaks(t, true) }
}

@(test)
test_connect_wait_is_prompt :: proc(t: ^testing.T) {
	if connect_wait_enabled(t) { cancel_prompt(t, true) }
}

@(test)
test_cancel_silent_handshake :: proc(t: ^testing.T) { cancel_case(t, .Handshake) }
@(test)
test_cancel_between_attempts :: proc(t: ^testing.T) { cancel_case(t, .Busy) }
@(test)
test_cancel_one_part :: proc(t: ^testing.T) { cancel_case(t, .Part) }
@(test)
test_cancel_completion :: proc(t: ^testing.T) { cancel_case(t, .Complete) }
@(test)
test_cancel_create :: proc(t: ^testing.T) { cancel_case(t, .Create) }
@(test)
test_cancel_single :: proc(t: ^testing.T) { cancel_case(t, .Single) }
@(test)
test_cancel_upload_part :: proc(t: ^testing.T) { cancel_case(t, .Upload_Part) }
@(test)
test_cancel_second_page :: proc(t: ^testing.T) { cancel_case(t, .List) }
@(test)
test_abort_has_its_own_limit :: proc(t: ^testing.T) {
	fmt.eprintf("silent abort cancel to return %v\n", cancel_case(t, .Abort_Limit))
}

@(private = "file")
resource_counts :: proc(t: ^testing.T) -> (descriptors, threads: int) {
	for fd in 0 ..< 4096 {
		if posix.fcntl(posix.FD(fd), .GETFD) >= 0 { descriptors += 1 }
	}
	info: darwin.proc_taskinfo
	n := darwin.proc_pidinfo(posix.getpid(), .TASKINFO, 0, &info, size_of(info))
	testing.expect_value(t, n, i32(size_of(info)))
	return descriptors, int(info.pti_threadnum)
}

@(test)
test_cancel_leaves_nothing :: proc(t: ^testing.T) {
	if os.get_env("S3_CANCEL_LEAKS", context.temp_allocator) != "1" { return }
	cancel_leaks(t, false)
}

@(private = "file")
cancel_leak_round :: proc(t: ^testing.T, connect_wait_only: bool) {
	for mode in Peer_Mode {
		if (mode == .Connect_Wait) != connect_wait_only { continue }
		cancel_case(t, mode)
		if mode == .Connect_Wait { cancel_case(t, mode, without_signal = true) }
	}
}

@(private = "file")
cancel_leaks :: proc(t: ^testing.T, connect_wait_only: bool) {
	cancel_leak_round(t, connect_wait_only)
	fds, threads := resource_counts(t)
	for _ in 0 ..< 3 { cancel_leak_round(t, connect_wait_only) }
	end := time.tick_now()
	for {
		a, b := resource_counts(t)
		if a == fds && b == threads {
			fmt.eprintf("descriptors %d, threads %d before and after\n", a, b)
			return
		}
		if time.tick_since(end) >= time.Second {
			testing.expect_value(t, a, fds)
			testing.expect_value(t, b, threads)
			return
		}
		time.sleep(10 * time.Millisecond)
	}
}

@(private = "file")
signal_on_exchange :: proc(s: ^Script, _: int) {
	// lifetime: the test owns the script, the client view and its signal.
	cancel_request(s.client.cancel)
}

@(test)
test_cancel_request_paths :: proc(t: ^testing.T) {
	Call :: enum { Head, Bytes, Range, File, Stream, Reader, Parallel, Resume,
		List, Put, Put_File, Upload_File, Upload_One, Upload_Four, Copy,
		Delete, Batch, Head_Bucket, List_Buckets, Create_Bucket, Delete_Bucket }
	dir := fresh_dir("cancel-requests")
	defer os.remove_all(dir)
	src, dest := fmt.tprintf("%s/src", dir), fmt.tprintf("%s/dest", dir)
	body := transmute([]u8)string("abc")
	if !testing.expect(t, os.write_entire_file(src, body) == nil) { return }
	cfg := test_config()
	cfg.capabilities = ALL_CAPABILITIES | {.Admin}
	for call in Call {
		for before in ([?]bool{false, true}) {
			signal: Cancel
			s := Script{
				steps = []Step{{fail = .Cancelled, phase = .Head}},
				on_call = signal_on_exchange,
			}
			c := new_client(t, &s, cfg)
			defer client_destroy(&c)
			view := client_with_cancel(&c, &signal)
			defer client_destroy(&view)
			s.client = &view
			if before { cancel_request(&signal) }

			f: Failure
			defer failure_destroy(&f)
			e: Error
			upload: Upload_Failure
			switch call {
			case .Head:
				meta: Object_Meta
				meta, e = head_object(&view, "example-bucket", "k", nil, &f)
				object_meta_destroy(&meta, c.allocator)
			case .Bytes, .Range:
				o: Get_Options
				if call == .Range { o.range = Range_Spec{kind = .Closed, first = 0, last = 1} }
				r: Get_Result
				r, e = get_object_bytes(&view, "example-bucket", "k", o, &f)
				get_result_destroy(&r, c.allocator)
			case .File:
				r: Download_Result
				r, e = download_file(&view, "example-bucket", "k", dest, {}, &f)
				object_meta_destroy(&r.meta, c.allocator)
			case .Stream:
				r: Stream_Result
				chunk :: proc(_: rawptr, _: []u8) -> Stream_Action { return .Continue }
				r, e = get_object_stream(&view, "example-bucket", "k", {chunk = chunk}, {}, &f)
				stream_result_destroy(&r, c.allocator)
			case .Reader:
				r: Reader
				e = reader_open(&r, &view, "example-bucket", "k", {}, &f)
				reader_close(&r)
			case .Parallel, .Resume:
				r: Parallel_Result
				r, e = download_file_parallel(&view, "example-bucket", "k", dest, {resume = call == .Resume}, &f)
				parallel_result_destroy(&r, c.allocator)
			case .List:
				r: Listing
				r, e = list_all(&view, "example-bucket", {}, &f)
				listing_destroy(&r, c.allocator)
			case .Put, .Put_File:
				r: Put_Result
				opts := Put_Conditions{if_none_match = "*"}
				if call == .Put {
					r, e = put_object_bytes(&view, "example-bucket", "k", body, "", &f, opts)
				} else {
					r, e = put_object_file(&view, "example-bucket", "k", src, "", &f, opts)
				}
				put_result_destroy(&r, c.allocator)
			case .Upload_File, .Upload_One, .Upload_Four:
				r: Put_Result
				opts := default_upload_options()
				opts.concurrency = 1 if call == .Upload_One else 4
				opts.create_only = true
				if call == .Upload_File {
					r, upload = upload_file(&view, "example-bucket", "k", src, opts)
				} else {
					r, upload = upload_bytes(&view, "example-bucket", "k", body, opts)
				}
				put_result_destroy(&r, c.allocator)
				e, f.cancelled, f.attempts = upload.err, upload.cancelled, upload.attempts
				if before { testing.expect_value(t, upload.stage, Upload_Stage.Validate) }
			case .Copy:
				r: Copy_Result
				r, e = copy_object(&view, "example-src", "k", "example-bucket", "k", {}, &f)
				copy_result_destroy(&r, c.allocator)
			case .Delete:
				e = delete_object(&view, "example-bucket", "k", &f)
			case .Batch:
				r: Delete_Report
				r, e = delete_objects(&view, "example-bucket", {"k"}, &f)
				delete_report_destroy(&r, c.allocator)
			case .Head_Bucket:
				e = head_bucket(&view, "example-bucket", &f)
			case .List_Buckets:
				r: s3xml.List_Buckets_Result
				r, e = list_buckets(&view, &f)
				s3xml.destroy_list_buckets(&r, c.allocator)
			case .Create_Bucket:
				e = create_bucket(&view, "example-bucket", &f)
			case .Delete_Bucket:
				e = delete_bucket(&view, "example-bucket", &f)
			}
			label := fmt.tprintf("%v, signal already requested %v", call, before)
			testing.expect(t, e == Error.Invalid_Input, label)
			testing.expect(t, f.cancelled, label)
			calls := 0 if before else 1
			testing.expect(t, f.attempts == calls, label)
			testing.expect(t, s.clock_calls == calls, label)
			testing.expect(t, len(s.captured) == calls, label)
			testing.expect(t, len(s.sleeps) == 0, label)
			if len(s.captured) == 1 {
				testing.expect(t, s.captured[0].limits.cancel == &signal, label)
			}
		}
	}
}

@(test)
test_cancel_cut_put_effect :: proc(t: ^testing.T) {
	for retries in ([?]int{0, 2}) {
		cfg := test_config()
		cfg.retries = retries
		signal: Cancel
		s := Script{
			steps = []Step{{fail = .Cancelled, phase = .Body, status = 200}},
			on_call = signal_on_exchange,
		}
		c := new_client(t, &s, cfg)
		defer client_destroy(&c)
		c.cancel, s.client = &signal, &c
		f: Failure
		defer failure_destroy(&f)
		r, e := put_object_bytes(&c, "example-bucket", "k", {}, "", &f)
		put_result_destroy(&r, c.allocator)
		testing.expect_value(t, e, Error.Invalid_Input)
		testing.expect(t, f.cancelled)
		testing.expect_value(t, f.status, 200)
		testing.expect_value(t, f.effect, Write_Effect.Committed)
		testing.expect_value(t, s.next, 1)
		testing.expect_value(t, f.retries, 0)
		testing.expect_value(t, len(s.sleeps), 0)

		fresh: Cancel
		c.cancel = &fresh
		uploaded, upload := upload_bytes(&c, "example-bucket", "k", {}, default_upload_options())
		put_result_destroy(&uploaded, c.allocator)
		testing.expect_value(t, upload.err, Error.Invalid_Input)
		testing.expect(t, upload.cancelled)
		testing.expect_value(t, upload.effect, Upload_Effect.Commit_Unknown)
		testing.expect_value(t, upload.retries, 0)
	}
}

@(test)
test_cancel_hook_wait_and_view :: proc(t: ^testing.T) {
	signal, override: Cancel
	s := Script{steps = []Step{{status = 503}, {status = 200}}}
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)
	f: Failure
	defer failure_destroy(&f)
	c.cancel = &signal
	cancel_request(&signal)
	view := client_with_cancel(&c, &override)
	s.client = &view
	view.hooks.sleep = proc(user: rawptr, ms: u64) {
		s := (^Script)(user) // lifetime: the test owns the script through head_bucket
		script_sleep(user, ms)
		cancel_request(s.client.cancel)
	}
	testing.expect_value(t, head_bucket(&view, "example-bucket", &f), Error.Invalid_Input)
	testing.expect(t, f.cancelled)
	testing.expect_value(t, f.status, 503)
	testing.expect_value(t, f.attempts, 1)
	testing.expect_value(t, f.retries, 0)
	testing.expect_value(t, len(s.sleeps), 1)
	if len(s.sleeps) == 1 { testing.expect(t, s.sleeps[0] <= backoff_ms(0)) }
	client_destroy(&view)

	// Removing the signal recovers the original whole sleep. Destroying either view
	// leaves the parent credentials, endpoint and allocator usable.
	uncancelled := client_with_cancel(&c, nil)
	s.next = 0
	clear(&s.sleeps)
	testing.expect_value(t, head_bucket(&uncancelled, "example-bucket", &f), Error.None)
	testing.expect_value(t, len(s.sleeps), 1)
	if len(s.sleeps) == 1 { testing.expect_value(t, s.sleeps[0], backoff_ms(0)) }
	client_destroy(&uncancelled)
	c.cancel = nil
	testing.expect_value(t, head_bucket(&c, "example-bucket", &f), Error.None)
}

@(private = "file")
Upload_Cut_Fixture :: struct {
	signal: ^Cancel, // lifetime: test owns the signal through upload return
	caller: int,
	by_callback: bool,
	workers: int,
	complete_phase: http.Phase,
	parts: int, // atomic, incremented by the transport
	part_cut: int, // atomic, incremented by the transport
	invalid_pointer: bool, // atomic, set by the transport
	callback_seen, callback_wrong_thread, callback_repeated: bool, // caller only
	aborts: int, // caller only
	abort_safe: bool,
	completes: int,
}

@(private = "file")
cancel_reply :: proc(req: http.Request, allocator: mem.Allocator, step: Step) -> (http.Response, http.Failure) {
	s := Script{steps = {step}}
	return script_transport(&s, req, allocator)
}

@(private = "file")
upload_cut_transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	fixture := (^Upload_Cut_Fixture)(user) // lifetime: the test owns the fixture until the upload joins
	signal := req.limits.cancel
	if req.method == .DELETE {
		fixture.aborts += 1
		fixture.abort_safe = signal != nil && signal != fixture.signal && !cancel_requested(signal) &&
			req.limits.connect <= ABORT_LIMIT && req.limits.request <= ABORT_LIMIT && req.limits.idle <= ABORT_LIMIT
		return cancel_reply(req, allocator, ok_step(204))
	}
	if req.method != .PUT || fixture.workers == 1 {
		if signal != fixture.signal { sync.atomic_store(&fixture.invalid_pointer, true) }
	} else if signal == nil || signal == fixture.signal {
		sync.atomic_store(&fixture.invalid_pointer, true)
	}

	if req.method == .PUT {
		sync.atomic_add(&fixture.parts, 1)
		if fixture.by_callback && fixture.workers > 1 {
			start := time.tick_now()
			for !cancel_requested(signal) && time.tick_since(start) < time.Second {
				time.sleep(time.Millisecond)
			}
			if cancel_requested(signal) {
				sync.atomic_add(&fixture.part_cut, 1)
				return {}, {err = .Cancelled, phase = .Head}
			}
		}
		return cancel_reply(req, allocator, ok_step(200, {{"ETag", "\"e\""}}))
	}
	if strings.contains(req.uri, "uploads=") { return cancel_reply(req, allocator, ok_step(200, nil, CANCEL_CREATED)) }
	fixture.completes += 1
	cancel_request(fixture.signal)
	return {}, {err = .Cancelled, phase = fixture.complete_phase}
}

@(private = "file")
upload_cut_callback :: proc(user: rawptr) -> bool {
	fixture := (^Upload_Cut_Fixture)(user) // lifetime: the test owns the fixture until the upload joins
	fixture.callback_wrong_thread ||= sync.current_thread_id() != fixture.caller
	fixture.callback_repeated ||= fixture.callback_seen
	fixture.callback_seen = sync.atomic_load(&fixture.parts) > 0
	return fixture.callback_seen
}

@(test)
test_cancel_upload_cleanup :: proc(t: ^testing.T) {
	cfg := test_config()
	cfg.connect_timeout, cfg.request_timeout, cfg.idle_timeout = 30 * time.Second, 30 * time.Second, 30 * time.Second
	Cancel_Source :: enum { Signal, Callback, Both }
	for workers in ([?]int{1, 2}) {
		for phase in ([?]http.Phase{.Dial, .Head}) {
			for source in Cancel_Source {
				signal: Cancel
				by_callback := source != .Signal
				fixture := Upload_Cut_Fixture{
					signal = nil if source == .Callback else &signal,
					caller = sync.current_thread_id(), workers = workers,
					by_callback = by_callback, complete_phase = phase,
				}
				c: Client
				if !testing.expect_value(t, client_init(&c, cfg, {user = &fixture, transport = upload_cut_transport}), Error.None) {
					return
				}
				defer client_destroy(&c)
				c.cancel = fixture.signal
				o := default_upload_options()
				o.part_size, o.multipart_threshold, o.concurrency = 64, 0, workers
				if by_callback { o.cancel, o.cancel_user = upload_cut_callback, &fixture }
				data: [150]u8
				result, uf := upload_bytes_limits(&c, "example-bucket", "k", data[:], o,
					{min_part = 16, max_part = 1 << 20, max_parts = 3, max_workers = 4})
				put_result_destroy(&result, c.allocator)
				testing.expect_value(t, uf.err, Error.Invalid_Input)
				testing.expect(t, uf.cancelled && !fixture.invalid_pointer)
				testing.expect_value(t, fixture.aborts, 1)
				testing.expect(t, fixture.abort_safe)
				testing.expect_value(t, uf.abort, Upload_Abort.Succeeded)
				testing.expect_value(t, uf.effect, Upload_Effect.Commit_Unknown if !by_callback && phase == .Head else .None)
				testing.expect_value(t, fixture.completes, 0 if by_callback else 1)
				testing.expect_value(t, fixture.callback_seen, by_callback)
				testing.expect(t, !fixture.callback_wrong_thread && !fixture.callback_repeated)
				if by_callback && workers > 1 { testing.expect(t, fixture.part_cut > 0) }
			}
		}
	}
}

@(private = "file")
Range_Cut_Fixture :: struct {
	server: Range_Server,
	signal: ^Cancel, // lifetime: the test owns the signal until the joined request returns
	reader: bool,
	forwarded: bool, // read after join
}

@(private = "file")
range_cut_transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	f := (^Range_Cut_Fixture)(user) // lifetime: the test owns the fixture through the joined request
	resp, failure := range_server_transport(&f.server, req, allocator)
	if req.method == .GET {
		signal := req.limits.cancel
		f.forwarded = signal != nil && (signal == f.signal) == f.reader
		if f.reader || f.server.gets == 2 {
			cancel_request(f.signal)
			if f.reader && failure.err == .None {
				http.response_destroy(&resp)
				return {}, {err = .Cancelled, phase = .Body, status = 206}
			}
		}
	}
	return resp, failure
}

@(test)
test_cancel_before_publication :: proc(t: ^testing.T) {
	for keep in ([?]bool{false, true}) {
		name := "cancel-publication-resume" if keep else "cancel-publication"
		dir := fresh_dir(name)
		defer os.remove_all(dir)
		dest := fmt.tprintf("%s/dest", dir)
		if !testing.expect(t, os.write_entire_file(dest, transmute([]u8)string("old")) == nil) { return }
		signal: Cancel
		fixture := Range_Cut_Fixture{signal = &signal}
		c: Client
		if !testing.expect_value(t, client_init(&c, test_config(),
			{user = &fixture, transport = range_cut_transport}), Error.None) { return }
		defer client_destroy(&c)
		c.cancel = &signal
		f: Failure
		defer failure_destroy(&f)
		result, e := download_parallel_limits(&c, "example-bucket", "k", dest,
			{part_size = 5, parallel_above = 1, workers = 1, resume = keep}, 1, &f)
		parallel_result_destroy(&result, c.allocator)
		testing.expect_value(t, e, Error.Invalid_Input)
		testing.expect_value(t, fixture.server.gets, 2)
		testing.expect(t, fixture.forwarded && f.cancelled && !f.published)
		data, read_error := os.read_entire_file(dest, context.temp_allocator)
		testing.expect(t, read_error == nil)
		testing.expect_value(t, string(data), "old")
	}
}

@(test)
test_cancel_reader_inline :: proc(t: ^testing.T) {
	signal: Cancel
	fixture := Range_Cut_Fixture{signal = &signal, reader = true}
	c: Client
	if !testing.expect_value(t, client_init(&c, test_config(),
		{user = &fixture, transport = range_cut_transport}), Error.None) { return }
	defer client_destroy(&c)
	c.cancel = &signal
	r: Reader
	if !testing.expect_value(t, reader_open(&r, &c, "example-bucket", "k", {workers = 1}), Error.None) { return }
	defer reader_close(&r)
	f: Failure
	defer failure_destroy(&f)
	data, e := read_range(&r, 0, 2, &f)
	defer delete(data, c.allocator)
	testing.expect_value(t, e, Error.Invalid_Input)
	testing.expect(t, data == nil && f.cancelled && fixture.forwarded)
	testing.expect_value(t, f.status, 206)
	testing.expect_value(t, f.attempts, 1)
}
