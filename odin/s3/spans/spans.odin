// Package spans joins byte ranges of one object that lie close together, so that one request fetches
// several of them. It sees numbers only: the caller checks and sorts the ranges, sends the requests
// and cuts the answers.
package spans

// Want is one range that somebody asks for.
Want :: struct {
	offset: u64,
	length: u64,
}

// Limits say when two ranges are joined. A single range may be longer than span.
Limits :: struct {
	gap:   u64, // most bytes between two joined ranges that nobody asks for
	span:  u64, // most bytes of a joined span
	extra: u64, // most bytes of one span that nobody asks for
}

// Span is one request: bytes first to last of the object. extra counts those nobody asks for.
Span :: struct {
	first: u64,
	last:  u64,
	extra: u64,
}

// inside says that the range ends in an object of this size.
inside :: proc(w: Want, size: u64) -> bool {
	return w.length <= size && w.offset <= size - w.length
}

// single makes a span of one range, which is not empty and lies in the object.
single :: proc(w: Want) -> Span {
	return Span{first = w.offset, last = w.offset + (w.length - 1), extra = 0}
}

// add puts one more range into the span, if the limits allow it. The caller gives the ranges in the
// order of their offsets, each like the one for single, and always the same limits. After false the
// span is as it was, and the range begins the next one.
add :: proc(s: ^Span, w: Want, l: Limits) -> bool {
	last := w.offset + (w.length - 1)
	if last <= s.last { return true }
	gap: u64 = 0
	if w.offset > s.last { gap = w.offset - s.last - 1 }
	if gap > l.gap || gap > l.extra - s.extra || last - s.first >= l.span { return false }
	s.last = last
	s.extra += gap
	return true
}

// bytes is the length of the answer for this span.
bytes :: proc(s: Span) -> u64 {
	return s.last - s.first + 1
}

// place is where a range that was added begins in the answer.
place :: proc(s: Span, w: Want) -> u64 {
	return w.offset - s.first
}

// Room is the memory of one call.
Room :: struct {
	limit: u64,
	used:  u64, // at most limit
}

// take reserves memory for the answer of one span. After false nothing changed.
take :: proc(r: ^Room, s: Span) -> bool {
	n := bytes(s)
	if n > r.limit - r.used { return false }
	r.used += n
	return true
}
