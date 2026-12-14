package http

import "core:crypto/tls"
import "core:net"
import "core:time"

import "core:crypto/cert_store"

Tls_Conn :: struct {
	tcp:  ^Tcp_Conn,
	sock: tls.Socket, // must stay at a stable address after the handshake
}

tls_read :: proc(user: rawptr, buf: []u8) -> (int, Io_Status) {
	c := (^Tls_Conn)(user)
	n, err := tls.recv(&c.sock, buf)
	if err != nil { return 0, .Error }
	if n == 0 { return 0, .Eof }
	return n, .Ok
}

tls_write :: proc(user: rawptr, buf: []u8) -> (int, Io_Status) {
	c := (^Tls_Conn)(user)
	n, err := tls.send(&c.sock, buf)
	if err != nil { return 0, .Error }
	return n, .Ok
}

tls_set_timeout :: proc(user: rawptr, d: time.Duration) {
	c := (^Tls_Conn)(user)
	tcp_set_timeout(c.tcp, d)
}

// tls.close owns the TCP socket after a successful handshake.
tls_close :: proc(user: rawptr) {
	c := (^Tls_Conn)(user)
	tls.close(&c.sock)
	free(c.tcp)
	free(c)
}

// Host verification uses the original host with the OS trust store (nil
// store, verification on, no secret logger). No fallback on failure.
tls_wrap :: proc(c: ^Tcp_Conn, t: ^Target, store: ^cert_store.Store) -> (Conn, Error) {
	tc := new(Tls_Conn)
	tc.tcp = c
	herr := tls.client_handshake(&tc.sock, c.sock, t.host, store)
	if herr != nil {
		net.close(c.sock)
		free(c)
		free(tc)
		return {}, .Tls_Validation
	}
	return Conn{user = tc, read = tls_read, write = tls_write, set_timeout = tls_set_timeout, close = tls_close}, .None
}
