package s3

import "core:crypto/cert_store"
import "core:encoding/pem"
import "core:mem"
import "core:strings"
import "core:time"
import "../../vendor/odin-http-client/odin/http"

CA_BUNDLE_MAX :: 4 << 20

@(private)
Trust :: struct {
	store: cert_store.Store,
	allocator: mem.Allocator,
	dial: type_of(http.Dialer{}.dial),
	tick: proc() -> i64,
}

// Checks an optional client CA bundle without retaining any material.
ca_bundle_check :: proc(pem, path: Maybe(string), allocator := context.allocator) -> Error {
	trust, err := trust_create(pem, path, allocator)
	trust_destroy(trust)
	return err
}

@(private)
trust_create :: proc(inline_pem, path: Maybe(string), allocator: mem.Allocator) -> (^Trust, Error) {
	text, has_text := inline_pem.?
	file, has_file := path.?
	if has_text && has_file { return nil, .Invalid_Input }
	if !has_text && !has_file { return nil, .None }
	contents: []u8
	if has_file {
		if file == "" { return nil, .Invalid_Input }
		e: Error
		contents, e = read_bounded_file(file, CA_BUNDLE_MAX, allocator)
		if e != .None { return nil, e }
		text = string(contents)
	}
	defer if contents != nil { delete(contents, allocator) }
	if len(text) > CA_BUNDLE_MAX { return nil, .Limit }
	if len(text) == 0 { return nil, .Invalid_Input }

	// lifetime: the Client owns the store after publication. Workers borrow it.
	trust, ae := new(Trust, allocator)
	if ae != nil { return nil, .Allocation }
	trust.allocator = allocator
	trust.dial = http.net_dial
	trust.tick = proc() -> i64 { return time.tick_now()._nsec }
	cert_store.init(&trust.store, allocator)
	ready := false
	defer if !ready { trust_destroy(trust) }

	blocks := 0
	rest := transmute([]byte)text
	for len(rest) > 0 {
		// lifetime: this iteration owns the decoded block. The store copies its DER.
		block, next, decode_error := pem.decode(rest, allocator)
		if decode_error != nil {
			if _, oom := decode_error.(mem.Allocator_Error); oom { return nil, .Allocation }
			return nil, .Invalid_Input
		}
		if block == nil { break }
		defer pem.block_delete(block)
		if block.label != pem.LABEL_CERTIFICATE { return nil, .Invalid_Input }
		if e := cert_store.append_der(&trust.store, pem.block_bytes(block)); e != nil {
			if _, oom := e.(mem.Allocator_Error); oom { return nil, .Allocation }
			return nil, .Invalid_Input
		}
		blocks += 1
		rest = next
	}
	if blocks == 0 || strings.count(text, "-----BEGIN ") != blocks || strings.count(text, "-----END ") != blocks {
		return nil, .Invalid_Input
	}
	ready = true
	return trust, .None
}

@(private)
trust_destroy :: proc(trust: ^Trust) {
	if trust == nil { return }
	cert_store.destroy(&trust.store)
	free(trust, trust.allocator)
}

@(private)
trust_dial :: proc(user: rawptr, target: ^http.Target, limits: http.Limits) -> (http.Conn, http.Error, http.Phase) {
	// lifetime: perform_with borrows the Client's immutable trust through the exchange.
	trust := (^Trust)(user)
	if !target.tls { return trust.dial(nil, target, limits) }

	start := trust.tick()
	deadline, valid := http.deadline_add(start, limits.request)
	if !valid { return {}, .Invalid_Input, .Dial }
	conn, err, phase := trust.dial(&trust.store, target, limits)
	if err == .Tls_Validation && phase == .Handshake {
		elapsed := time.Duration(trust.tick() - start)
		if elapsed >= min(limits.connect, limits.request) { return {}, .Timeout, phase }
		remaining := limits
		remaining.connect -= elapsed
		remaining.request -= elapsed
		conn, err, phase = trust.dial(nil, target, remaining)
	}
	if err != .None { return {}, err, phase }
	if trust.tick() - start >= i64(min(limits.connect, limits.request)) {
		if conn.close != nil { conn.close(conn.user) }
		return {}, .Timeout, phase
	}
	conn.start = start
	if conn.set_deadline != nil { conn.set_deadline(conn.user, deadline) }
	return conn, .None, phase
}
