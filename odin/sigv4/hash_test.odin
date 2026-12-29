#+test
package sigv4

// The streaming hash. The digests are those of FIPS 180-4; any division of a text gives the same one.

import "core:testing"

MILLION_A :: "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"

// digest_of hashes the pieces one after another.
@(private = "file")
digest_of :: proc(pieces: ..[]byte) -> Digest {
	h: Sha256
	sha256_init(&h)
	for p in pieces { sha256_update(&h, p) }
	return sha256_final(&h)
}

@(test)
test_hash_vectors_in_pieces :: proc(t: ^testing.T) {
	ABC :: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
	hex := digest_hex(digest_of())
	testing.expect_value(t, string(hex[:]), EMPTY_SHA)
	hex = digest_hex(digest_of(nil, {}, nil))
	testing.expect_value(t, string(hex[:]), EMPTY_SHA)
	hex = digest_hex(digest_of({'a'}, {}, {'b', 'c'}))
	testing.expect_value(t, string(hex[:]), ABC)

	block: [4096]u8
	for &b in block { b = 'a' }
	for size in ([?]int{1, 63, 64, 65, 4096}) {
		h: Sha256
		sha256_init(&h)
		for left := 1_000_000; left > 0; {
			n := min(left, size)
			sha256_update(&h, block[:n])
			left -= n
		}
		hex = digest_hex(sha256_final(&h))
		testing.expectf(t, string(hex[:]) == MILLION_A, "pieces of %d: %s", size, string(hex[:]))
	}
}

@(test)
test_hash_does_not_depend_on_the_cuts :: proc(t: ^testing.T) {
	data: [200]u8
	for &b, i in data { b = u8(i * 7 + 3) }
	for n in 0 ..= len(data) {
		text := data[:n]
		want := sha256(text)
		for i in 0 ..= n {
			if !testing.expectf(t, digest_of(text[:i], text[i:]) == want, "%d bytes cut at %d", n, i) { return }
			if n > 70 { continue }
			for j in i ..= n {
				if !testing.expectf(t, digest_of(text[:i], text[i:j], text[j:]) == want, "%d bytes cut at %d and %d", n, i, j) { return }
			}
		}
	}
}

@(test)
test_hash_copy_and_second_use :: proc(t: ^testing.T) {
	h: Sha256
	sha256_init(&h)
	sha256_update(&h, bytes_of("one "))
	other := h
	sha256_update(&h, bytes_of("two"))
	sha256_update(&other, bytes_of("three"))
	testing.expect_value(t, sha256_final(&h), sha256(bytes_of("one two")))
	testing.expect_value(t, sha256_final(&other), sha256(bytes_of("one three")))
	testing.expect_value(t, h, Sha256{}) // nothing of the text stays behind
	sha256_init(&h)
	sha256_update(&h, bytes_of("four"))
	testing.expect_value(t, sha256_final(&h), sha256(bytes_of("four")))
	// A value in use may also be set up again.
	sha256_init(&h)
	sha256_update(&h, bytes_of("lost"))
	sha256_init(&h)
	sha256_update(&h, bytes_of("five"))
	testing.expect_value(t, sha256_final(&h), sha256(bytes_of("five")))
}

// A forgotten sha256_init stops the program. It never gives a wrong digest.
when !testing.INLINE {
	@(test)
	test_hash_update_before_init_stops :: proc(t: ^testing.T) {
		testing.expect_assert(t, "ctx.is_initialized")
		h: Sha256
		sha256_update(&h, bytes_of("a"))
	}

	@(test)
	test_hash_final_before_init_stops :: proc(t: ^testing.T) {
		testing.expect_assert(t, "ctx.is_initialized")
		h: Sha256
		sha256_final(&h)
	}

	@(test)
	test_hash_update_after_final_stops :: proc(t: ^testing.T) {
		h: Sha256
		sha256_init(&h)
		sha256_final(&h)
		testing.expect_assert(t, "ctx.is_initialized")
		sha256_update(&h, bytes_of("a"))
	}
}
