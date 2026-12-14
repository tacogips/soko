package http

Host_Kind :: enum {
	Dns,
	Ip4,
	Ip6,
}

// Borrowed views into the caller's URI string.
Target :: struct {
	tls:       bool,
	authority: string, // exactly as written, including port and brackets
	host:      string, // without brackets or port
	port:      u16,
	kind:      Host_Kind,
	ip4:       [4]u8,
	ip6:       [8]u16,
	loopback:  bool, // literal 127.0.0.0/8 or ::1 only
	origin:    string, // original path and query, byte for byte
}

is_hex :: proc "contextless" (c: u8) -> bool {
	return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
}

is_alnum :: proc "contextless" (c: u8) -> bool {
	return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

is_token_char :: proc "contextless" (c: u8) -> bool {
	if is_alnum(c) { return true }
	switch c {
	case '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~': return true
	}
	return false
}

is_token :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 { return false }
	for i in 0 ..< len(s) {
		if !is_token_char(s[i]) { return false }
	}
	return true
}

// Strict dotted quad: four decimal parts, 1-3 digits, no leading zeros, <= 255.
parse_ip4 :: proc "contextless" (s: string) -> (out: [4]u8, ok: bool) {
	part := 0
	i := 0
	for part < 4 {
		start := i
		for i < len(s) && s[i] >= '0' && s[i] <= '9' { i += 1 }
		n := i - start
		if n == 0 || n > 3 { return {}, false }
		if n > 1 && s[start] == '0' { return {}, false }
		v := 0
		for k in start ..< i { v = v * 10 + int(s[k] - '0') }
		if v > 255 { return {}, false }
		out[part] = u8(v)
		part += 1
		if part < 4 {
			if i >= len(s) || s[i] != '.' { return {}, false }
			i += 1
		}
	}
	return out, i == len(s)
}

// Parses colon separated groups of 1-4 hex digits. An empty string is zero groups.
@(private = "file")
parse_groups :: proc "contextless" (s: string, dst: ^[8]u16, start: int) -> (n: int, ok: bool) {
	if len(s) == 0 { return 0, true }
	n = 0
	val := 0
	digits := 0
	for i in 0 ..= len(s) {
		if i == len(s) || s[i] == ':' {
			if digits == 0 { return 0, false }
			if start + n >= 8 { return 0, false }
			dst[start + n] = u16(val)
			n += 1
			val = 0
			digits = 0
			continue
		}
		d, dok := digit_value(s[i], 16)
		if !dok { return 0, false }
		digits += 1
		if digits > 4 { return 0, false }
		val = val * 16 + int(d)
	}
	return n, true
}

// Strict IPv6 literal without zone id or embedded IPv4.
parse_ip6 :: proc "contextless" (s: string) -> (out: [8]u16, ok: bool) {
	if len(s) < 2 { return {}, false }
	dbl := -1
	for i in 0 ..< len(s) - 1 {
		if s[i] == ':' && s[i + 1] == ':' {
			if dbl >= 0 { return {}, false }
			dbl = i
		}
	}
	if dbl < 0 {
		n, gok := parse_groups(s, &out, 0)
		return out, gok && n == 8
	}
	head, tail := s[:dbl], s[dbl + 2:]
	var_head: [8]u16
	nh, hok := parse_groups(head, &var_head, 0)
	if !hok { return {}, false }
	var_tail: [8]u16
	nt, tok := parse_groups(tail, &var_tail, 0)
	if !tok || nh + nt > 7 { return {}, false }
	for i in 0 ..< nh { out[i] = var_head[i] }
	for i in 0 ..< nt { out[8 - nt + i] = var_tail[i] }
	return out, true
}

valid_dns_name :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > 253 { return false }
	label := 0
	for i in 0 ..< len(s) {
		c := s[i]
		if c == '.' {
			if label == 0 || s[i - 1] == '-' { return false }
			label = 0
			continue
		}
		if !is_alnum(c) && c != '-' { return false }
		if label == 0 && c == '-' { return false }
		label += 1
		if label > 63 { return false }
	}
	return label > 0 && s[len(s) - 1] != '-'
}

// A final label made only of decimal digits, or a 0x-prefixed hex number, is
// how legacy resolvers spell an IPv4 address (`127.1`, `0x7f000001`). Such
// hosts are never DNS names here.
is_numeric_label :: proc "contextless" (l: string) -> bool {
	if len(l) == 0 { return false }
	digits := true
	for i in 0 ..< len(l) {
		if l[i] < '0' || l[i] > '9' { digits = false; break }
	}
	if digits { return true }
	if len(l) > 2 && l[0] == '0' && (l[1] == 'x' || l[1] == 'X') {
		for i in 2 ..< len(l) {
			if !is_hex(l[i]) { return false }
		}
		return true
	}
	return false
}

last_label :: proc "contextless" (s: string) -> string {
	for i := len(s) - 1; i >= 0; i -= 1 {
		if s[i] == '.' { return s[i + 1:] }
	}
	return s
}

all_digits_and_dots :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] != '.' && !(s[i] >= '0' && s[i] <= '9') { return false }
	}
	return len(s) > 0
}

// Validates an absolute URI and returns borrowed views. Plain HTTP requires
// both `allow_plain` and a literal loopback address; DNS names (including
// localhost) are refused for plaintext.
parse_uri :: proc(uri: string, allow_plain: bool) -> (t: Target, err: Error) {
	for i in 0 ..< len(uri) {
		c := uri[i]
		if c <= 0x20 || c >= 0x7f || c == '\\' || c == '#' { return {}, .Invalid_Input }
	}
	rest: string
	switch {
	case len(uri) > 8 && uri[:8] == "https://": t.tls = true; rest = uri[8:]
	case len(uri) > 7 && uri[:7] == "http://": rest = uri[7:]
	case: return {}, .Invalid_Input
	}
	end := len(rest)
	for i in 0 ..< len(rest) {
		if rest[i] == '/' || rest[i] == '?' { end = i; break }
	}
	t.authority = rest[:end]
	t.origin = rest[end:]
	if len(t.origin) == 0 || t.origin[0] != '/' { return {}, .Invalid_Input }
	// Escapes must be well formed; case is preserved.
	for i := 0; i < len(t.origin); i += 1 {
		if t.origin[i] == '%' {
			if i + 2 >= len(t.origin) { return {}, .Invalid_Input }
			if !is_hex(t.origin[i + 1]) || !is_hex(t.origin[i + 2]) { return {}, .Invalid_Input }
		}
	}
	auth := t.authority
	if len(auth) == 0 { return {}, .Invalid_Input }
	for i in 0 ..< len(auth) {
		if auth[i] == '@' { return {}, .Invalid_Input }
	}
	port_str: string
	has_port := false
	if auth[0] == '[' {
		close_at := -1
		for i in 0 ..< len(auth) {
			if auth[i] == ']' { close_at = i; break }
		}
		if close_at < 2 { return {}, .Invalid_Input }
		t.host = auth[1:close_at]
		after := auth[close_at + 1:]
		if len(after) > 0 {
			if after[0] != ':' { return {}, .Invalid_Input }
			port_str = after[1:]
			has_port = true
		}
		v6, ok := parse_ip6(t.host)
		if !ok { return {}, .Invalid_Input }
		t.kind = .Ip6
		t.ip6 = v6
		t.loopback = v6 == [8]u16{0, 0, 0, 0, 0, 0, 0, 1}
	} else {
		colon := -1
		for i in 0 ..< len(auth) {
			if auth[i] == ':' {
				if colon >= 0 { return {}, .Invalid_Input }
				colon = i
			}
		}
		if colon >= 0 {
			t.host = auth[:colon]
			port_str = auth[colon + 1:]
			has_port = true
		} else {
			t.host = auth
		}
		if all_digits_and_dots(t.host) || is_numeric_label(last_label(t.host)) {
			v4, ok := parse_ip4(t.host)
			if !ok { return {}, .Invalid_Input }
			t.kind = .Ip4
			t.ip4 = v4
			t.loopback = v4[0] == 127
		} else {
			if !valid_dns_name(t.host) { return {}, .Invalid_Input }
			t.kind = .Dns
		}
	}
	if has_port {
		if len(port_str) == 0 || len(port_str) > 5 { return {}, .Invalid_Input }
		if len(port_str) > 1 && port_str[0] == '0' { return {}, .Invalid_Input } // no leading zeros
		p, ok := parse_u64(port_str, 10)
		if !ok || p < 1 || p > 65535 { return {}, .Invalid_Input }
		t.port = u16(p)
	} else {
		t.port = t.tls ? 443 : 80
	}
	if !t.tls && (!allow_plain || !t.loopback) { return {}, .Policy_Denied }
	return t, .None
}
