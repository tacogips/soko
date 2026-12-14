package sigv4

import "core:crypto/sha2"
import "core:crypto/hmac"
import "core:mem"

Digest :: [32]byte

HEX_LOWER :: "0123456789abcdef"
HEX_UPPER :: "0123456789ABCDEF"

sha256 :: proc(data: []byte) -> Digest {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	out: Digest
	sha2.final(&ctx, out[:])
	return out
}

hmac_sha256 :: proc(key: []byte, msg: []byte) -> Digest {
	ctx: hmac.Context
	defer mem.zero_explicit(&ctx, size_of(ctx))
	hmac.init(&ctx, .SHA256, key)
	hmac.update(&ctx, msg)
	out: Digest
	hmac.final(&ctx, out[:])
	return out
}

// hex_lower writes the lowercase hex of src into dst (len(dst) == 2*len(src)).
hex_lower :: proc(src: []byte, dst: []byte) {
	digits := HEX_LOWER
	for c, i in src {
		dst[2 * i] = digits[c >> 4]
		dst[2 * i + 1] = digits[c & 15]
	}
}

digest_hex :: proc(d: Digest) -> [64]byte {
	d := d
	out: [64]byte
	hex_lower(d[:], out[:])
	return out
}

// derive_signing_key applies HMAC to "AWS4"+secret with day, region, service
// and "aws4_request" in turn. Intermediate keys are wiped.
derive_signing_key :: proc(
	secret: string,
	day: string,
	region: string,
	service: string,
	allocator: mem.Allocator,
) -> (
	key: Digest,
	err: Error,
) {
	k: Buf
	buf_init(&k, allocator)
	defer buf_destroy(&k, true)
	if k.err != .None {
		return key, k.err
	}
	buf_put_string(&k, "AWS4")
	buf_put_string(&k, secret)
	if k.err != .None {
		return key, k.err
	}
	d1 := hmac_sha256(k.data[:], bytes_of(day))
	d2 := hmac_sha256(d1[:], bytes_of(region))
	d3 := hmac_sha256(d2[:], bytes_of(service))
	key = hmac_sha256(d3[:], bytes_of("aws4_request"))
	mem.zero_explicit(&d1, size_of(d1))
	mem.zero_explicit(&d2, size_of(d2))
	mem.zero_explicit(&d3, size_of(d3))
	return key, .None
}
