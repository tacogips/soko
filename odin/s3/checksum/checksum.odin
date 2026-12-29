// Package checksum holds how S3 writes a SHA-256 into a header, and what such a header proves about
// the bytes that came with it. It sees numbers only: the caller hashes, loops over the text and
// counts the headers.
package checksum

// letter is the Base64 letter of six bits, v below 64.
letter :: proc(v: u8) -> u8 {
	if v < 26 { return 65 + v } // A-Z
	if v < 52 { return 71 + v } // a-z
	if v < 62 { return v - 4 } // 0-9
	if v == 62 { return 43 } // +
	return 47 // /
}

// Bits are the six bits of a letter. Without ok it is none.
Bits :: struct {
	ok:    bool,
	value: u8,
}

bits :: proc(c: u8) -> Bits {
	if c >= 65 && c <= 90 { return Bits{true, c - 65} }
	if c >= 97 && c <= 122 { return Bits{true, c - 71} }
	if c >= 48 && c <= 57 { return Bits{true, c + 4} }
	if c == 43 { return Bits{true, 62} }
	if c == 47 { return Bits{true, 63} }
	return Bits{false, 0}
}

Three :: struct {
	a, b, c: u8,
}

// Four holds six bits in each field.
Four :: struct {
	a, b, c, d: u8,
}

// split cuts three bytes into four times six bits. The last two bytes of a digest get c = 0.
split :: proc(t: Three) -> Four {
	n := u64(t.a) * 65536 + u64(t.b) * 256 + u64(t.c)
	return Four{u8(n / 262144), u8(n / 4096 % 64), u8(n / 64 % 64), u8(n % 64)}
}

// merge undoes split. Each field is below 64.
merge :: proc(f: Four) -> Three {
	n := u64(f.a) * 262144 + u64(f.b) * 4096 + u64(f.c) * 64 + u64(f.d)
	return Three{u8(n / 65536), u8(n / 256 % 256), u8(n % 256)}
}

// Form is the form of the text in the header of the value.
Form :: enum u8 {
	Broken,
	Digest, // of 32 bytes
	Parts, // a digest, a hyphen and a number: the hash of the hashes of the parts
}

// Kind is the text in the header of the type.
Kind :: enum u8 {
	None,
	Full, // FULL_OBJECT
	Other,
}

// Said is what the headers of an answer state.
Said :: enum u8 {
	Nothing,
	Whole, // the SHA-256 of all bytes of the object
	Other, // a value that is not that
	Unreadable,
}

// hear reads the headers. values and kinds count those with the value and with the type.
hear :: proc(values: u64, kinds: u64, form: Form, kind: Kind) -> Said {
	if values == 0 { return .Nothing }
	if values > 1 || kinds > 1 || form == .Broken { return .Unreadable }
	if form == .Parts || kind == .Other { return .Other }
	return .Whole
}

// Verdict is what a reader of the object is told.
Verdict :: enum u8 {
	Verified,
	None_Sent,
	Not_Whole,
	Differs,
	Unreadable,
}

// judge decides about bytes that came whole. same: their SHA-256 is the stated one.
judge :: proc(said: Said, same: bool) -> Verdict {
	switch said {
	case .Nothing: return .None_Sent
	case .Other: return .Not_Whole
	case .Unreadable: return .Unreadable
	case .Whole:
	}
	if same { return .Verified }
	return .Differs
}
