package s3

import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import "../sigv4"

// Host_Kind classifies the authority host.
Host_Kind :: enum {
	Dns,
	Ipv4,
	Ipv6,
}

// Endpoint_Parts is a validated view into the endpoint string. Every string
// aliases the input and is valid only while the input is.
Endpoint_Parts :: struct {
	https:     bool,
	authority: string, // original host[:port], brackets kept
	host:      string, // host without port, brackets kept
	kind:      Host_Kind,
	port:      u16, // 0 when absent
	base:      string, // base path with only trailing slashes removed
	loopback:  bool, // literal 127/8 or ::1
}

// ---------------------------------------------------------------- hosts

parse_u16_port :: proc "contextless" (s: string) -> (p: u16, ok: bool) {
	if len(s) == 0 || len(s) > 5 { return 0, false }
	if len(s) > 1 && s[0] == '0' { return 0, false } // no leading zeros
	v := 0
	for c in transmute([]u8)s {
		if c < '0' || c > '9' { return 0, false }
		v = v * 10 + int(c - '0')
	}
	if v < 1 || v > 65535 { return 0, false }
	return u16(v), true
}

// strict_ipv4 accepts exactly four decimal octets 0-255 without leading zeros.
strict_ipv4 :: proc "contextless" (s: string) -> (b: [4]u8, ok: bool) {
	idx := 0
	i := 0
	for part in 0 ..< 4 {
		start := i
		v := 0
		for i < len(s) && s[i] >= '0' && s[i] <= '9' {
			v = v * 10 + int(s[i] - '0')
			if v > 255 { return {}, false }
			i += 1
		}
		n := i - start
		if n == 0 || n > 3 { return {}, false }
		if n > 1 && s[start] == '0' { return {}, false }
		b[idx] = u8(v)
		idx += 1
		if part < 3 {
			if i >= len(s) || s[i] != '.' { return {}, false }
			i += 1
		}
	}
	return b, i == len(s)
}

@(private = "file")
hex_digit :: proc "contextless" (c: u8) -> (v: u16, ok: bool) {
	switch {
	case c >= '0' && c <= '9': return u16(c - '0'), true
	case c >= 'a' && c <= 'f': return u16(c - 'a') + 10, true
	case c >= 'A' && c <= 'F': return u16(c - 'A') + 10, true
	}
	return 0, false
}

// groups_of parses colon-separated hex groups of one half of an IPv6 address.
// A group containing '.' is not hex and fails: dotted IPv4 tails are never
// accepted (see parse_ipv6).
@(private = "file")
groups_of :: proc "contextless" (part: string, out: ^[8]u16, n: ^int) -> bool {
	if len(part) == 0 { return true }
	start := 0
	for i in 0 ..= len(part) {
		if i == len(part) || part[i] == ':' {
			g := part[start:i]
			if len(g) == 0 || len(g) > 4 || n^ > 7 { return false }
			v: u16
			for c in transmute([]u8)g {
				d, ok := hex_digit(c)
				if !ok { return false }
				v = v << 4 | d
			}
			out[n^] = v
			n^ += 1
			start = i + 1
		}
	}
	return true
}

// parse_ipv6 parses the text between brackets. Zones and every embedded dotted
// IPv4 tail (including mapped ::ffff:a.b.c.d) are rejected, matching
// ../http/uri.odin which refuses them on every request.
parse_ipv6 :: proc "contextless" (s: string) -> (g: [8]u16, ok: bool) {
	if len(s) < 2 { return {}, false }
	dbl := -1
	for i in 0 ..< len(s) - 1 {
		if s[i] == ':' && s[i + 1] == ':' {
			if dbl >= 0 { return {}, false }
			dbl = i
		}
	}
	for i in 0 ..< len(s) - 2 {
		if s[i] == ':' && s[i + 1] == ':' && s[i + 2] == ':' { return {}, false }
	}
	if dbl < 0 {
		n := 0
		if !groups_of(s, &g, &n) || n != 8 { return {}, false }
		return g, true
	}
	hd, tl: [8]u16
	hn, tn: int
	if !groups_of(s[:dbl], &hd, &hn) { return {}, false }
	if !groups_of(s[dbl + 2:], &tl, &tn) { return {}, false }
	if hn + tn > 7 { return {}, false }
	for i in 0 ..< hn { g[i] = hd[i] }
	for i in 0 ..< tn { g[8 - tn + i] = tl[i] }
	return g, true
}

// valid_dns_name checks ASCII DNS labels (1-63, alnum and hyphen, no hyphen
// ends), total length at most 253, no trailing dot, and rejects ambiguous
// numeric names (all-digit or 0x last label).
valid_dns_name :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 253 { return false }
	start := 0
	for i in 0 ..= len(s) {
		if i == len(s) || s[i] == '.' {
			l := s[start:i]
			if len(l) == 0 || len(l) > 63 { return false }
			if l[0] == '-' || l[len(l) - 1] == '-' { return false }
			for c in transmute([]u8)l {
				ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-'
				if !ok { return false }
			}
			if i == len(s) {
				all_digit := true
				for c in transmute([]u8)l { if c < '0' || c > '9' { all_digit = false } }
				if all_digit { return false }
				if len(l) >= 2 && l[0] == '0' && (l[1] == 'x' || l[1] == 'X') { return false }
			}
			start = i + 1
		}
	}
	return true
}

@(private = "file")
all_digits_dots :: proc "contextless" (s: string) -> bool {
	for c in transmute([]u8)s { if !((c >= '0' && c <= '9') || c == '.') { return false } }
	return len(s) > 0
}

// ---------------------------------------------------------------- endpoint

// has_unsafe_byte rejects whitespace, controls, DEL, backslash and non-ASCII.
has_unsafe_byte :: proc "contextless" (s: string) -> bool {
	for c in transmute([]u8)s {
		if c <= 0x20 || c >= 0x7f || c == '\\' { return true }
	}
	return false
}

// valid_escapes requires every percent to start a %HH pair.
valid_escapes :: proc "contextless" (s: string) -> bool {
	i := 0
	for i < len(s) {
		if s[i] == '%' {
			if len(s) - i < 3 { return false }
			if _, ok := hex_digit(s[i + 1]); !ok { return false }
			if _, ok := hex_digit(s[i + 2]); !ok { return false }
			i += 3
		} else {
			i += 1
		}
	}
	return true
}

// parse_endpoint validates an endpoint string (invariant 1).
parse_endpoint :: proc(url: string) -> (p: Endpoint_Parts, err: Error) {
	if has_unsafe_byte(url) { return {}, .Invalid_Endpoint }
	rest: string
	switch {
	case len(url) > 8 && strings.equal_fold(url[:8], "https://"):
		p.https = true
		rest = url[8:]
	case len(url) > 7 && strings.equal_fold(url[:7], "http://"):
		rest = url[7:]
	case:
		return {}, .Invalid_Endpoint
	}
	// Query, even empty, and fragment are rejected anywhere.
	for c in transmute([]u8)rest { if c == '?' || c == '#' { return {}, .Invalid_Endpoint } }
	slash := strings.index_byte(rest, '/')
	auth := rest
	path := ""
	if slash >= 0 {
		auth = rest[:slash]
		path = rest[slash:]
	}
	if len(auth) == 0 { return {}, .Invalid_Endpoint }
	for c in transmute([]u8)auth { if c == '@' { return {}, .Invalid_Endpoint } }
	p.authority = auth

	host := auth
	port_s := ""
	if auth[0] == '[' {
		close := strings.index_byte(auth, ']')
		if close < 0 { return {}, .Invalid_Endpoint }
		inner := auth[1:close]
		g, ok := parse_ipv6(inner)
		if !ok { return {}, .Invalid_Endpoint }
		p.kind = .Ipv6
		p.loopback = g == [8]u16{0, 0, 0, 0, 0, 0, 0, 1}
		host = auth[:close + 1]
		after := auth[close + 1:]
		if len(after) > 0 {
			if after[0] != ':' { return {}, .Invalid_Endpoint }
			port_s = after[1:]
			if len(port_s) == 0 { return {}, .Invalid_Endpoint }
		}
	} else {
		colon := strings.index_byte(auth, ':')
		if colon >= 0 {
			host = auth[:colon]
			port_s = auth[colon + 1:]
			if len(port_s) == 0 || strings.index_byte(port_s, ':') >= 0 { return {}, .Invalid_Endpoint }
		}
		if all_digits_dots(host) {
			v4, ok := strict_ipv4(host)
			if !ok { return {}, .Invalid_Endpoint }
			p.kind = .Ipv4
			p.loopback = v4[0] == 127
		} else {
			if !valid_dns_name(host) { return {}, .Invalid_Endpoint }
			p.kind = .Dns
		}
	}
	if len(port_s) > 0 {
		pv, ok := parse_u16_port(port_s)
		if !ok { return {}, .Invalid_Endpoint }
		p.port = pv
	}
	p.host = host

	if !valid_escapes(path) { return {}, .Invalid_Endpoint }
	end := len(path)
	for end > 0 && path[end - 1] == '/' { end -= 1 }
	p.base = path[:end]
	return p, .None
}

// check_trust applies the plain-HTTP rule: explicit opt-in and a literal
// loopback address. localhost and mapped addresses are rejected by
// construction because they are neither strict IPv4 127/8 nor ::1.
check_trust :: proc(p: Endpoint_Parts, allow_plain: bool) -> Error {
	if p.https { return .None }
	if !allow_plain || !p.loopback { return .Plain_Http_Not_Allowed }
	return .None
}

// valid_region requires a nonempty scope-safe ASCII token.
valid_region :: proc "contextless" (r: string) -> bool {
	if len(r) == 0 || len(r) > 64 { return false }
	for c in transmute([]u8)r {
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_'
		if !ok { return false }
	}
	return true
}

// ---------------------------------------------------------------- names

valid_bucket :: proc "contextless" (b: string) -> bool {
	if len(b) < MIN_BUCKET_LEN || len(b) > MAX_BUCKET_LEN { return false }
	alnum :: proc "contextless" (c: u8) -> bool {
		return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
	}
	if !alnum(b[0]) || !alnum(b[len(b) - 1]) { return false }
	for i in 0 ..< len(b) {
		c := b[i]
		if !(alnum(c) || c == '.' || c == '-') { return false }
		if i > 0 {
			p := b[i - 1]
			if c == '.' && (p == '.' || p == '-') { return false }
			if c == '-' && p == '.' { return false }
		}
	}
	if _, ok := strict_ipv4(b); ok { return false }
	return true
}

// xml_char reports whether r is an XML 1.0 character.
xml_char :: proc "contextless" (r: rune) -> bool {
	switch {
	case r == 0x9 || r == 0xA || r == 0xD: return true
	case r >= 0x20 && r <= 0xD7FF:         return true
	case r >= 0xE000 && r <= 0xFFFD:       return true
	case r >= 0x10000 && r <= 0x10FFFF:    return true
	}
	return false
}

valid_key :: proc(k: string) -> bool {
	if len(k) < 1 || len(k) > MAX_KEY_LEN { return false }
	i := 0
	for i < len(k) {
		r, w := utf8.decode_rune_in_string(k[i:])
		if r == utf8.RUNE_ERROR && w <= 1 { return false }
		if !xml_char(r) { return false }
		i += w
	}
	return true
}

// ---------------------------------------------------------------- addressing

// Target is the exact wire identity of one request. Strings are owned by the
// allocator passed to build_target and freed with target_destroy.
Target :: struct {
	host:      string, // Host header value, byte-identical to the URI authority
	path:      string, // absolute path, never empty
	query:     string, // without '?', "" when absent
	uri:       string, // scheme://host + path + optional ?query
}

Page_Query :: struct {
	prefix:             Maybe(string),
	delimiter:          Maybe(string),
	continuation_token: Maybe(string),
	start_after:        Maybe(string),
	max_keys:           Maybe(u32),
}

put_u64 :: proc(b: ^sigv4.Buf, v: u64) {
	tmp: [20]u8
	i := len(tmp)
	x := v
	if x == 0 {
		i -= 1
		tmp[i] = '0'
	}
	for x > 0 {
		i -= 1
		tmp[i] = u8('0' + x % 10)
		x /= 10
	}
	sigv4.buf_put(b, tmp[i:])
}

// build_query assembles the ListObjectsV2 query (invariant 4).
build_query :: proc(b: ^sigv4.Buf, q: Page_Query) {
	sigv4.buf_put_string(b, "list-type=2")
	add :: proc(b: ^sigv4.Buf, name: string, v: Maybe(string)) {
		if s, ok := v.?; ok {
			sigv4.buf_put_byte(b, '&')
			sigv4.buf_put_string(b, name)
			sigv4.buf_put_byte(b, '=')
			sigv4.encode_into(b, transmute([]u8)s, false)
		}
	}
	add(b, "prefix", q.prefix)
	add(b, "delimiter", q.delimiter)
	add(b, "continuation-token", q.continuation_token)
	add(b, "start-after", q.start_after)
	if m, ok := q.max_keys.?; ok {
		sigv4.buf_put_string(b, "&max-keys=")
		put_u64(b, u64(m))
	}
}

// build_target computes authority, path and URI. `object` selects an object
// target; `query` is appended only for list operations.
build_target :: proc(
	p: Endpoint_Parts,
	addressing: Addressing,
	bucket: string,
	object: Maybe(string),
	query: Maybe(Page_Query),
	allocator := context.allocator,
) -> (t: Target, err: Error) {
	if !valid_bucket(bucket) { return {}, .Invalid_Bucket }
	if k, ok := object.?; ok && !valid_key(k) { return {}, .Invalid_Key }

	host_b, path_b, query_b, uri_b: sigv4.Buf
	sigv4.buf_init(&host_b, allocator)
	sigv4.buf_init(&path_b, allocator)
	sigv4.buf_init(&query_b, allocator)
	sigv4.buf_init(&uri_b, allocator)
	defer sigv4.buf_destroy(&host_b)
	defer sigv4.buf_destroy(&path_b)
	defer sigv4.buf_destroy(&query_b)
	defer sigv4.buf_destroy(&uri_b)

	switch addressing {
	case .Path_Style:
		sigv4.buf_put_string(&host_b, p.authority)
		sigv4.buf_put_string(&path_b, p.base)
		sigv4.buf_put_byte(&path_b, '/')
		sigv4.buf_put_string(&path_b, bucket)
	case .Virtual_Host:
		if p.kind != .Dns { return {}, .Invalid_Endpoint }
		// The bucket may contain dots: validate the combined label set (host
		// without port) before building the authority.
		if len(bucket) + 1 + len(p.host) > 253 { return {}, .Invalid_Endpoint }
		cbuf: [253]u8 // length bounded by the check above
		n := copy(cbuf[:], transmute([]u8)bucket)
		cbuf[n] = '.'
		n += 1
		n += copy(cbuf[n:], transmute([]u8)p.host)
		if !valid_dns_name(string(cbuf[:n])) { return {}, .Invalid_Endpoint }
		sigv4.buf_put_string(&host_b, bucket)
		sigv4.buf_put_byte(&host_b, '.')
		sigv4.buf_put_string(&host_b, p.authority)
		sigv4.buf_put_string(&path_b, p.base)
	}
	if k, ok := object.?; ok {
		sigv4.buf_put_byte(&path_b, '/')
		sigv4.encode_into(&path_b, transmute([]u8)k, true)
	}
	if len(path_b.data) == 0 { sigv4.buf_put_byte(&path_b, '/') }
	if q, ok := query.?; ok { build_query(&query_b, q) }

	sigv4.buf_put_string(&uri_b, p.https ? "https://" : "http://")
	sigv4.buf_put_string(&uri_b, string(host_b.data[:]))
	sigv4.buf_put_string(&uri_b, string(path_b.data[:]))
	if len(query_b.data) > 0 {
		sigv4.buf_put_byte(&uri_b, '?')
		sigv4.buf_put_string(&uri_b, string(query_b.data[:]))
	}
	for e in ([?]sigv4.Error{host_b.err, path_b.err, query_b.err, uri_b.err}) {
		if e == .Allocation { return {}, .Allocation }
		if e != .None { return {}, .Limit }
	}
	cerr: Error
	if t.host, cerr = clone_bytes(host_b.data[:], allocator); cerr != .None { return {}, cerr }
	if t.path, cerr = clone_bytes(path_b.data[:], allocator); cerr != .None {
		target_destroy(&t, allocator)
		return {}, cerr
	}
	if t.query, cerr = clone_bytes(query_b.data[:], allocator); cerr != .None {
		target_destroy(&t, allocator)
		return {}, cerr
	}
	if t.uri, cerr = clone_bytes(uri_b.data[:], allocator); cerr != .None {
		target_destroy(&t, allocator)
		return {}, cerr
	}
	return t, .None
}

// build_service_target is the service itself, not a bucket: the host of the endpoint in both
// addressing modes, and its base path. Free with target_destroy.
@(private)
build_service_target :: proc(p: Endpoint_Parts, allocator: mem.Allocator) -> (t: Target, err: Error) {
	path := p.base if len(p.base) > 0 else "/"
	made: Target
	if made.host, err = dup(p.authority, allocator); err != .None { return {}, err }
	if made.path, err = dup(path, allocator); err != .None {
		target_destroy(&made, allocator)
		return {}, err
	}
	uri, e := strings.concatenate({p.https ? "https://" : "http://", p.authority, path}, allocator)
	if e != nil {
		target_destroy(&made, allocator)
		return {}, .Allocation
	}
	made.uri = uri
	return made, .None
}

target_destroy :: proc(t: ^Target, allocator := context.allocator) {
	if len(t.host) > 0 { delete(t.host, allocator) }
	if len(t.path) > 0 { delete(t.path, allocator) }
	if len(t.query) > 0 { delete(t.query, allocator) }
	if len(t.uri) > 0 { delete(t.uri, allocator) }
	t^ = {}
}

clone_bytes :: proc(b: []u8, allocator := context.allocator) -> (s: string, err: Error) {
	if len(b) == 0 { return "", .None }
	m, e := make([]u8, len(b), allocator)
	if e != nil { return "", .Allocation }
	copy(m, b)
	return string(m), .None
}
