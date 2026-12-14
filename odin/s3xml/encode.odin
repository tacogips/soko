package s3xml

import "core:mem"

// Client request encoders: compact UTF-8, no declaration, no extra whitespace.
// Output is exactly measured first (Writer counting mode), then written into
// one allocation owned by the caller (`delete(xml, allocator)`).

@(private)
put_u16 :: proc(w: ^Writer, v: u16) {
	buf: [5]u8
	i := len(buf)
	x := v
	for {
		i -= 1
		buf[i] = '0' + u8(x % 10)
		x /= 10
		if x == 0 {break}
	}
	put(w, string(buf[i:]))
}

@(private)
finish :: proc(
	emit: proc(_: ^Writer, _: rawptr),
	data: rawptr,
	allocator: mem.Allocator,
) -> (
	xml: []u8,
	f: Failure,
) {
	w := Writer {
		counting = true,
	}
	emit(&w, data)
	if w.over {return nil, .Limit}
	buf, err := make([]u8, w.pos, allocator)
	if err != nil {return nil, .Allocation}
	w = Writer {
		buf = buf,
	}
	emit(&w, data)
	return buf, .None
}

@(private)
Delete_Args :: struct {
	keys:  []string,
	quiet: bool,
}

@(private)
emit_delete :: proc(w: ^Writer, data: rawptr) {
	a := (^Delete_Args)(data)
	put(w, "<Delete>")
	for k in a.keys {
		put(w, "<Object>")
		put_element(w, "Key", k)
		put(w, "</Object>")
	}
	put_element(w, "Quiet", a.quiet ? "true" : "false")
	put(w, "</Delete>")
}

// encode_delete_objects_request: Delete with ordered Object/Key pairs and a
// trailing explicit Quiet. 1..1000 keys; every key valid UTF-8 / XML 1.0.
encode_delete_objects_request :: proc(
	keys: []string,
	quiet: bool,
	allocator := context.allocator,
) -> (
	xml: []u8,
	f: Failure,
) {
	if len(keys) < 1 || len(keys) > MAX_DELETE_KEYS {return nil, .Invalid_Argument}
	for k in keys {
		if !valid_xml_text(transmute([]u8)k) {return nil, .Invalid_Argument}
	}
	args := Delete_Args{keys, quiet}
	return finish(emit_delete, &args, allocator)
}

@(private)
emit_complete :: proc(w: ^Writer, data: rawptr) {
	parts := (^[]Completed_Part)(data)^
	put(w, "<CompleteMultipartUpload>")
	for p in parts {
		put(w, "<Part><PartNumber>")
		put_u16(w, p.part_number)
		put(w, "</PartNumber>")
		put_element(w, "ETag", p.etag)
		put(w, "</Part>")
	}
	put(w, "</CompleteMultipartUpload>")
}

// encode_complete_multipart_request: ordered Part children (PartNumber then
// ETag). 1..10000 parts, nonempty valid ETags; duplicates and order preserved.
encode_complete_multipart_request :: proc(
	parts: []Completed_Part,
	allocator := context.allocator,
) -> (
	xml: []u8,
	f: Failure,
) {
	if len(parts) < 1 || len(parts) > MAX_PARTS {return nil, .Invalid_Argument}
	for p in parts {
		if len(p.etag) == 0 || !valid_xml_text(transmute([]u8)p.etag) {return nil, .Invalid_Argument}
	}
	ps := parts
	return finish(emit_complete, &ps, allocator)
}
