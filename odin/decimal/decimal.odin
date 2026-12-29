// Package decimal reads numbers one byte at a time, and holds the arithmetic of byte ranges.
// The callers own the loops over the text.
package decimal

Number :: struct {
	value: u64,
	ok:    bool, // false: over the maximum, and value is 0
}

// append_digit gives n * base + d if that is at most `most`. The caller makes sure that base > 0.
append_digit :: proc(n: u64, d: u64, base: u64, most: u64) -> Number {
	if d > most { return Number{0, false} }
	if n > (most - d) / base { return Number{0, false} }
	return Number{n * base + d, true}
}

Phase :: enum u8 {
	First,
	Last,
	Total,
	Bad,
}

// Bounds is what is known after some bytes of `first-last/total`. Zero is the start.
Bounds :: struct {
	phase: Phase,
	some:  bool, // the number being read has a digit
	first: u64,
	last:  u64,
	total: u64,
}

bounds_byte :: proc(b: Bounds, c: u8) -> Bounds {
	n := b
	bad := Bounds{Phase.Bad, false, 0, 0, 0}
	if b.phase == .Bad { return bad }
	if c >= 48 && c <= 57 {
		old := b.total
		if b.phase == .First { old = b.first }
		if b.phase == .Last { old = b.last }
		v := append_digit(old, u64(c - 48), 10, 18446744073709551615)
		if !v.ok { return bad }
		n.some = true
		if b.phase == .First { n.first = v.value }
		if b.phase == .Last { n.last = v.value }
		if b.phase == .Total { n.total = v.value }
		return n
	}
	if !b.some { return bad }
	n.some = false
	if c == 45 && b.phase == .First { // '-'
		n.phase = .Last
		return n
	}
	if c == 47 && b.phase == .Last { // '/'
		n.phase = .Total
		return n
	}
	return bad
}

// bounds_ok says whether the text may end here.
bounds_ok :: proc(b: Bounds) -> bool {
	return b.phase == .Total && b.some && b.first <= b.last && b.last < b.total
}

Form :: enum u8 {
	Closed, // first to last
	Open, // first to the end
	Suffix, // the last `count` bytes
}

Span :: struct {
	first: u64,
	last:  u64,
	ok:    bool,
}

// resolve maps a wanted range onto an object of `size` bytes.
resolve :: proc(form: Form, first: u64, last: u64, count: u64, size: u64) -> Span {
	none := Span{0, 0, false}
	if size == 0 { return none }
	if form == .Suffix {
		if count == 0 { return none }
		if count < size { return Span{size - count, size - 1, true} }
		return Span{0, size - 1, true}
	}
	if first >= size { return none }
	if form == .Open { return Span{first, size - 1, true} }
	if last < first { return none }
	if last < size - 1 { return Span{first, last, true} }
	return Span{first, size - 1, true}
}
