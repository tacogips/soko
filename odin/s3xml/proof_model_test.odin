#+test
package s3xml

import "core:testing"

// proofs/Verified.lean proves escaping and URL decoding for definitions of its own. These tests
// compare the shipped procedures with the same definitions, written again here, on every input of
// a small set. The numbers are proved on the shipped step in odin/decimal; its loops are tested here.

// Counts through every text of `alphabet` in buf. False: all seen.
@(private = "file")
next_text :: proc(alphabet: string, digits: []int, buf: []u8) -> bool {
	for i in 0 ..< len(digits) {
		digits[i] += 1
		if digits[i] < len(alphabet) {
			buf[i] = alphabet[digits[i]]
			return true
		}
		digits[i] = 0
		buf[i] = alphabet[0]
	}
	return false
}

// `escChar` of the Lean file.
@(private = "file")
model_escape :: proc(c: rune) -> string {
	switch c {
	case 38: return "&amp;"
	case 60: return "&lt;"
	case 62: return "&gt;"
	case 34: return "&quot;"
	case 39: return "&apos;"
	case 13: return "&#13;"
	}
	return ""
}

@(test)
escape_is_the_lean_definition :: proc(t: ^testing.T) {
	seen := 0
	for c in rune(0) ..= 255 {
		if !is_xml_char(c) { continue }
		seen += 1
		raw: [4]u8
		text := string(raw[:encode_scalar(c, &raw)])
		buf: [16]u8
		w := Writer{buf = buf[:]}
		// Between two letters, so that a lost neighbour shows.
		put_escaped(&w, "a")
		put_escaped(&w, text)
		put_escaped(&w, "b")
		want := model_escape(c)
		if want == "" { want = text }
		got := string(buf[:w.pos])
		ok := len(got) == len(want) + 2 && got[0] == 'a' && got[1:len(got) - 1] == want && got[len(got) - 1] == 'b'
		testing.expectf(t, ok, "scalar %d: %q", c, got)
	}
	testing.expect_value(t, seen, 256 - 29)
}

// `hexVal` and `UrlDec` of the Lean file: one rule per step, and no rule means refusal.
@(private = "file")
model_hex :: proc(c: u8) -> (v: u8, ok: bool) {
	if 48 <= c && c <= 57 { return c - 48, true }
	if 65 <= c && c <= 70 { return c - 55, true }
	if 97 <= c && c <= 102 { return c - 87, true }
	return 0, false
}

@(private = "file")
model_url :: proc(s: []u8, out: []u8) -> (n: int, ok: bool) {
	if len(s) == 0 { return 0, true }
	if s[0] == 43 {
		out[0] = 32
		n, ok = model_url(s[1:], out[1:])
		return n + 1, ok
	}
	if s[0] == 37 {
		if len(s) < 3 { return 0, false }
		a, ok1 := model_hex(s[1])
		b, ok2 := model_hex(s[2])
		if !ok1 || !ok2 { return 0, false }
		out[0] = a * 16 + b
		n, ok = model_url(s[3:], out[1:])
		return n + 1, ok
	}
	out[0] = s[0]
	n, ok = model_url(s[1:], out[1:])
	return n + 1, ok
}

// UTF-8 is checked after the model: with four bytes, one %HH and at most one byte beside it, a
// decoded byte above 127 can never be part of a whole scalar.
@(test)
url_decoding_is_the_lean_definition :: proc(t: ^testing.T) {
	alphabet := "%+2Ffga"
	accepted, refused := 0, 0
	for n in 0 ..= 4 {
		digits: [4]int
		text: [4]u8
		for &c in text { c = alphabet[0] }
		for {
			buf := text
			out: [4]u8
			want, want_ok := model_url(text[:n], out[:])
			for c in out[:want] { if c > 127 { want_ok = false } }
			got, ok := url_decode_in_place(buf[:n])
			if ok { accepted += 1 } else { refused += 1 }
			same := ok == want_ok && (!ok || string(buf[:got]) == string(out[:want]))
			if !testing.expectf(t, same, "%q: %q %v", string(text[:n]), string(buf[:got]), ok) { return }
			if !next_text(alphabet, digits[:n], text[:n]) { break }
		}
	}
	testing.expect(t, accepted > 1000 && refused > 500)
}

@(private = "file")
plain_u16 :: proc(text: string) -> (v: u16, err: Number_Error) {
	digits := text[1:] if len(text) > 0 && text[0] == '+' else text
	if digits == "" { return 0, .Syntax }
	sum: u128
	for i in 0 ..< len(digits) {
		if digits[i] < '0' || digits[i] > '9' { return 0, .Syntax }
		sum = sum * 10 + u128(digits[i] - '0')
	}
	if sum > 65535 { return 0, .Overflow }
	return u16(sum), .None
}

@(test)
decimal_u16_on_every_short_text :: proc(t: ^testing.T) {
	alphabet := "019+-/ "
	for n in 0 ..= 4 {
		digits: [4]int
		buf: [4]u8
		for &c in buf { c = alphabet[0] }
		for {
			got, e := decimal_u16(string(buf[:n]))
			want, want_error := plain_u16(string(buf[:n]))
			if !testing.expectf(t, got == want && e == want_error, "%q: %d %v", string(buf[:n]), got, e) { return }
			if !next_text(alphabet, digits[:n], buf[:n]) { break }
		}
	}
	// Overflow is reported only if the rest is digits too.
	for text in ([?]string{"65534", "65535", "65536", "65540", "+65535", "99999", "99999x", "655360x", "99999999999999999999", "9999999999999999999+", "0000000065535"}) {
		got, e := decimal_u16(text)
		want, want_error := plain_u16(text)
		testing.expectf(t, got == want && e == want_error, "%q: %d %v", text, got, e)
	}
}

@(test)
character_references_at_their_limits :: proc(t: ^testing.T) {
	Case :: struct {
		text: string,
		r:    rune,
		ok:   bool,
	}
	for c in ([?]Case {
		{"&#x10FFFF;", 0x10FFFF, true},
		{"&#x110000;", 0, false},
		{"&#1114111;", 0x10FFFF, true},
		{"&#1114112;", 0, false},
		{"&#99999999999999999999;", 0, false},
		{"&#xFFFFFFFFFFFFFFFFFFFF;", 0, false},
		{"&#4294967361;", 0, false}, // 'A' if 32 bits wrapped
		{"&#18446744073709551681;", 0, false}, // 'A' if 64 bits wrapped
		{"&#;", 0, false},
		{"&#x;", 0, false},
		{"&#xg;", 0, false},
		{"&#a;", 0, false},
		{"&#65", 0, false},
		{"&#65;", 'A', true},
		{"&#x41;", 'A', true},
		{"&#x0000000000000000000000041;", 'A', true},
		{"&#0;", 0, false},
		{"&#xD800;", 0, false},
	}) {
		r, next, ok := decode_reference(transmute([]u8)c.text, 0)
		testing.expectf(t, r == c.r && ok == c.ok && next == (len(c.text) if c.ok else 0), "%q: %d %d %v", c.text, r, next, ok)
	}
}
