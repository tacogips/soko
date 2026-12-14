package s3

import "core:strings"
import "../sigv4"

// Range_Kind selects one inclusive byte range form.
Range_Kind :: enum {
	Closed, // bytes=f-l
	Open, // bytes=f-
	Suffix, // bytes=-n
}

Range_Spec :: struct {
	kind:  Range_Kind,
	first: u64, // Closed, Open
	last:  u64, // Closed
	count: u64, // Suffix length
}

Resolved_Range :: struct {
	first:  u64,
	last:   u64,
	length: u64, // last - first + 1
}

validate_range_spec :: proc "contextless" (r: Range_Spec) -> Error {
	switch r.kind {
	case .Closed: if r.last < r.first { return .Invalid_Input }
	case .Open:
	case .Suffix: if r.count == 0 { return .Invalid_Input }
	}
	return .None
}

// resolve_range maps a spec onto an object of `size` bytes (invariant:
// ranges). A satisfiable result satisfies 0 <= first <= last < size and
// 1 <= length <= size. Known-unsatisfiable requests give Invalid_Range.
resolve_range :: proc "contextless" (r: Range_Spec, size: u64) -> (out: Resolved_Range, err: Error) {
	if e := validate_range_spec(r); e != .None { return {}, e }
	if size == 0 { return {}, .Invalid_Range }
	switch r.kind {
	case .Closed:
		if r.first >= size { return {}, .Invalid_Range }
		out.first = r.first
		out.last = min(r.last, size - 1)
	case .Open:
		if r.first >= size { return {}, .Invalid_Range }
		out.first = r.first
		out.last = size - 1
	case .Suffix:
		out.first = size - min(r.count, size)
		out.last = size - 1
	}
	out.length = out.last - out.first + 1 // first <= last < size: cannot overflow
	return out, .None
}

// format_range_header appends `bytes=...`.
format_range_header :: proc(b: ^sigv4.Buf, r: Range_Spec) {
	sigv4.buf_put_string(b, "bytes=")
	switch r.kind {
	case .Closed:
		put_u64(b, r.first)
		sigv4.buf_put_byte(b, '-')
		put_u64(b, r.last)
	case .Open:
		put_u64(b, r.first)
		sigv4.buf_put_byte(b, '-')
	case .Suffix:
		sigv4.buf_put_byte(b, '-')
		put_u64(b, r.count)
	}
}

// Content_Range is a parsed `bytes first-last/total` value.
Content_Range :: struct {
	first: u64,
	last:  u64,
	total: u64,
}

// parse_content_range accepts a case-insensitive `bytes` unit, one SP after
// it, outer SP/HTAB and rejects wildcard totals and inverted bounds.
parse_content_range :: proc(value: string) -> (c: Content_Range, ok: bool) {
	v := trim_ows(value)
	if len(v) < 6 || !strings.equal_fold(v[:5], "bytes") || v[5] != ' ' { return {}, false }
	rest := v[6:]
	dash := strings.index_byte(rest, '-')
	slash := strings.index_byte(rest, '/')
	if dash <= 0 || slash <= dash + 1 || slash + 1 >= len(rest) { return {}, false }
	f, ok1 := parse_u64_dec(rest[:dash])
	l, ok2 := parse_u64_dec(rest[dash + 1:slash])
	t, ok3 := parse_u64_dec(rest[slash + 1:])
	if !ok1 || !ok2 || !ok3 || l < f || l >= t { return {}, false }
	return Content_Range{f, l, t}, true
}

// Chunk_Expectation describes what the caller asked for.
Chunk_Expectation :: struct {
	first:      u64,
	last:       u64,
	has_total:  bool,
	total:      u64, // pinned total when has_total
	has_etag:   bool,
	etag:       string, // pinned strong opaque tag when has_etag
}

// validate_range_head gates the sink on the final head before any write
// (invariant: ranges). It requires 206, exactly one Content-Range with exact
// bounds, a matching total when pinned, matching declared length if present
// and, when pinned, exactly one strongly equal ETag.
validate_range_head :: proc(status: int, h: []Header_Pair, e: Chunk_Expectation) -> (cr: Content_Range, err: Error) {
	if status != 206 { return {}, .Invalid_Response }
	if header_count(h, "content-range") != 1 { return {}, .Invalid_Response }
	raw, _ := header_first(h, "content-range")
	c, ok := parse_content_range(raw)
	if !ok || c.first != e.first || c.last != e.last { return {}, .Invalid_Response }
	if e.has_total && c.total != e.total { return {}, .Invalid_Response }
	want := e.last - e.first + 1
	if header_count(h, "content-length") > 1 { return {}, .Invalid_Response }
	if v, found := header_first(h, "content-length"); found {
		n, nok := parse_u64_dec(trim_ows(v))
		if !nok || n != want { return {}, .Invalid_Response }
	}
	if e.has_etag {
		if header_count(h, "etag") != 1 { return {}, .Precondition_Failed }
		raw_tag, _ := header_first(h, "etag")
		got, gok := parse_etag(trim_ows(raw_tag))
		if !gok || !strong_eq(got, ETag{false, e.etag}) { return {}, .Precondition_Failed }
	}
	return c, .None
}

// validate_received requires the exact decoded count.
validate_received :: proc "contextless" (e: Chunk_Expectation, received: u64) -> Error {
	if e.last < e.first || e.last == max(u64) { return .Invalid_Input }
	if received != e.last - e.first + 1 { return .Invalid_Response }
	return .None
}
