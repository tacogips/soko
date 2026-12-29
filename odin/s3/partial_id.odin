package s3

// What a part on the disk belongs to. The text that is hashed is framed with `length_byte` of the
// proved package ./partial, so two downloads that differ in any field have different texts.

import "../sigv4"
import "partial"

@(private)
Digest :: sigv4.Digest

#assert(size_of(Digest) == partial.ENTRY)

@(private = "file")
eight_bytes :: proc(n: u64) -> (out: [8]u8) {
	for &b, i in out { b = partial.length_byte(n, u64(i)) }
	return
}

@(private = "file")
hash_field :: proc(h: ^sigv4.Sha256, data: []u8) {
	size := eight_bytes(u64(len(data)))
	sigv4.sha256_update(h, size[:])
	sigv4.sha256_update(h, data)
}

// Download_Name is everything that decides which bytes a part has. The credentials are not in it.
@(private)
Download_Name :: struct {
	endpoint:    string,
	addressing:  Addressing,
	bucket, key: string,
	etag:        string, // without quotes
	total:       u64, // length of the object
	first:       u64, // first wanted byte
	length:      u64, // wanted bytes
	size:        u64, // of a part
}

@(private)
download_identity :: proc(d: Download_Name) -> Digest {
	h: sigv4.Sha256
	sigv4.sha256_init(&h)
	style := "path" if d.addressing == .Path_Style else "host"
	for text in ([?]string{"soko-download-1", d.endpoint, style, d.bucket, d.key, d.etag}) {
		hash_field(&h, transmute([]u8)text)
	}
	for n in ([?]u64{d.total, d.first, d.length, d.size}) {
		bytes := eight_bytes(n)
		hash_field(&h, bytes[:])
	}
	return sigv4.sha256_final(&h)
}

// Entry_Hash collects the entry of one part: the download, the part number and the bytes.
@(private)
Entry_Hash :: struct {
	state: sigv4.Sha256,
}

@(private)
entry_init :: proc(h: ^Entry_Hash, identity: Digest, index: u64) {
	id, number := identity, eight_bytes(index)
	sigv4.sha256_init(&h.state)
	sigv4.sha256_update(&h.state, id[:])
	sigv4.sha256_update(&h.state, number[:])
}

@(private)
entry_update :: proc(h: ^Entry_Hash, data: []u8) { sigv4.sha256_update(&h.state, data) }

@(private)
entry_final :: proc(h: ^Entry_Hash) -> Digest { return sigv4.sha256_final(&h.state) }
