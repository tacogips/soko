#+test
package s3

import "core:mem"
import "core:strings"
import "core:testing"
import "../../vendor/odin-http-client/odin/http"

@(private)
COPIED_BODY :: `<CopyObjectResult><LastModified>2026-01-01T00:00:00.000Z</LastModified><ETag>&quot;tag-of-the-copy&quot;</ETag></CopyObjectResult>`

@(private)
embedded_error :: proc($code: string) -> string {
	return "<Error><Code>" + code + "</Code></Error>"
}

@(private)
lost_step :: proc(e: http.Error, phase: http.Phase, status := 0) -> Step {
	return Step{fail = e, phase = phase, status = status}
}

// Replies is a transport that answers in order and reports its own allocation failures, which
// Script does not. The last answer is repeated.
@(private)
Replies :: struct {
	steps: []Step,
	sent:  int,
}

@(private)
replies_transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	s := (^Replies)(user)
	step := s.steps[min(s.sent, len(s.steps) - 1)]
	s.sent += 1
	if step.fail != .None { return {}, {err = step.fail, phase = step.phase.? or_else .Head, status = step.status} }
	raw, e1 := make([]u8, 1, allocator)
	if e1 != nil { return {}, {err = .Allocation, phase = .Head, status = step.status} }
	body, e2 := make([]u8, len(step.body), allocator)
	if e2 != nil {
		delete(raw, allocator)
		return {}, {err = .Allocation, phase = .Body, status = step.status}
	}
	copy(body, step.body)
	return {head = {status = step.status, raw = raw}, body = body, count = u64(len(body)), allocator = allocator}, {}
}

@(private)
replies_client :: proc(t: ^testing.T, s: ^Replies, retries: int) -> Client {
	c: Client
	cfg := test_config()
	cfg.retries = retries
	hooks := Hooks{user = s, clock = proc(_: rawptr) -> (i64, bool) { return 1767225600, true }, sleep = proc(_: rawptr, _: u64) {}, transport = replies_transport}
	testing.expect_value(t, client_init(&c, cfg, hooks, context.allocator), Error.None)
	return c
}

@(private)
signed_names :: proc(r: Captured) -> string {
	auth := field_of(r.fields, "authorization")
	at := strings.index(auth, "SignedHeaders=")
	if at < 0 { return "" }
	rest := auth[at + len("SignedHeaders="):]
	return rest[:max(strings.index_byte(rest, ','), 0)]
}

@(test)
test_copy_request :: proc(t: ^testing.T) {
	Case :: struct {
		endpoint:   string,
		addressing: Addressing,
		uri:        string,
	}
	for cs in ([]Case {
		{"http://127.0.0.1:9", .Path_Style, "http://127.0.0.1:9/dst-bucket/to%20here"},
		{"https://s3.example.com", .Virtual_Host, "https://dst-bucket.s3.example.com/to%20here"},
	}) {
		cfg := test_config()
		cfg.endpoint = cs.endpoint
		cfg.addressing = cs.addressing
		s := Script{steps = []Step{ok_step(200, nil, COPIED_BODY)}}
		c := new_client(t, &s, cfg)
		defer client_destroy(&c)
		r, e := copy_object(&c, "src-bucket", "a b/猫?versionId=1", "dst-bucket", "to here", {source_if_match = `"abc"`})
		defer copy_result_destroy(&r, c.allocator)
		testing.expect_value(t, e, Error.None)
		testing.expect(t, r.has_etag && !r.weak)
		testing.expect_value(t, r.etag, "tag-of-the-copy")
		testing.expect_value(t, r.last_modified, "2026-01-01T00:00:00.000Z")
		if !testing.expect_value(t, len(s.captured), 1) { continue }
		sent := s.captured[0]
		testing.expect_value(t, sent.method, http.Method.PUT)
		testing.expect_value(t, sent.uri, cs.uri)
		testing.expect_value(t, len(sent.body), 0)
		testing.expect_value(t, field_of(sent.fields, "x-amz-copy-source"), "/src-bucket/a%20b/%E7%8C%AB%3FversionId%3D1")
		testing.expect_value(t, field_of(sent.fields, "x-amz-copy-source-if-match"), `"abc"`)
		names := signed_names(sent)
		testing.expectf(t, strings.contains(names, "x-amz-copy-source;x-amz-copy-source-if-match"), "signed only %s", names)
	}
}

@(test)
test_copy_tag_of_the_answer :: proc(t: ^testing.T) {
	Case :: struct {
		sent:      string,
		has, weak: bool,
		tag:       string,
	}
	for cs in ([]Case{{"W/&quot;a&quot;", true, true, "a"}, {"&quot;a&quot;", true, false, "a"}, {"unquoted", false, false, ""}, {"", false, false, ""}}) {
		body := strings.concatenate({"<CopyObjectResult><LastModified>x</LastModified><ETag>", cs.sent, "</ETag></CopyObjectResult>"}, context.temp_allocator)
		s := Replies{steps = []Step{ok_step(200, nil, body)}}
		c := replies_client(t, &s, 0)
		defer client_destroy(&c)
		r, e := copy_object(&c, "src-bucket", "k", "dst-bucket", "k")
		defer copy_result_destroy(&r, c.allocator)
		testing.expectf(t, e == .None && r.has_etag == cs.has && r.weak == cs.weak && r.etag == cs.tag, "%q: %v %v", cs.sent, e, r)
	}
}

@(test)
test_required_capabilities :: proc(t: ^testing.T) {
	for op in Operation {
		want := Capabilities{.Read, .Write} if op == .Copy_Object else Capabilities{capability_for(op)}
		testing.expect_value(t, required_capabilities(op), want)
	}
	for bits in 0 ..< 32 {
		caps: Capabilities
		for cap in Capability { if bits & (1 << uint(cap)) != 0 { caps += {cap} } }
		for batch_call in ([]bool{false, true}) {
			cfg := test_config()
			cfg.capabilities = caps
			body := "<DeleteResult><Deleted><Key>k</Key></Deleted></DeleteResult>" if batch_call else COPIED_BODY
			s := Script{steps = []Step{ok_step(200, nil, body)}}
			c := new_client(t, &s, cfg)
			defer client_destroy(&c)
			f: Failure
			defer failure_destroy(&f)
			allowed := .Delete in caps if batch_call else (.Read in caps && .Write in caps)
			e := call_either(&c, batch_call, &f)
			testing.expectf(t, e == (.None if allowed else .Policy_Denied), "%v batch %v: %v", caps, batch_call, e)
			testing.expectf(t, len(s.captured) == (1 if allowed else 0), "%v batch %v: %d requests", caps, batch_call, len(s.captured))
			testing.expect(t, allowed || (f.err == .Policy_Denied && f.effect == .None))
		}
	}
}

// call_either makes a copy or a batch for one key and drops the result.
@(private)
call_either :: proc(c: ^Client, batch_call: bool, f: ^Failure) -> Error {
	if batch_call {
		r, e := delete_objects(c, "example-bucket", {"k"}, f)
		delete_report_destroy(&r, c.allocator)
		return e
	}
	r, e := copy_object(c, "src-bucket", "k", "dst-bucket", "k", {}, f)
	copy_result_destroy(&r, c.allocator)
	return e
}

@(test)
test_right_taken_away_before_a_repeat :: proc(t: ^testing.T) {
	Case :: struct {
		batch_call: bool,
		phase:      http.Phase,
		effect:     Write_Effect,
		take:       proc(s: ^Script, n: int),
	}
	for cs in ([]Case {
		{false, .Head, .Unknown, proc(s: ^Script, n: int) { s.client.caps -= {.Read} }},
		{false, .Head, .Unknown, proc(s: ^Script, n: int) { s.client.caps -= {.Write} }},
		{false, .Dial, .None, proc(s: ^Script, n: int) { s.client.caps -= {.Read} }},
		{true, .Head, .Unknown, proc(s: ^Script, n: int) { s.client.caps -= {.Delete} }},
	}) {
		s := Script{steps = []Step{lost_step(.Truncated, cs.phase), ok_step(200, nil, COPIED_BODY)}, on_call = cs.take}
		c := new_client(t, &s, test_config())
		defer client_destroy(&c)
		s.client = &c
		f: Failure
		defer failure_destroy(&f)
		testing.expect_value(t, call_either(&c, cs.batch_call, &f), Error.Policy_Denied)
		testing.expect_value(t, len(s.captured), 1)
		testing.expect_value(t, f.effect, cs.effect)
	}
}

@(test)
test_copy_refuses_bad_input :: proc(t: ^testing.T) {
	Case :: struct {
		src_bucket, src_key, dst_bucket, dst_key: string,
		tag:  Maybe(string),
		want: Error,
	}
	for cs in ([]Case {
		{"src-bucket", "k", "dst-bucket", "k", "*", .Invalid_Header},
		{"src-bucket", "k", "dst-bucket", "k", `W/"a"`, .Invalid_Header},
		{"src-bucket", "k", "dst-bucket", "k", "a", .Invalid_Header},
		{"src-bucket", "k", "dst-bucket", "k", "", .Invalid_Header},
		{"src-bucket", "k", "dst-bucket", "k", "\"a\r\nx: y\"", .Invalid_Header},
		{"src-bucket", "", "dst-bucket", "k", nil, .Invalid_Key},
		{"src-bucket", "\x00", "dst-bucket", "k", nil, .Invalid_Key},
		{"src-bucket", "k", "dst-bucket", "", nil, .Invalid_Key},
		{"a/b", "k", "dst-bucket", "k", nil, .Invalid_Bucket},
		{"src-bucket", "k", "B", "k", nil, .Invalid_Bucket},
	}) {
		s := Script{steps = []Step{ok_step(200, nil, COPIED_BODY)}}
		c := new_client(t, &s, test_config())
		defer client_destroy(&c)
		f := Failure{effect = .Committed}
		defer failure_destroy(&f)
		_, e := copy_object(&c, cs.src_bucket, cs.src_key, cs.dst_bucket, cs.dst_key, {source_if_match = cs.tag}, &f)
		testing.expectf(t, e == cs.want && f.err == e, "%v: got %v", cs, e)
		testing.expectf(t, len(s.captured) == 0 && f.attempts == 0 && f.effect == .None, "%v: something was sent", cs)
	}
}

// Every way in which a 200 is not a success, for both operations that read its body.
@(test)
test_a_200_is_not_enough :: proc(t: ^testing.T) {
	Case :: struct {
		name:     string,
		steps:    []Step,
		want:     Error,
		requests: int,
		effect:   Write_Effect,
		code:     string,
		status:   int,
	}
	big := strings.repeat("x", 4097, context.temp_allocator)
	done := ok_step(200)
	done.body = "done" // replaced by the right document of the operation
	cut := lost_step(.Truncated, .Body, 200)
	inside := ok_step(200, nil, embedded_error("AccessDenied"))
	late := ok_step(200, nil, embedded_error("InternalError"))
	cases := []Case {
		{"error inside", {inside}, .Access_Denied, 1, .None, "AccessDenied", 200},
		{"temporary error twice", {late}, .Unavailable, 2, .Unknown, "InternalError", 200},
		{"temporary error, then done", {late, done}, .None, 2, .None, "", 0},
		{"temporary error, then error inside", {late, inside}, .Access_Denied, 2, .Unknown, "AccessDenied", 200},
		{"missing source", {ok_step(200, nil, embedded_error("NoSuchKey"))}, .Not_Found_Object, 1, .None, "NoSuchKey", 200},
		{"missing bucket", {ok_step(200, nil, embedded_error("NoSuchBucket"))}, .Not_Found_Bucket, 1, .None, "NoSuchBucket", 200},
		{"condition inside", {ok_step(200, nil, embedded_error("PreconditionFailed"))}, .Precondition_Failed, 1, .None, "PreconditionFailed", 200},
		{"other code", {ok_step(200, nil, embedded_error("Odd"))}, .Http_Error, 1, .None, "Odd", 200},
		{"unsafe code", {ok_step(200, nil, embedded_error("a b"))}, .Http_Error, 1, .None, "", 200},
		{"empty", {ok_step(200)}, .Invalid_Response, 1, .Unknown, "", 200},
		{"other document", {ok_step(200, nil, "<Other/>")}, .Invalid_Response, 1, .Unknown, "", 200},
		{"half a document", {ok_step(200, nil, "<CopyObjectResult><ETag>")}, .Invalid_Response, 1, .Unknown, "", 200},
		{"cut", {cut}, .Unavailable, 2, .Unknown, "", 200},
		{"cut, then error inside", {cut, inside}, .Access_Denied, 2, .Unknown, "AccessDenied", 200},
		{"above the limit", {ok_step(200, nil, big)}, .Limit, 1, .Unknown, "", 200},
		{"204", {ok_step(204)}, .Invalid_Response, 1, .Unknown, "", 204},
		{"202 with the document", {Step{status = 202, body = "done"}}, .Invalid_Response, 1, .Unknown, "", 202},
		{"412", {ok_step(412)}, .Precondition_Failed, 1, .None, "PreconditionFailed", 412},
		{"404 with NoSuchBucket", {ok_step(404, nil, embedded_error("NoSuchBucket"))}, .Not_Found_Bucket, 1, .None, "NoSuchBucket", 404},
		{"503", {ok_step(503)}, .Unavailable, 2, .Unknown, "UnknownError", 503},
		{"nobody listens", {lost_step(.Connect, .Dial)}, .Unavailable, 2, .None, "", 0},
		{"lost, then 403", {lost_step(.Truncated, .Head), ok_step(403)}, .Access_Denied, 2, .Unknown, "AccessDenied", 403},
	}
	for cs in cases {
		for batch_call in ([]bool{false, true}) {
			steps := make([]Step, len(cs.steps), context.temp_allocator)
			for step, i in cs.steps {
				steps[i] = step
				if step.body == "done" { steps[i].body = "<DeleteResult><Deleted><Key>k</Key></Deleted></DeleteResult>" if batch_call else COPIED_BODY }
			}
			cfg := test_config()
			cfg.retries = 1
			cfg.max_response_bytes = 4096
			s := Script{steps = steps}
			c := new_client(t, &s, cfg)
			defer client_destroy(&c)
			f: Failure
			defer failure_destroy(&f)
			e := call_either(&c, batch_call, &f)
			testing.expectf(t, e == cs.want, "%s, batch %v: got %v, want %v", cs.name, batch_call, e, cs.want)
			testing.expectf(t, len(s.captured) == cs.requests, "%s, batch %v: %d requests", cs.name, batch_call, len(s.captured))
			testing.expectf(t, f.err == cs.want && f.effect == cs.effect && f.code == cs.code && f.status == cs.status, "%s, batch %v: %v", cs.name, batch_call, f)
			testing.expectf(t, e == .None || f.attempts == cs.requests, "%s, batch %v: %d attempts", cs.name, batch_call, f.attempts)
		}
	}
	// A 404 without a document is about the object of a copy, and about the bucket of a batch.
	for batch_call in ([]bool{false, true}) {
		for body in ([]string{"", embedded_error("NoSuchKey")}) {
			s := Script{steps = []Step{ok_step(404, nil, body)}}
			c := new_client(t, &s, test_config())
			defer client_destroy(&c)
			f: Failure
			defer failure_destroy(&f)
			testing.expect_value(t, call_either(&c, batch_call, &f), Error.Not_Found_Bucket if batch_call else .Not_Found_Object)
			testing.expect_value(t, f.effect, Write_Effect.None)
		}
	}
}

@(test)
test_request_id_of_an_error_inside :: proc(t: ^testing.T) {
	body := "<Error><Code>AccessDenied</Code><RequestId>from-body</RequestId></Error>"
	header := []http.Field{{"X-Amz-Request-Id", " from-header "}}
	for batch_call in ([]bool{false, true}) {
		for fields in ([][]http.Field{header, nil}) {
			s := Script{steps = []Step{ok_step(200, fields, body)}}
			c := new_client(t, &s, test_config())
			defer client_destroy(&c)
			f: Failure
			defer failure_destroy(&f)
			call_either(&c, batch_call, &f)
			testing.expect_value(t, f.request_id, "from-header" if fields != nil else "from-body")
		}
	}
}

// sweep fails each allocation of the call in turn. Every result is Allocation, nothing leaks (the
// test runner counts), and the effect is never None once a request was sent.
@(private)
sweep :: proc(t: ^testing.T, name: string, steps: []Step, batch_call: bool) {
	kept_unread := 0 // the write was accepted, but its result could not be kept
	for k in 1 ..= 400 {
		s := Replies{steps = steps}
		c := replies_client(t, &s, 1)
		defer client_destroy(&c)
		fault := Fault{fail_at = k, inner = c.allocator}
		plain := c.allocator
		c.allocator = fault_allocator(&fault)
		f: Failure
		e: Error
		if batch_call {
			r: Delete_Report
			r, e = delete_objects(&c, "example-bucket", {"a", "b", "c"}, &f)
			testing.expectf(t, e == .None || r.keys == nil, "%s: a report with fault %d", name, k)
			delete_report_destroy(&r, c.allocator)
		} else {
			r: Copy_Result
			r, e = copy_object(&c, "src-bucket", "k", "dst-bucket", "k", {}, &f)
			copy_result_destroy(&r, c.allocator)
		}
		effect := f.effect
		failure_destroy(&f)
		c.allocator = plain
		if fault.count < k { // the call needs fewer allocations
			testing.expectf(t, e == .None && k > 20 && s.sent == len(steps), "%s: %v after %d allocations", name, e, k)
			testing.expectf(t, batch_call || kept_unread > 0, "%s: no fault after the answer", name)
			return
		}
		testing.expectf(t, e == .Allocation, "%s: fault %d gave %v", name, k, e)
		testing.expectf(t, (effect == .None) == (s.sent == 0), "%s: fault %d after %d requests gave %v", name, k, s.sent, effect)
		if effect == .Committed { kept_unread += 1 }
	}
	testing.expectf(t, false, "%s: the sweep did not end", name)
}

@(test)
test_copy_allocation_sweep :: proc(t: ^testing.T) {
	late := ok_step(200, nil, embedded_error("InternalError"))
	sweep(t, "copy", {ok_step(200, nil, COPIED_BODY)}, false)
	sweep(t, "copy with a repeat", {late, ok_step(200, nil, COPIED_BODY)}, false)
}
