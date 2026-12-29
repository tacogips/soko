package s3xml

import "core:mem"

// Response decoders. Every parse_* proc:
//   1. validates and parses the whole body (parse_document),
//   2. dispatches on the validated root: Error roots become Service_Error on
//      any status, non-2xx never yields success,
//   3. validates the typed shape (pass 1, no writes except in-place URL
//      decoding of the private scratch text),
//   4. allocates one backing buffer plus record slices and fills them
//      (pass 2, cannot fail except by allocation, which unwinds fully).

@(private)
Ctx :: struct {
	d:       ^Document,
	build:   bool,
	backing: []u8,
	n1, n2:  int, // record counts discovered in pass 1
}

@(private)
name_is :: proc(d: ^Document, i: int, name: string) -> bool {
	n := d.nodes[i]
	return n.in_ns && string(d.input[n.name_off:n.name_off + n.name_len]) == name
}

// container rejects non-whitespace character data between children.
@(private)
container :: proc(d: ^Document, i: int) -> Failure {
	n := d.nodes[i]
	if n.mixed {return .Wrong_Shape}
	// A container with no child elements never sets `mixed`; check its text too.
	if n.text_len > 0 && !all_xml_ws(d.text[n.text_off:n.text_off + n.text_len]) {return .Wrong_Shape}
	return .None
}

// child_leaf finds the single direct child `name` that must contain no
// elements. idx == NONE when absent; duplicates are rejected.
@(private)
child_leaf :: proc(d: ^Document, parent: int, name: string) -> (idx: int, f: Failure) {
	idx = NONE
	for ch := d.nodes[parent].first_child; ch != NONE; ch = d.nodes[ch].next {
		if !name_is(d, ch, name) {continue}
		if idx != NONE {return NONE, .Wrong_Shape}
		idx = ch
	}
	if idx != NONE && d.nodes[idx].first_child != NONE {return NONE, .Wrong_Shape}
	return idx, .None
}

@(private)
req_leaf :: proc(d: ^Document, parent: int, name: string) -> (idx: int, f: Failure) {
	idx, f = child_leaf(d, parent, name)
	if f == .None && idx == NONE {f = .Wrong_Shape}
	return
}

// child_container: at most one direct child `name`; returns NONE when absent.
@(private)
child_container :: proc(d: ^Document, parent: int, name: string) -> (idx: int, f: Failure) {
	idx = NONE
	for ch := d.nodes[parent].first_child; ch != NONE; ch = d.nodes[ch].next {
		if !name_is(d, ch, name) {continue}
		if idx != NONE {return NONE, .Wrong_Shape}
		idx = ch
	}
	if idx != NONE {f = container(d, idx)}
	return
}

@(private)
leaf_bytes :: proc(d: ^Document, i: int) -> string {
	n := d.nodes[i]
	return string(d.text[n.text_off:n.text_off + n.text_len])
}

@(private)
str :: proc(c: ^Ctx, i: int) -> string {
	if !c.build || i == NONE {return ""}
	n := c.d.nodes[i]
	return string(c.backing[n.text_off:n.text_off + n.text_len])
}

@(private)
opt_str :: proc(c: ^Ctx, i: int) -> Maybe(string) {
	if i == NONE {return nil}
	return str(c, i)
}

// url_leaf applies the single EncodingType=url pass in place (pass 1 only).
@(private)
url_leaf :: proc(c: ^Ctx, i: int, encoded: bool) -> Failure {
	if c.build || !encoded || i == NONE {return .None}
	n := &c.d.nodes[i]
	nl, ok := url_decode_in_place(c.d.text[n.text_off:n.text_off + n.text_len])
	if !ok {return .Malformed}
	n.text_len = nl
	return .None
}

@(private)
number_failure :: proc(e: Number_Error) -> Failure {
	switch e {
	case .None:
		return .None
	case .Syntax:
		return .Malformed
	case .Overflow:
		return .Overflow
	}
	return .Malformed
}

@(private)
seal :: proc(c: ^Ctx, allocator: mem.Allocator) -> bool {
	b, err := make([]u8, len(c.d.text), allocator)
	if err != nil {return false}
	copy(b, c.d.text[:])
	c.backing = b
	return true
}

// begin parses the body and decides whether the outcome is already final.
@(private)
begin :: proc(
	status: u16,
	body: string,
	root: string,
	allocator: mem.Allocator,
) -> (
	doc: Document,
	o: Outcome,
	done: bool,
) {
	d, f := parse_document(transmute([]u8)body, allocator)
	if f != .None {return {}, local_failure(f), true}
	if d.verdict == .Service_Error {
		e, ef := build_error(&d, status, allocator)
		if ef != .None {return d, local_failure(ef), true}
		return d, Outcome{kind = .Service_Error, error = e}, true
	}
	if status < 200 || status > 299 {return d, local_failure(.Wrong_Shape), true}
	if !name_is(&d, 0, root) {return d, local_failure(.Wrong_Shape), true}
	return d, {}, false
}

// parse_error decodes a standalone error body (any HTTP status), mirroring
// soko-s3-core parse_error_xml. A valid <Error> root with a Code yields
// .Service_Error; anything else is a .Local_Failure and never .Success.
parse_error :: proc(status: u16, body: string, allocator := context.allocator) -> Outcome {
	d, f := parse_document(transmute([]u8)body, allocator)
	defer document_destroy(&d)
	if f != .None {return local_failure(f)}
	if d.verdict != .Service_Error {return local_failure(.Wrong_Shape)}
	e, ef := build_error(&d, status, allocator)
	if ef != .None {return local_failure(ef)}
	return Outcome{kind = .Service_Error, error = e}
}

@(private)
build_error :: proc(d: ^Document, status: u16, allocator: mem.Allocator) -> (e: S3_Error, f: Failure) {
	if f = container(d, 0); f != .None {return}
	code_i, msg_i, res_i, rid_i: int
	if code_i, f = req_leaf(d, 0, "Code"); f != .None {return}
	if msg_i, f = child_leaf(d, 0, "Message"); f != .None {return}
	if res_i, f = child_leaf(d, 0, "Resource"); f != .None {return}
	if rid_i, f = child_leaf(d, 0, "RequestId"); f != .None {return}
	c := Ctx {
		d     = d,
		build = true,
	}
	if !seal(&c, allocator) {return {}, .Allocation}
	return S3_Error {
			status = status,
			code = str(&c, code_i),
			message = str(&c, msg_i),
			resource = opt_str(&c, res_i),
			request_id = opt_str(&c, rid_i),
			backing = c.backing,
		},
		.None
}

// ---------------------------------------------------------------- ListBuckets

@(private)
extract_buckets :: proc(c: ^Ctx, out: ^List_Buckets_Result) -> Failure {
	d := c.d
	if f := container(d, 0); f != .None {return f}
	bi, f := child_container(d, 0, "Buckets")
	if f != .None {return f}
	if bi == NONE {return .Wrong_Shape}
	// IsTruncated of the document, or either token, marks a list in pages.
	truncated, token, next: int
	if truncated, f = child_leaf(d, 0, "IsTruncated"); f != .None {return f}
	if token, f = child_leaf(d, 0, "ContinuationToken"); f != .None {return f}
	if next, f = child_leaf(d, 0, "NextContinuationToken"); f != .None {return f}
	more := false
	if truncated != NONE {
		switch leaf_bytes(d, truncated) {
		case "true":
			more = true
		case "false":
		case:
			return .Wrong_Shape
		}
	}
	for i in ([?]int{token, next}) {more ||= i != NONE && d.nodes[i].text_len > 0}
	if c.build {out.more = more}
	k := 0
	for ch := d.nodes[bi].first_child; ch != NONE; ch = d.nodes[ch].next {
		if !name_is(d, ch, "Bucket") {continue}
		if shape_err := container(d, ch); shape_err != .None {return shape_err}
		ni, f1 := req_leaf(d, ch, "Name")
		if f1 != .None {return f1}
		ci, f2 := req_leaf(d, ch, "CreationDate")
		if f2 != .None {return f2}
		if c.build {out.buckets[k] = Bucket_Item{str(c, ni), str(c, ci)}}
		k += 1
	}
	c.n1 = k
	return .None
}

parse_list_buckets :: proc(
	status: u16,
	body: string,
	allocator := context.allocator,
) -> (
	res: List_Buckets_Result,
	out: Outcome,
) {
	doc, o, done := begin(status, body, "ListAllMyBucketsResult", allocator)
	defer document_destroy(&doc)
	if done {return {}, o}
	c := Ctx {
		d = &doc,
	}
	if f := extract_buckets(&c, &res); f != .None {return {}, local_failure(f)}
	if !seal(&c, allocator) {return {}, local_failure(.Allocation)}
	items, err := make([]Bucket_Item, c.n1, allocator)
	if err != nil {
		delete(c.backing, allocator)
		return {}, local_failure(.Allocation)
	}
	res.buckets = items
	c.build = true
	extract_buckets(&c, &res)
	res.backing = c.backing
	return res, {}
}

// -------------------------------------------------------------- ListObjectsV2

@(private)
extract_list :: proc(c: ^Ctx, out: ^List_Objects_V2_Result) -> Failure {
	d := c.d
	if f := container(d, 0); f != .None {return f}
	enc_i, f := child_leaf(d, 0, "EncodingType")
	if f != .None {return f}
	encoded := false
	if enc_i != NONE {
		if leaf_bytes(d, enc_i) != "url" {return .Wrong_Shape}
		encoded = true
	}
	name_i, prefix_i, mk_i, tr_i, sa_i, ct_i, nt_i: int
	if name_i, f = req_leaf(d, 0, "Name"); f != .None {return f}
	if prefix_i, f = child_leaf(d, 0, "Prefix"); f != .None {return f}
	if mk_i, f = req_leaf(d, 0, "MaxKeys"); f != .None {return f}
	if tr_i, f = req_leaf(d, 0, "IsTruncated"); f != .None {return f}
	if sa_i, f = child_leaf(d, 0, "StartAfter"); f != .None {return f}
	if ct_i, f = child_leaf(d, 0, "ContinuationToken"); f != .None {return f}
	if nt_i, f = child_leaf(d, 0, "NextContinuationToken"); f != .None {return f}

	mk: u32
	truncated := false
	if !c.build {
		e: Number_Error
		mk, e = decimal_u32(leaf_bytes(d, mk_i))
		if f = number_failure(e); f != .None {return f}
		switch leaf_bytes(d, tr_i) {
		case "true":
			truncated = true
		case "false":
		case:
			return .Wrong_Shape
		}
		for i in ([?]int{prefix_i, sa_i, ct_i, nt_i}) {
			if f = url_leaf(c, i, encoded); f != .None {return f}
		}
	} else {
		mk, _ = decimal_u32(leaf_bytes(d, mk_i))
		truncated = leaf_bytes(d, tr_i) == "true"
		out.name = str(c, name_i)
		out.prefix = str(c, prefix_i)
		out.start_after = opt_str(c, sa_i)
		out.continuation_token = opt_str(c, ct_i)
		out.next_continuation_token = opt_str(c, nt_i)
		out.max_keys = mk
		out.is_truncated = truncated
	}

	k, np := 0, 0
	for ch := d.nodes[0].first_child; ch != NONE; ch = d.nodes[ch].next {
		switch {
		case name_is(d, ch, "Contents"):
			if f = container(d, ch); f != .None {return f}
			key_i, lm_i, et_i, sz_i: int
			if key_i, f = req_leaf(d, ch, "Key"); f != .None {return f}
			if lm_i, f = req_leaf(d, ch, "LastModified"); f != .None {return f}
			if et_i, f = req_leaf(d, ch, "ETag"); f != .None {return f}
			if sz_i, f = req_leaf(d, ch, "Size"); f != .None {return f}
			size: u64
			if !c.build {
				e: Number_Error
				size, e = decimal_u64(leaf_bytes(d, sz_i))
				if f = number_failure(e); f != .None {return f}
				if f = url_leaf(c, key_i, encoded); f != .None {return f}
			} else {
				size, _ = decimal_u64(leaf_bytes(d, sz_i))
				out.contents[k] = Object_Item{str(c, key_i), str(c, lm_i), str(c, et_i), size}
			}
			k += 1
		case name_is(d, ch, "CommonPrefixes"):
			if f = container(d, ch); f != .None {return f}
			for pc := d.nodes[ch].first_child; pc != NONE; pc = d.nodes[pc].next {
				if !name_is(d, pc, "Prefix") {continue}
				if d.nodes[pc].first_child != NONE {return .Wrong_Shape}
				if f = url_leaf(c, pc, encoded); f != .None {return f}
				if c.build {out.common_prefixes[np] = str(c, pc)}
				np += 1
			}
		}
	}
	c.n1, c.n2 = k, np
	return .None
}

parse_list_objects_v2 :: proc(
	status: u16,
	body: string,
	allocator := context.allocator,
) -> (
	res: List_Objects_V2_Result,
	out: Outcome,
) {
	doc, o, done := begin(status, body, "ListBucketResult", allocator)
	defer document_destroy(&doc)
	if done {return {}, o}
	c := Ctx {
		d = &doc,
	}
	if f := extract_list(&c, &res); f != .None {return {}, local_failure(f)}
	if !seal(&c, allocator) {return {}, local_failure(.Allocation)}
	contents, e1 := make([]Object_Item, c.n1, allocator)
	if e1 != nil {
		delete(c.backing, allocator)
		return {}, local_failure(.Allocation)
	}
	prefixes, e2 := make([]string, c.n2, allocator)
	if e2 != nil {
		delete(contents, allocator)
		delete(c.backing, allocator)
		return {}, local_failure(.Allocation)
	}
	res.contents = contents
	res.common_prefixes = prefixes
	c.build = true
	extract_list(&c, &res)
	res.backing = c.backing
	return res, {}
}

// -------------------------------------------------------------- DeleteObjects

@(private)
extract_delete :: proc(c: ^Ctx, out: ^Delete_Objects_Result) -> Failure {
	d := c.d
	if f := container(d, 0); f != .None {return f}
	nd, ne := 0, 0
	for ch := d.nodes[0].first_child; ch != NONE; ch = d.nodes[ch].next {
		switch {
		case name_is(d, ch, "Deleted"):
			if shape_err := container(d, ch); shape_err != .None {return shape_err}
			ki, f := req_leaf(d, ch, "Key")
			if f != .None {return f}
			if c.build {out.deleted[nd] = str(c, ki)}
			nd += 1
		case name_is(d, ch, "Error"):
			if shape_err := container(d, ch); shape_err != .None {return shape_err}
			ki, f1 := req_leaf(d, ch, "Key")
			if f1 != .None {return f1}
			ci, f2 := req_leaf(d, ch, "Code")
			if f2 != .None {return f2}
			mi, f3 := req_leaf(d, ch, "Message")
			if f3 != .None {return f3}
			if c.build {out.errors[ne] = Delete_Error{str(c, ki), str(c, ci), str(c, mi)}}
			ne += 1
		}
	}
	c.n1, c.n2 = nd, ne
	return .None
}

parse_delete_objects :: proc(
	status: u16,
	body: string,
	allocator := context.allocator,
) -> (
	res: Delete_Objects_Result,
	out: Outcome,
) {
	doc, o, done := begin(status, body, "DeleteResult", allocator)
	defer document_destroy(&doc)
	if done {return {}, o}
	c := Ctx {
		d = &doc,
	}
	if f := extract_delete(&c, &res); f != .None {return {}, local_failure(f)}
	if !seal(&c, allocator) {return {}, local_failure(.Allocation)}
	deleted, e1 := make([]string, c.n1, allocator)
	if e1 != nil {
		delete(c.backing, allocator)
		return {}, local_failure(.Allocation)
	}
	errors, e2 := make([]Delete_Error, c.n2, allocator)
	if e2 != nil {
		delete(deleted, allocator)
		delete(c.backing, allocator)
		return {}, local_failure(.Allocation)
	}
	res.deleted = deleted
	res.errors = errors
	c.build = true
	extract_delete(&c, &res)
	res.backing = c.backing
	return res, {}
}

// ---------------------------------------------------- Copy / Create / Complete

@(private)
extract_copy :: proc(c: ^Ctx, out: ^Copy_Object_Result) -> Failure {
	d := c.d
	if f := container(d, 0); f != .None {return f}
	lm, f := req_leaf(d, 0, "LastModified")
	if f != .None {return f}
	et, f2 := req_leaf(d, 0, "ETag")
	if f2 != .None {return f2}
	if c.build {out.last_modified, out.etag = str(c, lm), str(c, et)}
	return .None
}

parse_copy_object :: proc(
	status: u16,
	body: string,
	allocator := context.allocator,
) -> (
	res: Copy_Object_Result,
	out: Outcome,
) {
	doc, o, done := begin(status, body, "CopyObjectResult", allocator)
	defer document_destroy(&doc)
	if done {return {}, o}
	c := Ctx {
		d = &doc,
	}
	if f := extract_copy(&c, &res); f != .None {return {}, local_failure(f)}
	if !seal(&c, allocator) {return {}, local_failure(.Allocation)}
	c.build = true
	extract_copy(&c, &res)
	res.backing = c.backing
	return res, {}
}

@(private)
extract_create :: proc(c: ^Ctx, out: ^Create_Multipart_Result) -> Failure {
	d := c.d
	if f := container(d, 0); f != .None {return f}
	bi, f := req_leaf(d, 0, "Bucket")
	if f != .None {return f}
	ki, f2 := req_leaf(d, 0, "Key")
	if f2 != .None {return f2}
	ui, f3 := req_leaf(d, 0, "UploadId")
	if f3 != .None {return f3}
	if c.build {out.bucket, out.key, out.upload_id = str(c, bi), str(c, ki), str(c, ui)}
	return .None
}

parse_create_multipart :: proc(
	status: u16,
	body: string,
	allocator := context.allocator,
) -> (
	res: Create_Multipart_Result,
	out: Outcome,
) {
	doc, o, done := begin(status, body, "InitiateMultipartUploadResult", allocator)
	defer document_destroy(&doc)
	if done {return {}, o}
	c := Ctx {
		d = &doc,
	}
	if f := extract_create(&c, &res); f != .None {return {}, local_failure(f)}
	if !seal(&c, allocator) {return {}, local_failure(.Allocation)}
	c.build = true
	extract_create(&c, &res)
	res.backing = c.backing
	return res, {}
}

@(private)
extract_complete :: proc(c: ^Ctx, out: ^Complete_Multipart_Result) -> Failure {
	d := c.d
	if f := container(d, 0); f != .None {return f}
	ei, f := req_leaf(d, 0, "ETag")
	if f != .None {return f}
	if d.nodes[ei].text_len == 0 {return .Wrong_Shape}
	li, bi, ki: int
	if li, f = child_leaf(d, 0, "Location"); f != .None {return f}
	if bi, f = child_leaf(d, 0, "Bucket"); f != .None {return f}
	if ki, f = child_leaf(d, 0, "Key"); f != .None {return f}
	if c.build {
		out.location, out.bucket, out.key, out.etag = str(c, li), str(c, bi), str(c, ki), str(c, ei)
	}
	return .None
}

// parse_complete_multipart keeps the Rust compatibility mapping: malformed
// XML, a malformed root Error, a wrong shape or a non-2xx success body become
// a Service_Error{InvalidResponse, "invalid completion XML"} carrying the
// supplied status. Resource failures (Limit, Allocation) stay local.
parse_complete_multipart :: proc(
	status: u16,
	body: string,
	allocator := context.allocator,
) -> (
	res: Complete_Multipart_Result,
	out: Outcome,
) {
	res, out = parse_complete_inner(status, body, allocator)
	if out.kind == .Local_Failure {
		switch out.failure {
		case .Malformed, .Wrong_Shape, .Overflow:
			return {}, Outcome {
					kind = .Service_Error,
					error = S3_Error {
						status = status,
						code = "InvalidResponse",
						message = "invalid completion XML",
					},
				}
		case .None, .Limit, .Invalid_Argument, .Allocation:
		}
	}
	return
}

@(private)
parse_complete_inner :: proc(
	status: u16,
	body: string,
	allocator: mem.Allocator,
) -> (
	res: Complete_Multipart_Result,
	out: Outcome,
) {
	doc, o, done := begin(status, body, "CompleteMultipartUploadResult", allocator)
	defer document_destroy(&doc)
	if done {return {}, o}
	c := Ctx {
		d = &doc,
	}
	if f := extract_complete(&c, &res); f != .None {return {}, local_failure(f)}
	if !seal(&c, allocator) {return {}, local_failure(.Allocation)}
	c.build = true
	extract_complete(&c, &res)
	res.backing = c.backing
	return res, {}
}
