package objectfs

// MD5 (RFC 1321) for S3-style ETags, SHA-256 from core, and lowercase hex. MD5 is used only
// as a content tag compatible with the Rust adapter, never for security.

import "base:runtime"
import "core:crypto/sha2"
import "core:math"

Md5_Context :: struct {
	state:  [4]u32,
	buf:    [64]u8,
	buflen: int,
	total:  u64,
	k:      [64]u32,
}

@(private)
MD5_SHIFTS := [16]int{7, 12, 17, 22, 5, 9, 14, 20, 4, 11, 16, 23, 6, 10, 15, 21}

md5_init :: proc(c: ^Md5_Context) {
	c.state = {0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476}
	c.buflen = 0
	c.total = 0
	for i in 0 ..< 64 {
		c.k[i] = u32(abs(math.sin(f64(i + 1))) * 4294967296.0)
	}
}

@(private)
md5_block :: proc(c: ^Md5_Context, block: []u8) {
	m: [16]u32
	for i in 0 ..< 16 {
		j := i * 4
		m[i] = u32(block[j]) | (u32(block[j + 1]) << 8) | (u32(block[j + 2]) << 16) | (u32(block[j + 3]) << 24)
	}
	a := c.state[0]
	b := c.state[1]
	cc := c.state[2]
	d := c.state[3]
	for i in 0 ..< 64 {
		f: u32
		g: int
		round := i / 16
		switch round {
		case 0:
			f = (b & cc) | (~b & d)
			g = i
		case 1:
			f = (d & b) | (~d & cc)
			g = (5 * i + 1) % 16
		case 2:
			f = b ~ cc ~ d
			g = (3 * i + 5) % 16
		case:
			f = cc ~ (b | ~d)
			g = (7 * i) % 16
		}
		f = f + a + c.k[i] + m[g]
		a = d
		d = cc
		cc = b
		s := u32(MD5_SHIFTS[round * 4 + i % 4])
		b = b + ((f << s) | (f >> (32 - s)))
	}
	c.state[0] += a
	c.state[1] += b
	c.state[2] += cc
	c.state[3] += d
}

md5_update :: proc(c: ^Md5_Context, data: []u8) {
	c.total += u64(len(data))
	p := data
	if c.buflen > 0 {
		n := min(64 - c.buflen, len(p))
		copy(c.buf[c.buflen:], p[:n])
		c.buflen += n
		p = p[n:]
		if c.buflen == 64 {
			md5_block(c, c.buf[:])
			c.buflen = 0
		}
	}
	for len(p) >= 64 {
		md5_block(c, p[:64])
		p = p[64:]
	}
	if len(p) > 0 {
		copy(c.buf[:], p)
		c.buflen = len(p)
	}
}

md5_final :: proc(c: ^Md5_Context) -> (out: [16]u8) {
	bit_len := c.total * 8
	zeros := (55 - c.buflen + 64) % 64
	pad: [72]u8
	pad[0] = 0x80
	md5_update(c, pad[:1 + zeros])
	lenb: [8]u8
	for i in 0 ..< 8 {
		lenb[i] = u8(bit_len >> uint(8 * i))
	}
	md5_update(c, lenb[:])
	for i in 0 ..< 4 {
		for j in 0 ..< 4 {
			out[i * 4 + j] = u8(c.state[i] >> uint(8 * j))
		}
	}
	return out
}

HEX_DIGITS :: "0123456789abcdef"

// Lowercase hex of `data` in memory owned by the caller; an allocation failure is returned.
hex_lower_checked :: proc(data: []u8, allocator: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	out, aerr := make([]u8, len(data) * 2, allocator)
	if aerr != .None {
		return "", aerr
	}
	digits := HEX_DIGITS
	for b, i in data {
		out[i * 2] = digits[b >> 4]
		out[i * 2 + 1] = digits[b & 0xf]
	}
	return string(out), .None
}

// Convenience form for tests and callers that cannot fail; empty on allocation failure.
hex_lower :: proc(data: []u8, allocator: runtime.Allocator) -> string {
	s, _ := hex_lower_checked(data, allocator)
	return s
}

// Running MD5 and SHA-256 over the exact bytes successfully copied. `size` is the byte count;
// `update` fails instead of wrapping when the counter would overflow.
Digests :: struct {
	md5:  Md5_Context,
	sha:  sha2.Context_256,
	size: u64,
}

Digest_Sums :: struct {
	md5: [16]u8,
	sha: [32]u8,
}

digests_init :: proc(d: ^Digests) {
	md5_init(&d.md5)
	sha2.init_256(&d.sha)
	d.size = 0
}

digests_update :: proc(d: ^Digests, chunk: []u8) -> bool {
	n := u64(len(chunk))
	if d.size > max(u64) - n {
		return false
	}
	md5_update(&d.md5, chunk)
	sha2.update(&d.sha, chunk)
	d.size += n
	return true
}

digests_final :: proc(d: ^Digests) -> (sums: Digest_Sums) {
	sums.md5 = md5_final(&d.md5)
	sha2.final(&d.sha, sums.sha[:])
	return
}

sha256_hex :: proc(data: []u8, allocator: runtime.Allocator) -> string {
	ctx: sha2.Context_256
	sum: [32]u8
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, sum[:])
	return hex_lower(sum[:], allocator)
}

md5_hex :: proc(data: []u8, allocator: runtime.Allocator) -> string {
	ctx: Md5_Context
	md5_init(&ctx)
	md5_update(&ctx, data)
	sum := md5_final(&ctx)
	return hex_lower(sum[:], allocator)
}
