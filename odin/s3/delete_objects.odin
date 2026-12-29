package s3

import "core:crypto/legacy/md5"
import "core:encoding/base64"
import "core:mem"
import "core:strings"
import "../../vendor/odin-http-client/odin/http"
import "../s3xml"
import "../sigv4"
import "batch"
import "effect"

// Delete many objects with one request. The server answers 200 also when it did not delete every
// key, so the caller gets one line for each. What the entries of the answer say about a key and
// about the call is the proved package ./batch; this file compares the names.

Key_Outcome :: enum u8 {
	Unclear, // the answer does not name the key, or names it as deleted and as failed
	Deleted, // also when there was no such object
	Failed,
}

Key_Result :: struct {
	outcome: Key_Outcome,
	effect:  Write_Effect, // what the whole call, with its repeats, may have done to this key
	code:    string, // of a Failed key, "" when it is not usable. Borrowed from the report
}

// Delete_Report is owned by the caller. Destroy with delete_report_destroy and the client's
// allocator; no Key_Result.code may be used after that.
Delete_Report :: struct {
	keys: []Key_Result, // keys[i] is about keys[i] of the call
	deleted, failed, unclear: int, // lines of `keys`
	strangers: int, // entries of the answer about a key that was not asked for
	doc: s3xml.Delete_Objects_Result, // the answer, as sent: do not show its texts as trusted
}

delete_report_destroy :: proc(r: ^Delete_Report, allocator: mem.Allocator) {
	delete(r.keys, allocator)
	s3xml.destroy_delete_objects(&r.doc, allocator)
	r^ = {}
}

@(private = "file")
Delete_Read :: struct {
	doc:       s3xml.Delete_Objects_Result, // owned after `Done`
	allocator: mem.Allocator,
}

@(private = "file")
read_deleted :: proc(user: rawptr, r: ^http.Response) -> Body_Answer {
	k := (^Delete_Read)(user) // lifetime: owned by delete_objects, which waits for run
	if r.head.status != 200 { return {err = .Invalid_Response} }
	doc, out := s3xml.parse_delete_objects(200, string(r.body), k.allocator)
	a := body_answer(&out, k.allocator)
	if a.said == .Done { k.doc = doc }
	return a
}

// judge_key walks through the whole answer for one key. `before` is the effect of the earlier attempts.
@(private = "file")
judge_key :: proc(key: string, doc: ^s3xml.Delete_Objects_Result, before: Write_Effect) -> (line: Key_Result, v: batch.Verdict) {
	for name in doc.deleted {
		if name == key { v = batch.hear(v, .Deleted) }
	}
	code := ""
	temporary := false // one temporary error is enough: the server may still have done it
	for item in doc.errors {
		if item.key != key { continue }
		if v == .Unanswered && safe_token(item.code) { code = item.code } // of the first entry
		v = batch.hear(v, .Error)
		temporary ||= retryable_code(item.code)
	}
	reply := effect.Reply.Unclear
	switch v {
	case .Deleted:
		line.outcome = .Deleted
		reply = .Accepted
	case .Failed:
		line.outcome = .Failed
		line.code = code
		if !temporary { reply = .Refused }
	case .Unanswered, .Contradiction:
	}
	line.effect = effect.add(before, reply)
	return line, v
}

// was_asked reports whether the call named this key.
@(private = "file")
was_asked :: proc(keys: []string, name: string) -> bool {
	for key in keys { if key == name { return true } }
	return false
}

// fill_report writes the lines of `rep`, whose `keys` and `doc` are set. It allocates nothing.
// `code` is the one of the key that decides the error, borrowed from the document.
@(private = "file")
fill_report :: proc(rep: ^Delete_Report, keys: []string, before: Write_Effect) -> (err: Error, code: string, worst: Write_Effect) {
	whole: batch.Whole
	for key, i in keys {
		line, v := judge_key(key, &rep.doc, before)
		if line.outcome == .Failed && whole != .Failed { err, code = code_error(line.code), line.code }
		whole = batch.join(whole, v)
		rep.keys[i] = line
		worst = max(worst, line.effect)
		switch line.outcome {
		case .Deleted:
			rep.deleted += 1
		case .Failed:
			rep.failed += 1
		case .Unclear:
			rep.unclear += 1
		}
	}
	for name in rep.doc.deleted { if !was_asked(keys, name) { rep.strangers += 1 } }
	for item in rep.doc.errors { if !was_asked(keys, item.key) { rep.strangers += 1 } }
	if whole == .Unclear || (whole == .Done && rep.strangers > 0) { err = .Invalid_Response }
	return err, code, worst
}

// content_md5 is the Base64 form of the MD5 of the body. S3 asks for it on this request; it
// protects nothing here, because the signature covers the SHA-256 of the same bytes.
@(private = "file")
content_md5 :: proc(body: []u8, out: ^[24]u8) -> string {
	digest: [md5.DIGEST_SIZE]u8
	h: md5.Context
	md5.init(&h)
	md5.update(&h, body)
	md5.final(&h, digest[:])
	text, e := base64.encode_into_buf(out[:], digest[:])
	assert(e == nil) // 16 bytes are always 24 characters
	return string(text)
}

// delete_objects deletes 1 to 1000 objects of one bucket with one request. It needs the
// capability Delete. A key that does not exist counts as deleted; a key given twice gets the same
// line twice. The error is None only when the server confirmed every key and named no other.
//
// Unlike the other calls it returns a result together with an error: whenever the server sent a
// whole list, the report says what became of each key, and the caller must destroy it. The error
// is then the one of the first Failed key, or Invalid_Response. Without a list `report.keys` is
// empty and Failure.effect holds for every key. A single key that failed is not tried again.
delete_objects :: proc(
	c: ^Client,
	bucket: string,
	keys: []string,
	fail: ^Failure = nil,
) -> (report: Delete_Report, err: Error) {
	OP :: Operation.Delete_Objects
	if e := authorize(c, OP, fail); e != .None { return {}, e }
	if len(keys) == 0 { return {}, set_fail(c, fail, OP, .Invalid_Input, 0, "", "", 0) }
	if len(keys) > s3xml.MAX_DELETE_KEYS { return {}, set_fail(c, fail, OP, .Limit, 0, "", "", 0) }
	for key in keys {
		if !valid_key(key) { return {}, set_fail(c, fail, OP, .Invalid_Key, 0, "", "", 0) }
	}
	t, te := build_target(c.parts, c.addressing, bucket, nil, nil, c.allocator)
	if te != .None { return {}, set_fail(c, fail, OP, te, 0, "", "", 0) }
	defer target_destroy(&t, c.allocator)
	uri, ue := strings.concatenate({t.uri, "?delete="}, c.allocator)
	if ue != nil { return {}, set_fail(c, fail, OP, .Allocation, 0, "", "", 0) }
	defer delete(uri, c.allocator)

	// Not quiet: a quiet server does not name the keys that it deleted.
	body, xf := s3xml.encode_delete_objects_request(keys, false, c.allocator)
	#partial switch xf {
	case .None:
	case .Allocation:
		return {}, set_fail(c, fail, OP, .Allocation, 0, "", "", 0)
	case .Limit:
		return {}, set_fail(c, fail, OP, .Limit, 0, "", "", 0)
	case:
		return {}, set_fail(c, fail, OP, .Invalid_Input, 0, "", "", 0)
	}
	defer delete(body, c.allocator)
	if u64(len(body)) > c.max_upload { return {}, set_fail(c, fail, OP, .Limit, 0, "", "", 0) }
	// Made before anything is sent, so that a list that was read can always be reported.
	lines, le := make([]Key_Result, len(keys), c.allocator)
	if le != nil { return {}, set_fail(c, fail, OP, .Allocation, 0, "", "", 0) }
	handed_over := false
	defer if !handed_over { delete(lines, c.allocator) }

	sum: [24]u8
	hex := sigv4.digest_hex(sigv4.sha256(body))
	hdrs := [1]sigv4.Header{{"content-md5", content_md5(body, &sum)}}
	// lifetime: read and g outlive run, which is synchronous.
	read := Delete_Read{allocator = c.allocator}
	g := Gate{op = OP, max_memory = min(c.max_resp, u64(s3xml.MAX_BYTES))}
	s := Request_Spec{
		op = OP, method = .POST, target = Target{host = t.host, path = t.path, uri = uri},
		extra = hdrs[:], source = body, digest = string(hex[:]), gate = &g,
		replayable = true, read_body = read_deleted, body_user = &read,
	}
	info: Run_Info
	r, e := run(c, &s, fail, &info)
	if e != .None { return {}, e }
	defer http.response_destroy(&r)

	made := Delete_Report{keys = lines, doc = read.doc}
	handed_over = true
	// run took the list for a success of all; only its lines say what was done.
	whole, code, worst := fill_report(&made, keys, info.before)
	if whole != .None {
		set_fail(c, fail, OP, whole, r.head.status, code, header_request_id(&r), info.attempts, info.retries)
		if fail != nil { fail.effect = worst }
	}
	return made, whole
}
