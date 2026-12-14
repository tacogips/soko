package http

import libc "core:c"
import "core:crypto/cert_store"
import "core:mem"
import "core:net"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

// Per-call deadline guard. A helper thread watches one monotonic deadline and,
// when it passes, calls `shutdown` (never `close`) on the socket so any blocked
// recv/send, including inside the TLS workers, returns. The guard is stopped
// and joined before the descriptor is closed, so it can never touch a reused
// descriptor.
Guard :: struct {
	sock:     net.TCP_Socket,
	deadline: i64, // atomic, monotonic ns
	stop:     u32, // atomic
	fired:    u32, // atomic
	th:       ^thread.Thread,
}

GUARD_SLICE :: 2 * time.Millisecond

guard_main :: proc(data: rawptr) {
	g := (^Guard)(data)
	for sync.atomic_load(&g.stop) == 0 {
		dl := sync.atomic_load(&g.deadline)
		now := time.tick_now()._nsec
		if now >= dl {
			// A phase change may have armed a different deadline since our load.
			_, claimed := sync.atomic_compare_exchange_strong(&g.deadline, dl, -1)
			if !claimed {continue}
			// Publish the cause before shutdown wakes the reader.
			sync.atomic_store(&g.fired, 1)
			net.shutdown(g.sock, .Both)
			return
		}
		time.sleep(time.Duration(min(dl - now, i64(GUARD_SLICE))))
	}
}

guard_start :: proc(g: ^Guard, sock: net.TCP_Socket, deadline: i64) {
	g.sock = sock
	sync.atomic_store(&g.deadline, deadline)
	sync.atomic_store(&g.stop, 0)
	sync.atomic_store(&g.fired, 0)
	g.th = thread.create_and_start_with_data(g, guard_main)
}

guard_set_deadline :: proc(g: ^Guard, deadline: i64) {
	sync.atomic_store(&g.deadline, deadline)
}

guard_fired :: proc(g: ^Guard) -> bool {
	return sync.atomic_load(&g.fired) != 0
}

// Cancels and joins the guard. Idempotent. Must precede closing the socket.
guard_stop :: proc(g: ^Guard) {
	if g.th == nil { return }
	sync.atomic_store(&g.stop, 1)
	thread.join(g.th)
	thread.destroy(g.th)
	g.th = nil
}

// Plain TCP stream over core:net. Used directly for authorized loopback HTTP
// and as the carrier below TLS. Heap allocated so the guard keeps a stable
// address.
Tcp_Conn :: struct {
	sock:      net.TCP_Socket,
	guard:     Guard,
	allocator: mem.Allocator,
}

// On macOS an expired SO_RCVTIMEO/SO_SNDTIMEO surfaces as EAGAIN, which core:net
// reports as Would_Block. The sockets here are blocking, so Would_Block can
// only mean the timeout expired.
@(private = "file")
recv_status :: proc(err: net.TCP_Recv_Error) -> Io_Status {
	if err == .Timeout || err == .Would_Block { return .Timeout }
	return .Error
}

@(private = "file")
send_status :: proc(err: net.TCP_Send_Error) -> Io_Status {
	if err == .Timeout || err == .Would_Block { return .Timeout }
	return .Error
}

tcp_read :: proc(user: rawptr, buf: []u8) -> (int, Io_Status) {
	c := (^Tcp_Conn)(user)
	n, err := net.recv_tcp(c.sock, buf)
	if err != .None { return 0, recv_status(err) }
	if n == 0 { return 0, .Eof }
	return n, .Ok
}

tcp_write :: proc(user: rawptr, buf: []u8) -> (int, Io_Status) {
	c := (^Tcp_Conn)(user)
	n, err := net.send_tcp(c.sock, buf)
	if err != .None { return 0, send_status(err) }
	return n, .Ok
}

// A zero timeval disables the timeout in POSIX, so any positive budget below
// one microsecond is raised to one microsecond.
tcp_set_timeout :: proc(user: rawptr, d: time.Duration) -> bool {
	c := (^Tcp_Conn)(user)
	if d <= 0 { return false }
	t := max(d, time.Microsecond)
	if net.set_option(c.sock, .Receive_Timeout, t) != nil { return false }
	if net.set_option(c.sock, .Send_Timeout, t) != nil { return false }
	return true
}

tcp_set_deadline :: proc(user: rawptr, deadline: i64) {
	c := (^Tcp_Conn)(user)
	guard_set_deadline(&c.guard, deadline)
}

tcp_close :: proc(user: rawptr) {
	c := (^Tcp_Conn)(user)
	guard_stop(&c.guard)
	net.close(c.sock)
	a := c.allocator
	free(c, a)
}

// A nil store selects OS roots. A custom store is borrowed through perform_with.
net_dialer :: proc(store: ^cert_store.Store = nil) -> Dialer {
	return Dialer{user = store, dial = net_dial}
}

@(private = "file")
peer_is_loopback :: proc(sock: net.TCP_Socket) -> bool {
	ep, err := net.peer_endpoint(sock)
	if err != nil { return false }
	switch a in ep.address {
	case net.IP4_Address: return a[0] == 127
	case net.IP6_Address: return a == net.IP6_Loopback
	}
	return false
}

@(private = "file")
make_sockaddr :: proc(ep: net.Endpoint) -> (sa: posix.sockaddr_storage) {
	switch a in ep.address {
	case net.IP4_Address:
		(^posix.sockaddr_in)(&sa)^ = posix.sockaddr_in {
			sin_port   = u16be(ep.port),
			sin_addr   = transmute(posix.in_addr)a,
			sin_family = .INET,
			sin_len    = size_of(posix.sockaddr_in),
		}
	case net.IP6_Address:
		(^posix.sockaddr_in6)(&sa)^ = posix.sockaddr_in6 {
			sin6_port   = u16be(ep.port),
			sin6_addr   = transmute(posix.in6_addr)a,
			sin6_family = .INET6,
			sin6_len    = size_of(posix.sockaddr_in6),
		}
	}
	return
}

// Nonblocking connect bounded by `deadline` (monotonic ns). Waits in poll(2)
// slices, then reads SO_ERROR. Returns a blocking, SIGPIPE-suppressed socket.
@(private = "file")
connect_bounded :: proc(ep: net.Endpoint, deadline: i64) -> (result: net.TCP_Socket, err: Error) {
	family: net.Address_Family = .IP4
	if _, is6 := ep.address.(net.IP6_Address); is6 { family = .IP6 }
	any_sock, cerr := net.create_socket(family, .TCP)
	if cerr != nil { return {}, .Connect }
	// A local, not the named result: early returns zero the result before the
	// deferred close runs, and that must close this descriptor, not fd 0.
	sock := any_sock.(net.TCP_Socket)
	ok := false
	defer if !ok { net.close(sock) }

	when ODIN_OS == .Darwin {
		SO_NOSIGPIPE :: 0x1022
		one: libc.int = 1
		posix.setsockopt(posix.FD(sock), posix.SOL_SOCKET, posix.Sock_Option(SO_NOSIGPIPE), &one, size_of(one))
	}
	if net.set_blocking(sock, false) != nil { return {}, .Connect }

	sa := make_sockaddr(ep)
	fd := posix.FD(sock)
	if posix.connect(fd, (^posix.sockaddr)(&sa), posix.socklen_t(sa.ss_len)) != .OK {
		e := posix.errno()
		if e != .EINPROGRESS && e != .EINTR {
			if e == .ETIMEDOUT { return {}, .Timeout }
			return {}, .Connect
		}
		for {
			rem := deadline - time.tick_now()._nsec
			if rem <= 0 { return {}, .Timeout }
			ms := min((rem + 999_999) / 1_000_000, 100)
			pfd := posix.pollfd{fd = fd, events = {.OUT}}
			r := posix.poll(&pfd, 1, libc.int(ms))
			if r < 0 {
				if posix.errno() == .EINTR { continue }
				return {}, .Connect
			}
			if r > 0 { break }
		}
		soerr: libc.int
		slen := posix.socklen_t(size_of(soerr))
		if posix.getsockopt(fd, posix.SOL_SOCKET, .ERROR, &soerr, &slen) != .OK { return {}, .Connect }
		if soerr != 0 {
			if posix.Errno(soerr) == .ETIMEDOUT { return {}, .Timeout }
			return {}, .Connect
		}
	}
	if net.set_blocking(sock, true) != nil { return {}, .Connect }
	ok = true
	return sock, .None
}

@(private = "file")
dial_tcp :: proc(t: ^Target, deadline: i64) -> (sock: net.TCP_Socket, err: Error) {
	ep: net.Endpoint
	switch t.kind {
	case .Ip4:
		ep = net.Endpoint{address = net.IP4_Address(t.ip4), port = int(t.port)}
	case .Ip6:
		a: net.IP6_Address
		for i in 0 ..< 8 { a[i] = u16be(t.ip6[i]) }
		ep = net.Endpoint{address = a, port = int(t.port)}
	case .Dns:
		// DNS names are only reachable here for HTTPS; plaintext was refused.
		// Resolution is a blocking core:net call that cannot be interrupted;
		// the deadline is rechecked as soon as it returns.
		e4, rerr4 := net.resolve_ip4(t.host)
		if rerr4 == nil {
			ep = e4
		} else {
			e6, rerr6 := net.resolve_ip6(t.host)
			if rerr6 != nil { return {}, .Resolution }
			ep = e6
		}
		ep.port = int(t.port)
		if time.tick_now()._nsec >= deadline { return {}, .Timeout }
	}
	return connect_bounded(ep, deadline)
}

net_dial :: proc(user: rawptr, t: ^Target, l: Limits) -> (Conn, Error, Phase) {
	// Plaintext requires opt-in (checked in parse_uri) and a literal loopback.
	if !t.tls && (!t.loopback || t.kind == .Dns) { return {}, .Policy_Denied, .Dial }
	start := time.tick_now()._nsec
	deadline, dok := deadline_add(start, l.connect)
	if !dok { return {}, .Invalid_Input, .Dial }
	request_deadline, valid := deadline_add(start, l.request)
	if !valid {return {}, .Invalid_Input, .Dial}
	sock, derr := dial_tcp(t, deadline)
	if derr != .None { return {}, derr, .Dial }
	// Recheck the connected peer, not just the URI text.
	if !t.tls && !peer_is_loopback(sock) {
		net.close(sock)
		return {}, .Policy_Denied, .Dial
	}
	c, aerr := new(Tcp_Conn, context.allocator)
	if aerr != nil {
		net.close(sock)
		return {}, .Allocation, .Dial
	}
	c.sock = sock
	c.allocator = context.allocator
	if !tcp_set_timeout(c, time.Duration(max(deadline - time.tick_now()._nsec, 0))) {
		net.close(sock)
		free(c, c.allocator)
		return {}, .Timeout, .Dial
	}
	guard_start(&c.guard, sock, deadline)
	if t.tls {
		tconn, terr := tls_wrap(c, t, (^cert_store.Store)(user), deadline)
		if terr != .None { return {}, terr, .Handshake }
		guard_set_deadline(&c.guard, request_deadline)
		tconn.start = start
		return tconn, .None, .Handshake
	}
	guard_set_deadline(&c.guard, request_deadline)
	conn := Conn{
		user         = c,
		read         = tcp_read,
		write        = tcp_write,
		set_timeout  = tcp_set_timeout,
		set_deadline = tcp_set_deadline,
		close        = tcp_close,
		fired        = tcp_fired,
		start        = start,
	}
	return conn, .None, .Dial
}

tcp_fired :: proc(user: rawptr) -> bool {
	c := (^Tcp_Conn)(user)
	return guard_fired(&c.guard)
}
