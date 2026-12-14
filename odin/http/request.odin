package http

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

	buf := make([dynamic]u8, 0, 512, allocator)
	ok := true
	put :: proc(b: ^[dynamic]u8, s: string, ok: ^bool) {
		if len(b^) + len(s) > MAX_HEAD_BYTES { ok^ = false; return }
		_, e := append(b, ..transmute([]u8)s)
		if e != nil { ok^ = false }
	}
	put(&buf, method_name(method), &ok)
	put(&buf, " ", &ok)
	put(&buf, t.origin, &ok)
	put(&buf, " HTTP/1.1\r\n", &ok)
	for f in headers {
		put(&buf, f.name, &ok)
		put(&buf, ": ", &ok)
		put(&buf, f.value, &ok)
		put(&buf, "\r\n", &ok)
	}
	if need_cl {
		digits: [20]u8
		n := 0
		v := body_len
		if v == 0 { digits[0] = '0'; n = 1 }
		for v > 0 { digits[n] = u8('0' + v % 10); n += 1; v /= 10 }
		put(&buf, "Content-Length: ", &ok)
		for i := n - 1; i >= 0; i -= 1 { put(&buf, string(digits[i:i + 1]), &ok) }
		put(&buf, "\r\n", &ok)
	}
	put(&buf, "Connection: close\r\n\r\n", &ok)
	if !ok {
		delete(buf)
		// Distinguish oversize from allocation failure conservatively as Limit.
		return nil, .Limit
	}
	return buf[:], .None
}
