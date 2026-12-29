// Package layout cuts an upload into parts: how long a part is, how many there are, and whether
// the parts in memory at one time fit. It sees numbers only.
package upload_layout

// Layout is the length of every part but the last one, and the number of parts. Without `ok`
// no layout exists and both are zero.
Layout :: struct {
	size:  u64,
	count: u64,
	ok:    bool,
}

// pieces is length / size, rounded up. size > 0.
pieces :: proc(length, size: u64) -> u64 {
	if length % size == 0 { return length / size }
	return length / size + 1
}

// choose takes the wanted length of a part, or the smallest longer one with which `most` parts
// are enough. No part may be longer than `longest`. length, wanted and most are above 0.
choose :: proc(length, wanted, most, longest: u64) -> Layout {
	size := pieces(length, most)
	if size < wanted { size = wanted }
	if size > longest { return Layout{size = 0, count = 0, ok = false} }
	return Layout{size = size, count = pieces(length, size), ok = true}
}

// fits says whether `count` parts of `size` bytes need at most `room` bytes. count > 0.
fits :: proc(size, count, room: u64) -> bool {
	return size <= room / count
}
