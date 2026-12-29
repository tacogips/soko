package s3

import "core:slice"
import "../../vendor/odin-http-client/odin/http"

// Gate decides on the borrowed final head before any sink write. It records
// why it rejected so the caller reports the right typed cause.
Gate :: struct {
	op:         Operation,
	max_memory: u64, // success cap for memory sinks
	// Range checks (GET only).
	want_range:   bool,
	spec:         Range_Spec,
	pin_total:    Maybe(u64),
	pin_etag:     Maybe(string), // strong opaque tag
	expect_len:   Maybe(u64), // exact decoded length when known
	file:         bool,
	region:       http.File_Region,
	part:         ^Part_Sink, // lifetime: borrowed from the worker for one attempt
	stream:       ^Stream_Sink, // lifetime: get_object_stream owns it until the exchange has returned
	same_tag:     Maybe(string), // opaque tag that the request names in If-None-Match; borrowed
	// Outputs.
	reason:       Error,
	other_tag:    bool, // with same_tag: the last answer was a 304 for another version than that
}

// as_pairs reinterprets without copying; the layouts must match exactly.
#assert(size_of(Header_Pair) == size_of(http.Field))
#assert(align_of(Header_Pair) == align_of(http.Field))
#assert(offset_of(Header_Pair, name) == offset_of(http.Field, name))
#assert(offset_of(Header_Pair, value) == offset_of(http.Field, value))

@(private)
as_pairs :: proc(f: []http.Field) -> []Header_Pair {
	return slice.reinterpret([]Header_Pair, f)
}

// names_other says whether a 304 is about another version than `tag`. One without an ETag is not.
@(private = "file")
names_other :: proc(h: []Header_Pair, tag: string) -> bool {
	n := header_count(h, "etag")
	if n == 0 { return false }
	raw, _ := header_first(h, "etag")
	got, ok := parse_etag(trim_ows(raw))
	return n > 1 || !ok || !strong_eq(got, ETag{false, tag})
}

gate_decide :: proc(user: rawptr, head: ^http.Head) -> http.Decision {
	g := (^Gate)(user)
	status := head.status
	g.other_tag = false
	if !is_success_status(status) {
		if tag, asked := g.same_tag.?; asked && status == 304 {
			g.other_tag = names_other(as_pairs(head.fields), tag)
		}
		return http.Decision{action = .Memory, limit = ERROR_BODY_CAP}
	}
	if g.op != .Get_Object {
		return http.Decision{action = .Memory, limit = g.max_memory}
	}
	h := as_pairs(head.fields)
	if g.part != nil { return part_decide(g, status, h) }
	if g.want_range {
		raw, one := header_first(h, "content-range")
		if status != 206 || header_count(h, "content-range") != 1 || !one {
			g.reason = .Invalid_Response
			return http.Decision{action = .Reject}
		}
		cr, ok := parse_content_range(raw)
		if !ok {
			g.reason = .Invalid_Response
			return http.Decision{action = .Reject}
		}
		total := cr.total
		if t, pinned := g.pin_total.?; pinned {
			if t != total {
				g.reason = .Invalid_Response
				return http.Decision{action = .Reject}
			}
		}
		res, rerr := resolve_range(g.spec, total)
		if rerr != .None {
			g.reason = .Invalid_Response
			return http.Decision{action = .Reject}
		}
		exp := Chunk_Expectation{first = res.first, last = res.last, has_total = true, total = total}
		if tag, pinned := g.pin_etag.?; pinned {
			exp.has_etag = true
			exp.etag = tag
		}
		if _, e := validate_range_head(status, h, exp); e != .None {
			g.reason = e
			return http.Decision{action = .Reject}
		}
		if g.stream != nil { return stream_accept(g, status, h, res.first, res.length, total) }
		return sink_decision(g, res.length)
	}
	// Whole representation: 200 only; an unsolicited 206 is rejected.
	if status != 200 {
		g.reason = .Invalid_Response
		return http.Decision{action = .Reject}
	}
	if header_count(h, "content-length") > 1 || header_count(h, "etag") > 1 {
		g.reason = .Invalid_Response
		return http.Decision{action = .Reject}
	}
	if tag, pinned := g.pin_etag.?; pinned {
		raw, found := header_first(h, "etag")
		got, ok := parse_etag(trim_ows(raw))
		if !found || !ok || !strong_eq(got, ETag{false, tag}) {
			g.reason = .Precondition_Failed
			return http.Decision{action = .Reject}
		}
	}
	if g.stream != nil { return stream_accept(g, status, h, 0, nil, nil) }
	if n, known := g.expect_len.?; known { return sink_decision(g, n) }
	return sink_decision(g, g.max_memory)
}

@(private = "file")
sink_decision :: proc(g: ^Gate, length: u64) -> http.Decision {
	if g.file {
		r := g.region
		r.length = length
		return http.Decision{action = .File, limit = length, expected = length, region = r}
	}
	if length > g.max_memory {
		g.reason = .Limit
		return http.Decision{action = .Reject}
	}
	if _, known := g.expect_len.?; known || g.want_range {
		return http.Decision{action = .Memory, limit = length, expected = length}
	}
	return http.Decision{action = .Memory, limit = g.max_memory}
}
