package sigv4

import "core:mem"

// Buf is a growable byte buffer with a sticky error, so builders can append
// freely and check once. Length arithmetic is checked against MAX_BUFFER.
Buf :: struct {
	data: [dynamic]byte,
	err:  Error,
}

buf_init :: proc(b: ^Buf, allocator: mem.Allocator) {
	b.err = .None
	d, e := make([dynamic]byte, 0, 64, allocator)
	if e != nil {
		b.err = .Allocation
		return
	}
	b.data = d
}

// buf_destroy releases storage. Pass zero = true for secret material.
buf_destroy :: proc(b: ^Buf, zero := false) {
	if zero && cap(b.data) > 0 {
		mem.zero_explicit(raw_data(b.data), cap(b.data))
	}
	delete(b.data)
	b.data = nil
}

buf_reset :: proc(b: ^Buf) {
	clear(&b.data)
}

buf_put :: proc(b: ^Buf, s: []byte) {
	if b.err != .None {
		return
	}
	if len(s) > MAX_BUFFER - len(b.data) {
		b.err = .Overflow
		return
	}
	_, e := append(&b.data, ..s)
	if e != nil {
		b.err = .Allocation
	}
}

buf_put_byte :: proc(b: ^Buf, c: byte) {
	if b.err != .None {
		return
	}
	if len(b.data) >= MAX_BUFFER {
		b.err = .Overflow
		return
	}
	_, e := append(&b.data, c)
	if e != nil {
		b.err = .Allocation
	}
}

buf_put_string :: proc(b: ^Buf, s: string) {
	buf_put(b, bytes_of(s))
}

buf_string :: proc(b: ^Buf) -> string {
	return string(b.data[:])
}

bytes_of :: proc(s: string) -> []byte {
	return transmute([]byte)s
}
