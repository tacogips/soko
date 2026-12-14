package http

import "base:runtime"
import "core:mem"

eq_fold :: proc "contextless" (a, b: string) -> bool {
	if len(a) != len(b) { return false }
	for i in 0 ..< len(a) {
		x, y := a[i], b[i]
		if x >= 'A' && x <= 'Z' { x += 32 }
		if y >= 'A' && y <= 'Z' { y += 32 }
		if x != y { return false }
	}
	return true
}

trim_ows :: proc "contextless" (s: string) -> string {
	lo, hi := 0, len(s)
	for lo < hi && (s[lo] == ' ' || s[lo] == '\t') { lo += 1 }
	for hi > lo && (s[hi - 1] == ' ' || s[hi - 1] == '\t') { hi -= 1 }
	return s[lo:hi]
}

// Field values: no controls except HTAB; CR, LF, NUL and DEL are rejected.
valid_field_value :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		c := s[i]
		if (c < 0x20 && c != '\t') || c == 0x7f { return false }
	}
	return true
}

method_name :: proc "contextless" (m: Method) -> string {
	switch m {
	case .GET: return "GET"
	case .HEAD: return "HEAD"
	case .PUT: return "PUT"
	case .POST: return "POST"
	case .DELETE: return "DELETE"
	}
	return ""
}

// Builds the exact request head. Header names and values are copied
// byte-for-byte in input order. Content-Length is validated against the exact
// source length or appended when absent. Nothing is trimmed, folded or sorted.
build_request_head :: proc(
	method: Method,
	t: ^Target,
	headers: []Field,
	body_len: u64,
	allocator: mem.Allocator,
) -> (head: []u8, err: Error) {
	if method == .HEAD && body_len != 0 { return nil, .Invalid_Input }
	host_count := 0
	cl_count := 0
	for f in headers {
		if !is_token(f.name) || !valid_field_value(f.value) { return nil, .Invalid_Input }
		switch {
		case eq_fold(f.name, "connection"), eq_fold(f.name, "upgrade"), eq_fold(f.name, "expect"),
		     eq_fold(f.name, "trailer"), eq_fold(f.name, "transfer-encoding"):
			return nil, .Invalid_Input
		case eq_fold(f.name, "host"):
			host_count += 1
			if f.value != t.authority { return nil, .Invalid_Input }
		case eq_fold(f.name, "content-length"):
			cl_count += 1
			v, ok := parse_u64(trim_ows(f.value), 10)
			if !ok || v != body_len { return nil, .Invalid_Input }
		}
	}
	if host_count != 1 || cl_count > 1 { return nil, .Invalid_Input }
	need_cl := cl_count == 0 && (body_len > 0 || method == .PUT || method == .POST)

	// Outbound bounds mirror the inbound ones: 64 KiB head, 8 KiB line
	// (including CRLF), 128 fields (including the two generated ones).
	generated := 1 + (need_cl ? 1 : 0)
	if len(headers) + generated > MAX_FIELDS { return nil, .Limit }
	// "<METHOD> <target> HTTP/1.1\r\n"
	if len(method_name(method)) + 1 + len(t.origin) + len(" HTTP/1.1\r\n") > MAX_LINE_BYTES { return nil, .Limit }
	for f in headers {
		if len(f.name) + 2 + len(f.value) + 2 > MAX_LINE_BYTES { return nil, .Limit }
	}

	b: Head_Builder
	merr: runtime.Allocator_Error
	b.buf, merr = make([dynamic]u8, 0, 512, allocator)
	if merr != nil { return nil, .Allocation }
	head_put(&b, method_name(method))
	head_put(&b, " ")
	head_put(&b, t.origin)
	head_put(&b, " HTTP/1.1\r\n")
	for f in headers {
		head_put(&b, f.name)
		head_put(&b, ": ")
		head_put(&b, f.value)
		head_put(&b, "\r\n")
	}
	if need_cl {
		digits: [20]u8
		n := 0
		v := body_len
		if v == 0 { digits[0] = '0'; n = 1 }
		for v > 0 { digits[n] = u8('0' + v % 10); n += 1; v /= 10 }
		head_put(&b, "Content-Length: ")
		for i := n - 1; i >= 0; i -= 1 { head_put(&b, string(digits[i:i + 1])) }
		head_put(&b, "\r\n")
	}
	head_put(&b, "Connection: close\r\n\r\n")
	defer delete(b.buf)
	if b.err != .None { return nil, b.err }
	// Hand out an exactly sized slice so `delete(head, allocator)` frees the
	// same byte count that was allocated.
	out, oerr := make([]u8, len(b.buf), allocator)
	if oerr != nil { return nil, .Allocation }
	copy(out, b.buf[:])
	return out, .None
}

@(private = "file")
Head_Builder :: struct {
	buf: [dynamic]u8,
	err: Error,
}

@(private = "file")
head_put :: proc(b: ^Head_Builder, s: string) {
	if b.err != .None { return }
	if len(b.buf) + len(s) > MAX_HEAD_BYTES { b.err = .Limit; return }
	if _, e := append(&b.buf, ..transmute([]u8)s); e != nil { b.err = .Allocation }
}
