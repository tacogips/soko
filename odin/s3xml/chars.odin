package s3xml

import "../decimal"

// Pure character, number and escaping helpers. Mirrored by the Lean model in
// proofs/Verified.lean.

// decode_scalar strictly decodes one UTF-8 scalar at s[i] (no overlongs, no
// surrogates, max U+10FFFF). width 0 means invalid.
decode_scalar :: proc(s: []u8, i: int) -> (r: rune, width: int) {
	b0 := s[i]
	switch {
	case b0 < 0x80:
		return rune(b0), 1
	case b0 >= 0xC2 && b0 <= 0xDF:
		if i + 1 >= len(s) || s[i + 1] & 0xC0 != 0x80 {return 0, 0}
		return rune(b0 & 0x1F) << 6 | rune(s[i + 1] & 0x3F), 2
	case b0 >= 0xE0 && b0 <= 0xEF:
		if i + 2 >= len(s) || s[i + 1] & 0xC0 != 0x80 || s[i + 2] & 0xC0 != 0x80 {return 0, 0}
		c := rune(b0 & 0x0F) << 12 | rune(s[i + 1] & 0x3F) << 6 | rune(s[i + 2] & 0x3F)
		if c < 0x800 || (c >= 0xD800 && c <= 0xDFFF) {return 0, 0}
		return c, 3
	case b0 >= 0xF0 && b0 <= 0xF4:
		if i + 3 >= len(s) ||
		   s[i + 1] & 0xC0 != 0x80 ||
		   s[i + 2] & 0xC0 != 0x80 ||
		   s[i + 3] & 0xC0 != 0x80 {return 0, 0}
		c :=
			rune(b0 & 0x07) << 18 |
			rune(s[i + 1] & 0x3F) << 12 |
			rune(s[i + 2] & 0x3F) << 6 |
			rune(s[i + 3] & 0x3F)
		if c < 0x10000 || c > 0x10FFFF {return 0, 0}
		return c, 4
	}
	return 0, 0
}

// XML 1.0 Char production.
is_xml_char :: proc(r: rune) -> bool {
	switch r {
	case 0x9, 0xA, 0xD, 0x20 ..= 0xD7FF, 0xE000 ..= 0xFFFD, 0x10000 ..= 0x10FFFF:
		return true
	}
	return false
}

valid_utf8 :: proc(s: []u8) -> bool {
	i := 0
	for i < len(s) {
		_, w := decode_scalar(s, i)
		if w == 0 {return false}
		i += w
	}
	return true
}

// valid_xml_text: valid UTF-8 whose every scalar is an XML 1.0 Char.
valid_xml_text :: proc(s: []u8) -> bool {
	i := 0
	for i < len(s) {
		if s[i] >= 0x20 && s[i] < 0x80 {
			i += 1
			continue
		}
		r, w := decode_scalar(s, i)
		if w == 0 || !is_xml_char(r) {return false}
		i += w
	}
	return true
}

is_xml_ws :: proc(b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\r' || b == '\n'
}

all_xml_ws :: proc(s: []u8) -> bool {
	for b in s {
		if !is_xml_ws(b) {return false}
	}
	return true
}

// encode_scalar writes r as UTF-8 into buf and returns the byte count.
encode_scalar :: proc(r: rune, buf: ^[4]u8) -> int {
	c := u32(r)
	switch {
	case c < 0x80:
		buf[0] = u8(c)
		return 1
	case c < 0x800:
		buf[0] = u8(0xC0 | c >> 6)
		buf[1] = u8(0x80 | c & 0x3F)
		return 2
	case c < 0x10000:
		buf[0] = u8(0xE0 | c >> 12)
		buf[1] = u8(0x80 | (c >> 6) & 0x3F)
		buf[2] = u8(0x80 | c & 0x3F)
		return 3
	}
	buf[0] = u8(0xF0 | c >> 18)
	buf[1] = u8(0x80 | (c >> 12) & 0x3F)
	buf[2] = u8(0x80 | (c >> 6) & 0x3F)
	buf[3] = u8(0x80 | c & 0x3F)
	return 4
}

Number_Error :: enum u8 {
	None,
	Syntax, // empty, sign other than leading '+', non-digit, whitespace
	Overflow, // digits only but value > max
}

// parse_unsigned: optional leading '+' then one or more ASCII digits. Each
// digit d is admitted only when 10*acc + d <= max: the proved step of odin/decimal.
parse_unsigned :: proc(text: string, max: u64) -> (value: u64, err: Number_Error) {
	i := 0
	if len(text) > 0 && text[0] == '+' {i = 1}
	if i >= len(text) {return 0, .Syntax}
	for ; i < len(text); i += 1 {
		c := text[i]
		if c < '0' || c > '9' {return 0, .Syntax}
		n := decimal.append_digit(value, u64(c - '0'), 10, max)
		if !n.ok {
			// Digits keep coming: remaining characters must still be digits to
			// report overflow rather than syntax.
			for j := i + 1; j < len(text); j += 1 {
				if text[j] < '0' || text[j] > '9' {return 0, .Syntax}
			}
			return 0, .Overflow
		}
		value = n.value
	}
	return value, .None
}

decimal_u32 :: proc(text: string) -> (v: u32, err: Number_Error) {
	x, e := parse_unsigned(text, u64(max(u32)))
	return u32(x), e
}

decimal_u64 :: proc(text: string) -> (v: u64, err: Number_Error) {
	return parse_unsigned(text, max(u64))
}

decimal_u16 :: proc(text: string) -> (v: u16, err: Number_Error) {
	x, e := parse_unsigned(text, u64(max(u16)))
	return u16(x), e
}

// hex_value of an ASCII hex digit, or -1.
hex_value :: proc(c: u8) -> int {
	switch c {
	case '0' ..= '9':
		return int(c - '0')
	case 'a' ..= 'f':
		return int(c - 'a') + 10
	case 'A' ..= 'F':
		return int(c - 'A') + 10
	}
	return -1
}

// url_decode_in_place decodes buf as S3 EncodingType=url (raw '+' -> ' ',
// each %HH -> one byte) into the front of buf and returns the new length.
// The result must be valid UTF-8. Never grows: n <= len(buf).
url_decode_in_place :: proc(buf: []u8) -> (n: int, ok: bool) {
	i, j := 0, 0
	for i < len(buf) {
		switch buf[i] {
		case '+':
			buf[j] = ' '
			i += 1
		case '%':
			if i + 2 >= len(buf) {return 0, false}
			h, l := hex_value(buf[i + 1]), hex_value(buf[i + 2])
			if h < 0 || l < 0 {return 0, false}
			buf[j] = u8(h << 4 | l)
			i += 3
		case:
			buf[j] = buf[i]
			i += 1
		}
		j += 1
	}
	if !valid_utf8(buf[:j]) {return 0, false}
	return j, true
}

// Output writer with a counting mode so the same emit code both measures and
// fills. `over` latches when the MAX_BYTES cap would be exceeded.
Writer :: struct {
	buf:      []u8,
	pos:      int,
	counting: bool,
	over:     bool,
}

put :: proc(w: ^Writer, s: string) {
	if w.over {return}
	if len(s) > MAX_BYTES - w.pos {
		w.over = true
		return
	}
	if !w.counting {copy(w.buf[w.pos:], s)}
	w.pos += len(s)
}

// put_escaped: & < > " ' by named reference, CR as &#13;.
put_escaped :: proc(w: ^Writer, s: string) {
	start := 0
	for i in 0 ..< len(s) {
		rep: string
		switch s[i] {
		case '&':
			rep = "&amp;"
		case '<':
			rep = "&lt;"
		case '>':
			rep = "&gt;"
		case '"':
			rep = "&quot;"
		case '\'':
			rep = "&apos;"
		case '\r':
			rep = "&#13;"
		case:
			continue
		}
		put(w, s[start:i])
		put(w, rep)
		start = i + 1
	}
	put(w, s[start:])
}

put_element :: proc(w: ^Writer, name: string, value: string) {
	put(w, "<")
	put(w, name)
	put(w, ">")
	put_escaped(w, value)
	put(w, "</")
	put(w, name)
	put(w, ">")
}
