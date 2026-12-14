package http

import "core:fmt"
import "core:net"
import "core:crypto/cert_store"
import "core:time"

// Plain TCP stream over core:net. Used directly for authorized loopback HTTP
// and as the carrier below TLS.
Tcp_Conn :: struct {
	sock: net.TCP_Socket,
}

tcp_read :: proc(user: rawptr, buf: []u8) -> (int, Io_Status) {
	c := (^Tcp_Conn)(user)
	n, err := net.recv_tcp(c.sock, buf)
	if err != .None {
		if err == .Timeout { return 0, .Timeout }
		return 0, .Error
	}
	if n == 0 { return 0, .Eof }
	return n, .Ok
}

tcp_write :: proc(user: rawptr, buf: []u8) -> (int, Io_Status) {
	c := (^Tcp_Conn)(user)
	n, err := net.send_tcp(c.sock, buf)
	if err != .None {
		if err == .Timeout { return 0, .Timeout }
		return 0, .Error
	}
	return n, .Ok
}

tcp_set_timeout :: proc(user: rawptr, d: time.Duration) {
	c := (^Tcp_Conn)(user)
	net.set_option(c.sock, .Receive_Timeout, d)
	net.set_option(c.sock, .Send_Timeout, d)
}

tcp_close :: proc(user: rawptr) {
	c := (^Tcp_Conn)(user)
	net.close(c.sock)
	free(c)
}

// A nil store selects OS roots. A custom store is borrowed through perform_with.
net_dialer :: proc(store: ^cert_store.Store = nil) -> Dialer {
	return Dialer{user = store, dial = net_dial}
}

@(private = "file")
dial_tcp :: proc(t: ^Target) -> (sock: net.TCP_Socket, err: Error) {
	e: net.Network_Error
	switch t.kind {
	case .Ip4:
		sock, e = net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Address(t.ip4), port = int(t.port)})
	case .Ip6:
		a: net.IP6_Address
		for i in 0 ..< 8 { a[i] = u16be(t.ip6[i]) }
		sock, e = net.dial_tcp_from_endpoint(net.Endpoint{address = a, port = int(t.port)})
	case .Dns:
		// DNS names are only reachable here for HTTPS; plaintext was refused.
		hp := fmt.tprintf("%s:%d", t.host, t.port)
		sock, e = net.dial_tcp_from_hostname_and_port_string(hp)
	}
	if e != nil { return {}, .Connect }
	return sock, .None
}

net_dial :: proc(user: rawptr, t: ^Target, l: Limits) -> (Conn, Error, Phase) {
	// Plaintext requires opt-in (checked in parse_uri) and a literal loopback.
	if !t.tls && (!t.loopback || t.kind == .Dns) { return {}, .Policy_Denied, .Dial }
	sock, derr := dial_tcp(t)
	if derr != .None { return {}, derr, .Dial }
	c := new(Tcp_Conn)
	c.sock = sock
	conn := Conn{user = c, read = tcp_read, write = tcp_write, set_timeout = tcp_set_timeout, close = tcp_close}
	tcp_set_timeout(c, l.connect)
	if t.tls {
		tconn, terr := tls_wrap(c, t, (^cert_store.Store)(user))
		if terr != .None { return {}, terr, .Handshake }
		return tconn, .None, .Handshake
	}
	return conn, .None, .Dial
}
