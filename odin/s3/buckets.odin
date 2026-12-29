package s3

import "../../vendor/odin-http-client/odin/http"
import "../s3xml"

// Make, remove and list buckets. A write goes through run like every other, so Failure.effect
// says whether an earlier attempt of the same call may be the cause of a refusal.

// change_bucket sends the one request of create_bucket and delete_bucket. It takes no key, so no
// object can be reached with it.
@(private = "file")
change_bucket :: proc(c: ^Client, op: Operation, method: http.Method, bucket: string, fail: ^Failure) -> Error {
	if e := authorize(c, op, fail); e != .None { return e }
	t, te := build_target(c.parts, c.addressing, bucket, nil, nil, c.allocator)
	if te != .None { return set_fail(c, fail, op, te, 0, "", "", 0) }
	defer target_destroy(&t, c.allocator)
	g := Gate{op = op, max_memory = ERROR_BODY_CAP}
	s := Request_Spec{op = op, method = method, target = t, digest = EMPTY_SHA256_HEX, gate = &g, replayable = true}
	info: Run_Info
	r, e := run(c, &s, fail, &info)
	if e != .None { return e }
	http.response_destroy(&r)
	return .None
}

// create_bucket makes a bucket. It needs the capability Admin and sends no location.
//
// A 409 is Http_Error, also when the bucket is already ours: Failure.code is then
// BucketAlreadyOwnedByYou, and Failure.effect tells the two cases apart. Unknown means that an
// earlier attempt of this call may have made it, None that this call did not.
create_bucket :: proc(c: ^Client, bucket: string, fail: ^Failure = nil) -> Error {
	return change_bucket(c, .Create_Bucket, .PUT, bucket, fail)
}

// delete_bucket removes an empty bucket. It needs the capability Admin. A bucket with objects is
// Http_Error with the code BucketNotEmpty. Not_Found_Bucket with the effect Unknown means that an
// earlier attempt of this call may have removed it.
delete_bucket :: proc(c: ^Client, bucket: string, fail: ^Failure = nil) -> Error {
	return change_bucket(c, .Delete_Bucket, .DELETE, bucket, fail)
}

// list_buckets returns every bucket of the account, with names and dates as the server sent them:
// do not show them as trusted. It needs the capability List. A list that the server calls
// incomplete is Page_Budget and is not returned. Release the result with
// s3xml.destroy_list_buckets and the client's allocator.
list_buckets :: proc(c: ^Client, fail: ^Failure = nil) -> (list: s3xml.List_Buckets_Result, err: Error) {
	OP :: Operation.List_Buckets
	if e := authorize(c, OP, fail); e != .None { return {}, e }
	t, te := build_service_target(c.parts, c.allocator)
	if te != .None { return {}, set_fail(c, fail, OP, te, 0, "", "", 0) }
	defer target_destroy(&t, c.allocator)
	g := Gate{op = OP, max_memory = c.max_resp}
	s := Request_Spec{op = OP, method = .GET, target = t, digest = EMPTY_SHA256_HEX, gate = &g, replayable = true}
	info: Run_Info
	r, e := run(c, &s, fail, &info)
	if e != .None { return {}, e }
	defer http.response_destroy(&r)

	read, out := s3xml.parse_list_buckets(u16(r.head.status), string(r.body), c.allocator)
	a := body_answer(&out, c.allocator)
	if a.said == .Done && !read.more { return read, .None }
	if a.said == .Done {
		s3xml.destroy_list_buckets(&read, c.allocator)
		a.err = .Page_Budget
	}
	rid := header_request_id(&r)
	if rid == "" { rid = string(a.rid[:a.rid_n]) }
	set_fail(c, fail, OP, a.err, r.head.status, string(a.code[:a.code_n]), rid, info.attempts, info.retries)
	return {}, a.err
}
