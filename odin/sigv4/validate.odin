package sigv4

// Input validation. Everything here runs before any value is replaced,
// folded or interpolated, so a rejected field never reaches the output.

is_token_char :: proc(c: byte) -> bool {
	if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') {
		return true
	}
	switch c {
	case '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~':
		return true
	}
	return false
}

// is_token reports a nonempty RFC 9110 token (methods and header names).
is_token :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	for i in 0 ..< len(s) {
		if !is_token_char(s[i]) {
			return false
		}
	}
	return true
}

// valid_field_value rejects every ASCII control except horizontal tab, and DEL.
// This covers CR, LF and NUL. Bytes >= 0x80 pass through unchanged.
valid_field_value :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		c := s[i]
		if (c < 0x20 && c != '\t') || c == 0x7f {
			return false
		}
	}
	return true
}

// valid_scope_token is used for access key ids and regions: printable ASCII
// without whitespace, the scope delimiter '/', or the authorization delimiters
// ',' and '='.
valid_scope_token :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	for i in 0 ..< len(s) {
		c := s[i]
		if c <= 0x20 || c >= 0x7f || c == '/' || c == ',' || c == '=' {
			return false
		}
	}
	return true
}

valid_digest_hex :: proc(s: string) -> bool {
	if len(s) != 64 {
		return false
	}
	for i in 0 ..< 64 {
		if _, ok := hex_value(s[i]); !ok {
			return false
		}
	}
	return true
}

validate_credentials :: proc(creds: Credentials) -> Error {
	if !valid_scope_token(creds.access_key_id) {
		return .Invalid_Access_Key
	}
	if tok, ok := creds.session_token.?; ok {
		if len(tok) == 0 || !valid_field_value(tok) {
			return .Invalid_Token
		}
	}
	return .None
}

validate_region :: proc(region: string) -> Error {
	if !valid_scope_token(region) {
		return .Invalid_Region
	}
	return .None
}

validate_headers :: proc(headers: []Header) -> Error {
	for h in headers {
		if !is_token(h.name) {
			return .Invalid_Header_Name
		}
		if !valid_field_value(h.value) {
			return .Invalid_Header_Value
		}
	}
	return .None
}

// ---------------------------------------------------------------------------
// Host and authority

index_byte :: proc(s: string, c: byte) -> int {
	for i in 0 ..< len(s) {
		if s[i] == c {
			return i
		}
	}
	return -1
}

is_alnum :: proc(c: byte) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
}

valid_port :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	v := 0
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {
			return false
		}
		v = v * 10 + int(c - '0')
		if v > 65_535 {
			return false
		}
	}
	return true
}

valid_dns_host :: proc(host: string) -> bool {
	if len(host) == 0 || len(host) > 253 {
		return false
	}
	start := 0
	for i in 0 ..= len(host) {
		if i == len(host) || host[i] == '.' {
			label := host[start:i]
			start = i + 1
			if len(label) == 0 || len(label) > 63 {
				return false
			}
			if !is_alnum(label[0]) || !is_alnum(label[len(label) - 1]) {
				return false
			}
			for j in 0 ..< len(label) {
				if !is_alnum(label[j]) && label[j] != '-' {
					return false
				}
			}
		}
	}
	return true
}

// parse_ipv4 accepts exactly four decimal octets without leading zeros.
parse_ipv4 :: proc(s: string) -> bool {
	parts := 0
	start := 0
	for i in 0 ..= len(s) {
		if i == len(s) || s[i] == '.' {
			p := s[start:i]
			start = i + 1
			parts += 1
			if len(p) == 0 || len(p) > 3 || (len(p) > 1 && p[0] == '0') {
				return false
			}
			v := 0
			for j in 0 ..< len(p) {
				if p[j] < '0' || p[j] > '9' {
					return false
				}
				v = v * 10 + int(p[j] - '0')
			}
			if v > 255 {
				return false
			}
		}
	}
	return parts == 4
}

valid_hex_group :: proc(g: string) -> bool {
	if len(g) == 0 || len(g) > 4 {
		return false
	}
	for i in 0 ..< len(g) {
		if _, ok := hex_value(g[i]); !ok {
			return false
		}
	}
	return true
}

// count_ipv6_groups counts 16-bit groups; a dotted IPv4 tail counts as two.
count_ipv6_groups :: proc(s: string, allow_v4_tail: bool) -> (n: int, ok: bool) {
	if len(s) == 0 {
		return 0, true
	}
	start := 0
	for i in 0 ..= len(s) {
		if i == len(s) || s[i] == ':' {
			g := s[start:i]
			start = i + 1
			if i == len(s) && allow_v4_tail && index_byte(g, '.') >= 0 {
				if !parse_ipv4(g) {
					return 0, false
				}
				n += 2
			} else {
				if !valid_hex_group(g) {
					return 0, false
				}
				n += 1
			}
		}
	}
	return n, true
}

valid_ipv6 :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	dbl := -1
	for i in 0 ..< len(s) - 1 {
		if s[i] == ':' && s[i + 1] == ':' {
			dbl = i
			break
		}
	}
	if dbl < 0 {
		n, ok := count_ipv6_groups(s, true)
		return ok && n == 8
	}
	head := s[:dbl]
	tail := s[dbl + 2:]
	for i in 0 ..< len(tail) - 1 {
		if tail[i] == ':' && tail[i + 1] == ':' {
			return false
		}
	}
	hn, ok1 := count_ipv6_groups(head, false)
	tn, ok2 := count_ipv6_groups(tail, true)
	return ok1 && ok2 && hn + tn <= 7
}

// valid_authority accepts a DNS host (or IPv4 literal) or a bracketed IPv6
// address, with an optional decimal u16 port. Userinfo is rejected.
valid_authority :: proc(raw: string) -> bool {
	if len(raw) == 0 {
		return false
	}
	port := ""
	has_port := false
	if raw[0] == '[' {
		end := index_byte(raw, ']')
		if end < 0 || !valid_ipv6(raw[1:end]) {
			return false
		}
		rest := raw[end + 1:]
		if len(rest) > 0 {
			if rest[0] != ':' {
				return false
			}
			port = rest[1:]
			has_port = true
		}
	} else {
		host := raw
		colon := index_byte(raw, ':')
		if colon >= 0 {
			host = raw[:colon]
			port = raw[colon + 1:]
			has_port = true
		}
		if !valid_dns_host(host) {
			return false
		}
	}
	if has_port && !valid_port(port) {
		return false
	}
	return true
}

// ---------------------------------------------------------------------------
// Request targets

Uri_Parts :: struct {
	scheme:    string, // empty for origin-form
	authority: string, // empty for origin-form
	path:      string, // may be empty
	query:     string,
	has_query: bool,
	absolute:  bool,
}

// parse_uri splits `scheme://authority/path?query` or `/path?query`. It does
// no decoding. Spaces, controls, non-ASCII bytes and fragments are rejected.
parse_uri :: proc(uri: string) -> (p: Uri_Parts, err: Error) {
	if len(uri) == 0 {
		return p, .Invalid_Uri
	}
	for i in 0 ..< len(uri) {
		c := uri[i]
		if c <= 0x20 || c >= 0x7f || c == '#' {
			return p, .Invalid_Uri
		}
	}
	rest := uri
	if uri[0] != '/' {
		sep := -1
		for i in 0 ..< len(uri) - 2 {
			if uri[i] == ':' && uri[i + 1] == '/' && uri[i + 2] == '/' {
				sep = i
				break
			}
		}
		if sep <= 0 {
			return p, .Invalid_Uri
		}
		scheme := uri[:sep]
		if !((scheme[0] >= 'a' && scheme[0] <= 'z') || (scheme[0] >= 'A' && scheme[0] <= 'Z')) {
			return p, .Invalid_Uri
		}
		for i in 0 ..< len(scheme) {
			c := scheme[i]
			if !is_alnum(c) && c != '+' && c != '-' && c != '.' {
				return p, .Invalid_Uri
			}
		}
		after := uri[sep + 3:]
		end := len(after)
		for i in 0 ..< len(after) {
			if after[i] == '/' || after[i] == '?' {
				end = i
				break
			}
		}
		authority := after[:end]
		if !valid_authority(authority) {
			return p, .Invalid_Authority
		}
		p.scheme = scheme
		p.authority = authority
		p.absolute = true
		rest = after[end:]
	}
	q := index_byte(rest, '?')
	if q >= 0 {
		p.path = rest[:q]
		p.query = rest[q + 1:]
		p.has_query = true
	} else {
		p.path = rest
	}
	return p, .None
}

// ---------------------------------------------------------------------------
// Bucket names and object keys (soko-s3-core types.rs)

valid_bucket :: proc(s: string) -> bool {
	n := len(s)
	if n < 3 || n > 63 {
		return false
	}
	if !is_alnum(s[0]) || !is_alnum(s[n - 1]) {
		return false
	}
	for i in 0 ..< n {
		c := s[i]
		if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '.' || c == '-') {
			return false
		}
		if i + 1 < n {
			d := s[i + 1]
			if (c == '.' && (d == '.' || d == '-')) || (c == '-' && d == '.') {
				return false
			}
		}
	}
	return !parse_ipv4(s)
}

// decode_utf8 decodes one scalar. It rejects overlongs, surrogates and
// values above U+10FFFF.
decode_utf8 :: proc(s: string, i: int) -> (r: u32, width: int, ok: bool) {
	c := s[i]
	n := len(s) - i
	switch {
	case c < 0x80:
		return u32(c), 1, true
	case c >= 0xC2 && c <= 0xDF:
		if n < 2 || s[i + 1] & 0xC0 != 0x80 {
			return 0, 0, false
		}
		return u32(c & 0x1F) << 6 | u32(s[i + 1] & 0x3F), 2, true
	case c >= 0xE0 && c <= 0xEF:
		if n < 3 || s[i + 1] & 0xC0 != 0x80 || s[i + 2] & 0xC0 != 0x80 {
			return 0, 0, false
		}
		v := u32(c & 0x0F) << 12 | u32(s[i + 1] & 0x3F) << 6 | u32(s[i + 2] & 0x3F)
		if v < 0x800 || (v >= 0xD800 && v <= 0xDFFF) {
			return 0, 0, false
		}
		return v, 3, true
	case c >= 0xF0 && c <= 0xF4:
		if n < 4 || s[i + 1] & 0xC0 != 0x80 || s[i + 2] & 0xC0 != 0x80 || s[i + 3] & 0xC0 != 0x80 {
			return 0, 0, false
		}
		v :=
			u32(c & 0x07) << 18 |
			u32(s[i + 1] & 0x3F) << 12 |
			u32(s[i + 2] & 0x3F) << 6 |
			u32(s[i + 3] & 0x3F)
		if v < 0x10000 || v > 0x10FFFF {
			return 0, 0, false
		}
		return v, 4, true
	}
	return 0, 0, false
}

is_xml_1_0_char :: proc(r: u32) -> bool {
	switch {
	case r == 0x9 || r == 0xA || r == 0xD:
		return true
	case r >= 0x20 && r <= 0xD7FF:
		return true
	case r >= 0xE000 && r <= 0xFFFD:
		return true
	case r >= 0x10000 && r <= 0x10FFFF:
		return true
	}
	return false
}

// valid_object_key: 1..1024 bytes of UTF-8, every scalar an XML 1.0 character.
valid_object_key :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 1024 {
		return false
	}
	i := 0
	for i < len(s) {
		r, w, ok := decode_utf8(s, i)
		if !ok || !is_xml_1_0_char(r) {
			return false
		}
		i += w
	}
	return true
}
