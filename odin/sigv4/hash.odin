package sigv4

import "core:crypto/sha2"

Digest :: [32]byte

// Sha256 hashes a text that comes in pieces. It allocates nothing and cannot fail, and a copy goes on
// alone. One value belongs to one thread at a time.
//
// Call sha256_init first. sha256_update or sha256_final on a value that was not set up, or that was
// finished, is a mistake of the program and stops it.
Sha256 :: struct {
	state: sha2.Context_256,
}

sha256_init :: proc(h: ^Sha256) { sha2.init_256(&h.state) }

// sha256_update adds data, which is borrowed for the call and may be empty.
sha256_update :: proc(h: ^Sha256, data: []byte) { sha2.update(&h.state, data) }

// sha256_final returns the digest of all pieces and clears h. Another text needs sha256_init again.
sha256_final :: proc(h: ^Sha256) -> Digest {
	out: Digest
	sha2.final(&h.state, out[:])
	return out
}

sha256 :: proc(data: []byte) -> Digest {
	h: Sha256
	sha256_init(&h)
	sha256_update(&h, data)
	return sha256_final(&h)
}
