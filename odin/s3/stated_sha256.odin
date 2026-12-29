package s3

import "core:strings"
import "../sigv4"
import "checksum"

// The SHA-256 that a server keeps with an object: how it is written into a header, and what the
// headers of an answer state. The rules are the proved package ./checksum; the loops over the text
// and over the headers are here and tested. ./replay_checksum runs traces of specs/checksum.qnt
// through the reads that use it.

CHECKSUM_HEADER :: "x-amz-checksum-sha256"
CHECKSUM_TYPE_HEADER :: "x-amz-checksum-type"
CHECKSUM_MODE_HEADER :: "x-amz-checksum-mode"

@(private)
SHA256_TEXT :: 44 // Base64 letters of 32 bytes, with one `=`

// Checksum_Seen says what a read with `checksum` compared. Only Verified means that the bytes have
// the SHA-256 that the server states for the whole object.
Checksum_Seen :: enum u8 {
	Not_Checked, // the option was not set, or a range was asked for
	Verified,
	None_Sent, // the server states none
	Not_Whole, // it states one that is not the hash of the object, for example one of its parts
}

// Stated is what an answer says about the SHA-256 of its object. It borrows nothing.
@(private)
Stated :: struct {
	said:   checksum.Said,
	digest: sigv4.Digest, // only with Whole
}

// sha256_text writes a digest in Base64.
@(private)
sha256_text :: proc(digest: sigv4.Digest) -> (out: [SHA256_TEXT]u8) {
	for i in 0 ..< 11 {
		last := i == 10
		f := checksum.split({digest[3 * i], digest[3 * i + 1], 0 if last else digest[3 * i + 2]})
		out[4 * i] = checksum.letter(f.a)
		out[4 * i + 1] = checksum.letter(f.b)
		out[4 * i + 2] = checksum.letter(f.c)
		out[4 * i + 3] = '=' if last else checksum.letter(f.d)
	}
	return out
}

// sha256_read accepts exactly the texts that sha256_text writes.
@(private)
sha256_read :: proc(text: string) -> (digest: sigv4.Digest, ok: bool) {
	if len(text) != SHA256_TEXT || text[SHA256_TEXT - 1] != '=' { return {}, false }
	out: sigv4.Digest
	for i in 0 ..< 11 {
		last := i == 10
		a, b, c := checksum.bits(text[4 * i]), checksum.bits(text[4 * i + 1]), checksum.bits(text[4 * i + 2])
		d := checksum.Bits{true, 0} if last else checksum.bits(text[4 * i + 3])
		if !a.ok || !b.ok || !c.ok || !d.ok { return {}, false }
		three := checksum.merge({a.value, b.value, c.value, d.value})
		out[3 * i], out[3 * i + 1] = three.a, three.b
		if !last {
			out[3 * i + 2] = three.c
		} else if three.c != 0 {
			return {}, false // the two unused bits of the last letter
		}
	}
	return out, true
}

// form_of reads the value: a digest, a digest of the parts with their number, or neither.
@(private = "file")
form_of :: proc(value: string) -> (form: checksum.Form, digest: sigv4.Digest) {
	if len(value) < SHA256_TEXT { return .Broken, {} }
	d, ok := sha256_read(value[:SHA256_TEXT])
	rest := value[SHA256_TEXT:]
	switch {
	case !ok:            return .Broken, {}
	case len(rest) == 0: return .Digest, d
	case len(rest) < 2 || len(rest) > 6 || rest[0] != '-': return .Broken, {}
	}
	if _, number := parse_u64_dec(rest[1:]); !number { return .Broken, {} }
	return .Parts, {}
}

// stated_sha256 reads the headers of an answer. h is borrowed for the call.
@(private)
stated_sha256 :: proc(h: []Header_Pair) -> Stated {
	form := checksum.Form.Broken
	digest: sigv4.Digest
	if v, ok := header_first(h, CHECKSUM_HEADER); ok { form, digest = form_of(trim_ows(v)) }
	kind := checksum.Kind.None
	if v, ok := header_first(h, CHECKSUM_TYPE_HEADER); ok {
		kind = .Full if strings.equal_fold(trim_ows(v), "FULL_OBJECT") else .Other
	}
	said := checksum.hear(u64(header_count(h, CHECKSUM_HEADER)), u64(header_count(h, CHECKSUM_TYPE_HEADER)), form, kind)
	return Stated{said, digest if said == .Whole else {}}
}

// checksum_seen translates a verdict for the caller. Bytes with one of the other two are never given.
@(private)
checksum_seen :: proc(v: checksum.Verdict) -> (seen: Checksum_Seen, ok: bool) {
	switch v {
	case .Verified:  return .Verified, true
	case .None_Sent: return .None_Sent, true
	case .Not_Whole: return .Not_Whole, true
	case .Differs, .Unreadable:
	}
	return .Not_Checked, false
}
