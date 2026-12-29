package s3

import "core:mem"
import "../sigv4"

// What get_object_bytes and get_object_stream do before they send: the target, the headers and
// what the gate must find in the answer.

@(private)
Get_Parts :: struct {
	allocator: mem.Allocator, // of the client
	target:    Target,
	extra:     [dynamic]sigv4.Header, // its values borrow from range_buf and the caller's options
	range_buf: sigv4.Buf,
}

@(private)
get_parts_destroy :: proc(p: ^Get_Parts) {
	target_destroy(&p.target, p.allocator)
	delete(p.extra)
	p.extra = nil
	sigv4.buf_destroy(&p.range_buf)
}

// strong_tag extracts the opaque tag when the wire value is a strong ETag.
@(private = "file")
strong_tag :: proc(v: Maybe(string)) -> (tag: string, has: bool, err: Error) {
	s, ok := v.?
	if !ok || s == "*" { return "", false, .None } // wildcard pins nothing
	e, valid := parse_etag(s)
	if !valid || e.weak { return "", false, .Invalid_Header }
	return e.tag, true, .None
}

// get_parts_prepare checks the wishes of the caller and writes them into the request and the gate.
// Nothing is sent. p begins as {}; the caller destroys it also after an error.
@(private)
get_parts_prepare :: proc(
	p: ^Get_Parts, c: ^Client, bucket, key: string,
	range: Maybe(Range_Spec), if_match, if_none_match: Maybe(string), pin_total: Maybe(u64), g: ^Gate,
) -> Error {
	p.allocator = c.allocator
	te: Error
	p.target, te = build_target(c.parts, c.addressing, bucket, key, nil, p.allocator)
	if te != .None { return te }
	xerr: mem.Allocator_Error
	p.extra, xerr = make([dynamic]sigv4.Header, 0, 4, p.allocator)
	if xerr != nil { return .Allocation }

	if spec, ok := range.?; ok {
		if e := validate_range_spec(spec); e != .None { return e }
		// A pinned total makes satisfiability known locally: resolve it before
		// anything is sent.
		if total, pinned := pin_total.?; pinned {
			if _, re := resolve_range(spec, total); re != .None { return re }
		}
		sigv4.buf_init(&p.range_buf, p.allocator)
		format_range_header(&p.range_buf, spec)
		if p.range_buf.err != .None { return .Allocation }
		if _, ae := append(&p.extra, sigv4.Header{"range", string(p.range_buf.data[:])}); ae != nil { return .Allocation }
		g.want_range = true
		g.spec = spec
		g.pin_total = pin_total
	}
	if e := add_condition(&p.extra, "if-match", if_match); e != .None { return e }
	if e := add_condition(&p.extra, "if-none-match", if_none_match); e != .None { return e }
	tag, has_tag, terr := strong_tag(if_match)
	if terr != .None { return terr }
	if has_tag { g.pin_etag = tag }
	return .None
}

// get_parts_request borrows p and g, which must outlive the exchange.
@(private)
get_parts_request :: proc(p: ^Get_Parts, g: ^Gate) -> Request_Spec {
	return Request_Spec{
		op = .Get_Object, method = .GET, target = p.target, extra = p.extra[:],
		digest = EMPTY_SHA256_HEX, gate = g, replayable = true,
	}
}
