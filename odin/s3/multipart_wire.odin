package s3

import "core:mem"
import "core:unicode/utf8"
import "../../vendor/odin-http-client/odin/http"
import "../s3xml"
import "../sigv4"

// Wire layer of the multipart upload: fixed query forms, opaque upload ids,
// evidence checks and the classification of one exchange into the
// controller's Xfer_Result. Retry accounting is owned by the controller; each
// call here performs exactly one attempt through run_once. Everything here is
// package private: only the frozen upload declarations are public.

@(private = "package")
MAX_UPLOAD_ID_BYTES :: 1024
@(private = "package")
MAX_PART_TAG_BYTES :: 1024
@(private = "package")
MAX_TARGET_BYTES :: 8000

@(private = "package")
Req_Kind :: enum {
	Single,
	Create,
	Part,
	Complete,
	Abort,
}

// valid_upload_id accepts an opaque, printable, non-blank UTF-8 id.
@(private = "package")
valid_upload_id :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > MAX_UPLOAD_ID_BYTES { return false }
	if !utf8.valid_string(id) { return false }
	blank := true
	for ch in transmute([]u8)id {
		if ch < 0x20 || ch == 0x7f { return false }
		if ch != ' ' { blank = false }
	}
	return !blank
}

// encode_upload_id percent-encodes the decoded id once.
@(private = "package")
encode_upload_id :: proc(id: string, allocator: mem.Allocator) -> (enc: string, err: Error) {
	b: sigv4.Buf
	sigv4.buf_init(&b, allocator)
	defer sigv4.buf_destroy(&b)
	sigv4.encode_into(&b, transmute([]u8)id, false)
	if b.err == .Allocation { return "", .Allocation }
	if b.err != .None { return "", .Limit }
	return clone_bytes(b.data[:], allocator)
}

// wire_uri appends a fixed query to the object URI. part == 0 selects a form
// without partNumber; id_enc == "" with part == 0 selects `uploads=`.
@(private = "package")
wire_uri :: proc(base: string, part: u32, id_enc: string, allocator: mem.Allocator) -> (uri: string, err: Error) {
	b: sigv4.Buf
	sigv4.buf_init(&b, allocator)
	defer sigv4.buf_destroy(&b)
	sigv4.buf_put_string(&b, base)
	sigv4.buf_put_byte(&b, '?')
	if len(id_enc) == 0 {
		sigv4.buf_put_string(&b, "uploads=")
	} else {
		if part > 0 {
			sigv4.buf_put_string(&b, "partNumber=")
			put_u64(&b, u64(part))
			sigv4.buf_put_byte(&b, '&')
		}
		sigv4.buf_put_string(&b, "uploadId=")
		sigv4.buf_put_string(&b, id_enc)
	}
	if b.err == .Allocation { return "", .Allocation }
	if b.err != .None || len(b.data) > MAX_TARGET_BYTES { return "", .Limit }
	return clone_bytes(b.data[:], allocator)
}

// part_tag validates the ETag header of an UploadPart response. The returned
// value keeps the outer quotes. The value must be usable as XML 1.0 text,
// because the completion document embeds it verbatim (escaped once).
@(private = "package")
part_tag :: proc(h: []Header_Pair) -> (tag: string, ok: bool) {
	if header_count(h, "etag") != 1 { return "", false }
	raw, _ := header_first(h, "etag")
	v := trim_ows(raw)
	e, valid := parse_etag(v)
	if !valid || e.weak || len(e.tag) == 0 { return "", false }
	if len(v) > MAX_PART_TAG_BYTES || !s3xml.valid_xml_text(transmute([]u8)v) { return "", false }
	return v, true
}

// classify maps a failed attempt to the controller result. Parts treat
// transport failures as retryable; the other requests retry only a definitive,
// fully received service rejection. After the request was dispatched, lost or
// corrupted response evidence of a non-part request is never a definitive
// answer.
@(private = "package")
classify :: proc(e: Error, info: Attempt_Info, kind: Req_Kind) -> Xfer_Result {
	if !info.dispatched { return .Local }
	if info.kind == .Trust { return .Local }
	if e == .Invalid_Input || e == .Invalid_Header || e == .Policy_Denied || e == .Plain_Http_Not_Allowed { return .Local }
	code_bytes := info.code
	code := string(code_bytes[:info.code_n])
	switch info.kind {
	case .Trust, .Local:
		// Framing, length, limit or allocation failure after dispatch. A part
		// is simply rejected; a cleanup request lost its evidence (Unknown).
		if kind == .Part { return .Rejected }
		return .Lost
	case .Transport:
		if kind == .Part { return .Retryable }
		return .Lost
	case .Status:
		retryable := should_retry(.Status, info.status, code, true, 1)
		if kind == .Part {
			if retryable { return .Retryable }
			return .Rejected
		}
		if retryable {
			if info.service_code { return .Retryable }
			return .Lost // bare gateway failure can hide a remote effect
		}
		return .Rejected
	}
	return .Lost
}

// Create_Evidence is the trusted result of a CreateMultipartUpload.
@(private = "package")
Create_Evidence :: struct {
	id:        string, // owned decoded id
	id_enc:    string, // owned
	abort_uri: string, // owned
}

@(private = "package")
evidence_destroy :: proc(e: ^Create_Evidence, allocator: mem.Allocator) {
	if len(e.id) > 0 { delete(e.id, allocator) }
	if len(e.id_enc) > 0 { delete(e.id_enc, allocator) }
	if len(e.abort_uri) > 0 { delete(e.abort_uri, allocator) }
	e^ = {}
}

// eval_create checks a 2xx response to Create. Anything short of a matching,
// usable id after a 200 is Lost: the session may exist without an id.
//
// Once a trustworthy id and its cleanup URI exist the session is armed and
// the result is Ok even when `err` is nonzero: a nonzero err with Ok means "the
// session exists and must be cleaned up, but the upload cannot proceed" (the
// longest part target does not fit). It is never reported as a local failure
// without a remote effect, because Create was already accepted.
@(private = "package")
eval_create :: proc(c: ^Client, resp: ^http.Response, bucket, key, base: string) -> (ev: Create_Evidence, res: Xfer_Result, err: Error) {
	if resp.head.status != 200 { return {}, .Lost, .Invalid_Response }
	res_x, out := s3xml.parse_create_multipart(u16(resp.head.status), string(resp.body), c.allocator)
	switch out.kind {
	case .Service_Error:
		code := out.error.code
		retry := retryable_code(code)
		s3xml.destroy_outcome(&out, c.allocator)
		if retry { return {}, .Retryable, .Unavailable }
		return {}, .Rejected, .Http_Error
	case .Local_Failure:
		return {}, .Lost, .Invalid_Response
	case .Success:
	}
	defer s3xml.destroy_create_multipart(&res_x, c.allocator)
	if res_x.bucket != bucket || res_x.key != key || !valid_upload_id(res_x.upload_id) {
		return {}, .Lost, .Invalid_Response
	}
	id, e1 := clone_bytes(transmute([]u8)res_x.upload_id, c.allocator)
	if e1 != .None { return {}, .Lost, .Allocation }
	ev.id = id
	enc, e2 := encode_upload_id(id, c.allocator)
	if e2 != .None {
		evidence_destroy(&ev, c.allocator)
		return {}, .Lost, e2
	}
	ev.id_enc = enc
	au, e3 := wire_uri(base, 0, enc, c.allocator)
	if e3 != .None {
		evidence_destroy(&ev, c.allocator)
		return {}, .Lost, e3
	}
	ev.abort_uri = au
	// The longest part target must fit before anything is scheduled. The
	// session is already armed: report it so cleanup runs.
	if len(base) + len("?partNumber=10000&uploadId=") + len(enc) > MAX_TARGET_BYTES {
		return ev, .Ok, .Limit
	}
	return ev, .Ok, .None
}

// Commit_Evidence is the validated completion result.
@(private = "package")
Commit_Evidence :: struct {
	tag:     string, // owned opaque tag without quotes
	refusal: Upload_Refusal, // of an error document
}

// eval_complete decides whether a 2xx to Complete proves the commit. As with
// eval_create, Ok with a nonzero err means the commit is proven but the local
// copy of the final tag could not be retained.
@(private = "package")
eval_complete :: proc(c: ^Client, resp: ^http.Response, bucket, key: string) -> (ev: Commit_Evidence, res: Xfer_Result, err: Error) {
	if resp.head.status != 200 { return {}, .Lost, .Invalid_Response }
	r, out := s3xml.parse_complete_multipart(u16(resp.head.status), string(resp.body), c.allocator)
	switch out.kind {
	case .Service_Error:
		synthetic := len(out.error.backing) == 0
		retry := retryable_code(out.error.code)
		refusal := refusal_of(resp.head.status, out.error.code)
		s3xml.destroy_outcome(&out, c.allocator)
		if synthetic { return {}, .Lost, .Invalid_Response } // cannot establish either way
		if retry { return {}, .Retryable, .Unavailable }
		return {refusal = refusal}, .Rejected, .Http_Error
	case .Local_Failure:
		return {}, .Lost, .Invalid_Response
	case .Success:
	}
	defer s3xml.destroy_complete_multipart(&r, c.allocator)
	if len(r.bucket) > 0 && r.bucket != bucket { return {}, .Lost, .Invalid_Response }
	if len(r.key) > 0 && r.key != key { return {}, .Lost, .Invalid_Response }
	e, ok := parse_etag(r.etag)
	if !ok || e.weak || len(e.tag) == 0 { return {}, .Lost, .Invalid_Response }
	t, te := clone_bytes(transmute([]u8)e.tag, c.allocator)
	if te != .None { return {}, .Ok, te }
	return Commit_Evidence{tag = t}, .Ok, .None
}

// eval_single applies the tolerant PUT tag rule to a 200. Ok with a nonzero err
// means the PUT is proven but the tag copy failed.
@(private = "package")
eval_single :: proc(c: ^Client, resp: ^http.Response) -> (p: Put_Result, res: Xfer_Result, err: Error) {
	if resp.head.status != 200 { return {}, .Lost, .Invalid_Response }
	if e, ok := put_etag(as_pairs(resp.head.fields)); ok {
		tag, te := clone_bytes(transmute([]u8)e.tag, c.allocator)
		if te != .None { return {}, .Ok, te }
		p.has_etag = true
		p.etag = tag
		p.weak = e.weak
	}
	return p, .Ok, .None
}

// build_complete_xml encodes the ordered parts. The codec escapes each tag once.
@(private = "package")
build_complete_xml :: proc(c: ^Client, tags: []string) -> (xml: []u8, err: Error) {
	parts, perr := make([]s3xml.Completed_Part, len(tags), c.allocator)
	if perr != nil { return nil, .Allocation }
	defer delete(parts, c.allocator)
	for t, i in tags {
		if i > 0xffff { return nil, .Limit }
		parts[i] = s3xml.Completed_Part{part_number = u16(i + 1), etag = t}
	}
	x, f := s3xml.encode_complete_multipart_request(parts, c.allocator)
	if f != .None {
		if f == .Allocation { return nil, .Allocation }
		return nil, .Limit
	}
	if u64(len(x)) > min(c.max_upload, u64(s3xml.MAX_BYTES)) {
		delete(x, c.allocator)
		return nil, .Limit
	}
	return x, .None
}
