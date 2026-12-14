package sigv4

import "core:mem"

is_unreserved :: proc(c: byte) -> bool {
	if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') {
		return true
	}
	return c == '-' || c == '.' || c == '_' || c == '~'
}

hex_value :: proc(c: byte) -> (v: byte, ok: bool) {
	switch {
	case c >= '0' && c <= '9': return c - '0', true
	case c >= 'a' && c <= 'f': return c - 'a' + 10, true
	case c >= 'A' && c <= 'F': return c - 'A' + 10, true
	}
	return 0, false
}

// encoded_len is the exact output size of encode_into with checked arithmetic.
// It never exceeds three times the input length.
encoded_len :: proc(src: []byte, keep_slash: bool) -> (n: int, err: Error) {
	for c in src {
		step := 3
		if is_unreserved(c) || (keep_slash && c == '/') {
			step = 1
		}
		if step > MAX_BUFFER - n {
			return 0, .Overflow
		}
		n += step
	}
	return n, .None
}

// encode_into appends the uppercase percent encoding of src. Unreserved bytes
// (letters, digits, "-._~") stay literal; slash stays literal only if keep_slash.
encode_into :: proc(b: ^Buf, src: []byte, keep_slash: bool) {
	digits := HEX_UPPER
	for c in src {
		if is_unreserved(c) || (keep_slash && c == '/') {
			buf_put_byte(b, c)
		} else {
			buf_put_byte(b, '%')
			buf_put_byte(b, digits[c >> 4])
			buf_put_byte(b, digits[c & 15])
		}
	}
}

// decode_into appends the decoded bytes of src. Plus is literal. Incomplete or
// non-hex escapes fail with .Invalid_Escape.
decode_into :: proc(b: ^Buf, src: []byte) -> Error {
	i := 0
	for i < len(src) {
		c := src[i]
		if c == '%' {
			if len(src) - i < 3 {
				return .Invalid_Escape
			}
			hi, ok1 := hex_value(src[i + 1])
			lo, ok2 := hex_value(src[i + 2])
			if !ok1 || !ok2 {
				return .Invalid_Escape
			}
			buf_put_byte(b, hi << 4 | lo)
			i += 3
		} else {
			buf_put_byte(b, c)
			i += 1
		}
	}
	return b.err
}

// encode_bytes returns an owned encoding of src (testing and helper use).
encode_bytes :: proc(
	src: []byte,
	keep_slash: bool,
	allocator: mem.Allocator,
) -> (
	out: []byte,
	err: Error,
) {
	b: Buf
	buf_init(&b, allocator)
	defer buf_destroy(&b)
	encode_into(&b, src, keep_slash)
	if b.err != .None {
		return nil, b.err
	}
	res, e := make([]byte, len(b.data), allocator)
	if e != nil {
		return nil, .Allocation
	}
	copy(res, b.data[:])
	return res, .None
}

// canonical_path_into writes the canonical URI path of an existing request
// target: empty becomes "/", the path is split on literal slashes before
// decoding, each segment is decoded once and re-encoded with slash escaped, and
// every segment (including empty ones) is rejoined. Dot segments are kept.
canonical_path_into :: proc(out: ^Buf, path: string, allocator: mem.Allocator) -> Error {
	p := path
	if len(p) == 0 {
		p = "/"
	}
	tmp: Buf
	buf_init(&tmp, allocator)
	defer buf_destroy(&tmp)
	if tmp.err != .None {
		return tmp.err
	}
	start := 0
	for i in 0 ..= len(p) {
		if i == len(p) || p[i] == '/' {
			buf_reset(&tmp)
			seg := p[start:i]
			if e := decode_into(&tmp, bytes_of(seg)); e != .None {
				return e
			}
			encode_into(out, tmp.data[:], false)
			if i < len(p) {
				buf_put_byte(out, '/')
			}
			start = i + 1
		}
	}
	return out.err
}

// Pair is a canonical query tuple; both strings alias scratch storage.
Pair :: struct {
	name:  string,
	value: string,
}

Span :: struct {
	ns, ne, vs, ve: int,
}

pair_less :: proc(a, b: Pair) -> bool {
	if a.name != b.name {
		return a.name < b.name
	}
	return a.value < b.value
}

// merge_sort is a bottom-up merge sort. Equal elements are interchangeable
// here, so stability is irrelevant. The result is a sorted permutation.
merge_sort :: proc(items: []$T, less: proc(a, b: T) -> bool, allocator: mem.Allocator) -> Error {
	n := len(items)
	if n < 2 {
		return .None
	}
	tmp, e := make([]T, n, allocator)
	if e != nil {
		return .Allocation
	}
	defer delete(tmp, allocator)
	src := items
	dst := tmp
	width := 1
	for width < n {
		i := 0
		for i < n {
			mid := min(i + width, n)
			hi := min(i + 2 * width, n)
			l, r, k := i, mid, i
			for l < mid && r < hi {
				if less(src[r], src[l]) {
					dst[k] = src[r]
					r += 1
				} else {
					dst[k] = src[l]
					l += 1
				}
				k += 1
			}
			for l < mid {
				dst[k] = src[l]
				l += 1
				k += 1
			}
			for r < hi {
				dst[k] = src[r]
				r += 1
				k += 1
			}
			i += 2 * width
		}
		src, dst = dst, src
		width *= 2
	}
	if raw_data(src) != raw_data(items) {
		copy(items, src)
	}
	return .None
}

// canonical_query_into writes the canonical query string: split on '&', skip
// empty fields, split at the first '=' (missing value is empty), decode and
// re-encode name and value with slash escaped, sort encoded tuples by name then
// value (multiplicities kept) and join as k=v with '&'. Plus is literal data.
// With omit_signature, tuples named exactly X-Amz-Signature are dropped.
canonical_query_into :: proc(
	out: ^Buf,
	query: string,
	omit_signature: bool,
	allocator: mem.Allocator,
) -> Error {
	store: Buf
	buf_init(&store, allocator)
	defer buf_destroy(&store)
	tmp: Buf
	buf_init(&tmp, allocator)
	defer buf_destroy(&tmp)
	if store.err != .None {
		return store.err
	}
	if tmp.err != .None {
		return tmp.err
	}
	spans, alloc_err := make([dynamic]Span, 0, 8, allocator)
	if alloc_err != nil {return .Allocation}
	defer delete(spans)

	start := 0
	for i in 0 ..= len(query) {
		if i == len(query) || query[i] == '&' {
			field := query[start:i]
			start = i + 1
			if len(field) == 0 {
				continue
			}
			eq := -1
			for j in 0 ..< len(field) {
				if field[j] == '=' {
					eq = j
					break
				}
			}
			raw_name := field
			raw_value := ""
			if eq >= 0 {
				raw_name = field[:eq]
				raw_value = field[eq + 1:]
			}
			sp: Span
			sp.ns = len(store.data)
			buf_reset(&tmp)
			if e := decode_into(&tmp, bytes_of(raw_name)); e != .None {
				return e
			}
			encode_into(&store, tmp.data[:], false)
			sp.ne = len(store.data)
			sp.vs = len(store.data)
			buf_reset(&tmp)
			if e := decode_into(&tmp, bytes_of(raw_value)); e != .None {
				return e
			}
			encode_into(&store, tmp.data[:], false)
			sp.ve = len(store.data)
			if store.err != .None {
				return store.err
			}
			if omit_signature && string(store.data[sp.ns:sp.ne]) == "X-Amz-Signature" {
				// Shrinking in place cannot allocate, so the result is always nil.
				_ = resize(&store.data, sp.ns)
				continue
			}
			if _, e := append(&spans, sp); e != nil {
				return .Allocation
			}
		}
	}

	pairs, pe := make([]Pair, len(spans), allocator)
	if pe != nil {
		return .Allocation
	}
	defer delete(pairs, allocator)
	for sp, i in spans {
		pairs[i] = Pair {
			name  = string(store.data[sp.ns:sp.ne]),
			value = string(store.data[sp.vs:sp.ve]),
		}
	}
	if e := merge_sort(pairs, pair_less, allocator); e != .None {
		return e
	}
	for p, i in pairs {
		if i > 0 {
			buf_put_byte(out, '&')
		}
		buf_put_string(out, p.name)
		buf_put_byte(out, '=')
		buf_put_string(out, p.value)
	}
	return out.err
}
