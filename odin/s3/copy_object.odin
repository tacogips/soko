package s3

import "core:mem"
import "../../vendor/odin-http-client/odin/http"
import "../s3xml"
import "../sigv4"

// Copy one object on the server. S3 may send the 200 before the copy has ended and report an
// error in the body, so only a whole CopyObjectResult is a success.

Copy_Options :: struct {
	// Copy only while the source has this strong ETag, in wire form: `"abc"`.
	source_if_match: Maybe(string),
}

// The strings are owned by the client's allocator. Destroy with copy_result_destroy.
Copy_Result :: struct {
	has_etag:      bool, // false when the server sent no readable one; the copy is made
	etag:          string, // opaque tag without quotes
	weak:          bool,
	last_modified: string, // as sent
}

copy_result_destroy :: proc(r: ^Copy_Result, allocator: mem.Allocator) {
	free_str(r.etag, allocator)
	free_str(r.last_modified, allocator)
	r^ = {}
}

@(private = "file")
Copy_Read :: struct {
	doc:       s3xml.Copy_Object_Result, // owned after `Done`
	allocator: mem.Allocator,
}

@(private = "file")
read_copy :: proc(user: rawptr, r: ^http.Response) -> Body_Answer {
	k := (^Copy_Read)(user) // lifetime: owned by copy_object, which waits for run
	if r.head.status != 200 { return {err = .Invalid_Response} }
	doc, out := s3xml.parse_copy_object(200, string(r.body), k.allocator)
	a := body_answer(&out, k.allocator)
	if a.said == .Done { k.doc = doc }
	return a
}

@(private = "file")
copy_finish :: proc(doc: ^s3xml.Copy_Object_Result, allocator: mem.Allocator) -> (Copy_Result, Error) {
	made: Copy_Result
	e: Error
	if made.last_modified, e = dup(doc.last_modified, allocator); e != .None { return {}, e }
	if tag, ok := parse_etag(trim_ows(doc.etag)); ok {
		if made.etag, e = dup(tag.tag, allocator); e != .None {
			copy_result_destroy(&made, allocator)
			return {}, e
		}
		made.has_etag, made.weak = true, tag.weak
	}
	return made, .None
}

// copy_object copies an object, also to another bucket of the same endpoint. It needs the
// capabilities Read and Write. A repeat after a lost answer copies again, and may replace what
// another client wrote meanwhile, as a repeated PUT does. Large objects take the server long:
// the whole copy must end within Config.request_timeout.
copy_object :: proc(
	c: ^Client,
	src_bucket, src_key, dst_bucket, dst_key: string,
	opts: Copy_Options = {},
	fail: ^Failure = nil,
) -> (res: Copy_Result, err: Error) {
	OP :: Operation.Copy_Object
	if e := authorize(c, OP, fail); e != .None { return {}, e }
	if !valid_bucket(src_bucket) { return {}, set_fail(c, fail, OP, .Invalid_Bucket, 0, "", "", 0) }
	if !valid_key(src_key) { return {}, set_fail(c, fail, OP, .Invalid_Key, 0, "", "", 0) }
	hdrs: [2]sigv4.Header
	n := 1
	if want, ok := opts.source_if_match.?; ok {
		tag, valid := parse_etag(want)
		if !valid || tag.weak { return {}, set_fail(c, fail, OP, .Invalid_Header, 0, "", "", 0) }
		hdrs[1] = {"x-amz-copy-source-if-match", want}
		n = 2
	}
	t, te := build_target(c.parts, c.addressing, dst_bucket, dst_key, nil, c.allocator)
	if te != .None { return {}, set_fail(c, fail, OP, te, 0, "", "", 0) }
	defer target_destroy(&t, c.allocator)

	source: sigv4.Buf
	sigv4.buf_init(&source, c.allocator)
	defer sigv4.buf_destroy(&source)
	sigv4.buf_put_byte(&source, '/')
	sigv4.buf_put_string(&source, src_bucket)
	sigv4.buf_put_byte(&source, '/')
	sigv4.encode_into(&source, transmute([]u8)src_key, true) // a `?` in the key must not name a version
	if source.err != .None { return {}, set_fail(c, fail, OP, map_sigv4_error(source.err), 0, "", "", 0) }
	hdrs[0] = {"x-amz-copy-source", string(source.data[:])}

	// lifetime: read and g outlive run, which is synchronous.
	read := Copy_Read{allocator = c.allocator}
	defer s3xml.destroy_copy_object(&read.doc, c.allocator)
	g := Gate{op = OP, max_memory = min(c.max_resp, ERROR_BODY_CAP)}
	s := Request_Spec{
		op = OP, method = .PUT, target = t, extra = hdrs[:n], digest = EMPTY_SHA256_HEX, gate = &g,
		replayable = true, read_body = read_copy, body_user = &read,
	}
	info: Run_Info
	r, e := run(c, &s, fail, &info)
	if e != .None { return {}, e }
	defer http.response_destroy(&r)
	made, me := copy_finish(&read.doc, c.allocator)
	if me != .None { return {}, fail_after_write(c, fail, OP, me, r.head.status, &info) }
	return made, .None
}
