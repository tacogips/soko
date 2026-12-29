#+test
#+build darwin
package s3

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "../../vendor/odin-http-client/odin/http"

// Create-only uploads against scripted answers. A case gives the answers to the committing
// request, a PUT for a small source or the completing POST for one in parts. The same answers also
// run without `create_only`, where the former errors and effects must stay.

@(private = "file")
CREATED :: `<InitiateMultipartUploadResult><Bucket>example-bucket</Bucket><Key>k</Key><UploadId>id-1</UploadId></InitiateMultipartUploadResult>`
@(private = "file")
COMPLETED :: `<CompleteMultipartUploadResult><Bucket>example-bucket</Bucket><Key>k</Key><ETag>"made"</ETag></CompleteMultipartUploadResult>`
@(private = "file")
BODY :: "abc"

@(private = "file")
doc :: proc($code: string) -> string {
	return "<Error><Code>" + code + "</Code><Message>m</Message></Error>"
}

// steps gives a script for one upload. `route` picks the answer by the kind of the request.
@(private = "file")
FIRST_COMMIT :: 3

@(private = "file")
script_of :: proc(commits: []Step, clean := Step{status = 204}) -> Script {
	steps := make([]Step, FIRST_COMMIT + len(commits), context.temp_allocator)
	tag := make([]http.Field, 1, context.temp_allocator)
	tag[0] = {"ETag", "\"part\""}
	steps[0], steps[1], steps[2] = ok_step(200, nil, CREATED), ok_step(200, tag), clean
	copy(steps[FIRST_COMMIT:], commits)
	return {steps = steps, on_call = route}
}

@(private = "file")
is_commit :: proc(r: Captured) -> bool {
	if r.method == .PUT { return !strings.contains(r.uri, "?") }
	return r.method == .POST && strings.contains(r.uri, "?uploadId=")
}

@(private = "file")
commits_of :: proc(s: ^Script) -> (n: int) {
	for r in s.captured { if is_commit(r) { n += 1 } }
	return n
}

@(private = "file")
deletes_of :: proc(s: ^Script) -> (n: int) {
	for r in s.captured { if r.method == .DELETE { n += 1 } }
	return n
}

@(private = "file")
route :: proc(s: ^Script, _: int) {
	last := s.captured[len(s.captured) - 1]
	switch {
	case is_commit(last):
		s.next = FIRST_COMMIT + commits_of(s) - 1
	case last.method == .POST:
		s.next = 0
	case last.method == .PUT:
		s.next = 1
	case:
		s.next = 2
	}
}

@(private = "file")
Source :: struct {
	left: string,
}

@(private = "file")
source_read :: proc(user: rawptr, dst: []u8) -> (n: int, eof: bool, err: Error) {
	s := (^Source)(user) // lifetime: send owns the source until the upload returns
	n = copy(dst, s.left)
	s.left = s.left[n:]
	return n, s.left == "", .None
}

@(private = "file")
options :: proc(parts, create_only: bool) -> Upload_Options {
	o := default_upload_options()
	o.part_size, o.max_buffer_bytes, o.concurrency = 16, 64, 1
	o.multipart_threshold = 0 if parts else 8
	o.create_only = create_only
	return o
}

@(private = "file")
send :: proc(c: ^Client, o: Upload_Options) -> (Put_Result, Upload_Failure) {
	source := Source{BODY}
	return upload_reader_limits(c, "example-bucket", "k", {&source, source_read}, o, TL)
}

@(private = "file")
expect_condition :: proc(t: ^testing.T, name: string, s: ^Script, create_only: bool) {
	for r, i in s.captured {
		sent := 0
		for f in r.fields {
			if !strings.equal_fold(f.name, "if-none-match") { continue }
			sent += 1
			testing.expectf(t, f.value == "*", "%s: request %d has the condition %q", name, i, f.value)
		}
		signed := strings.contains(field_of(r.fields, "authorization"), ";if-none-match;") ||
			strings.contains(field_of(r.fields, "authorization"), "if-none-match,")
		want := 1 if create_only && is_commit(r) else 0
		testing.expectf(t, sent == want, "%s: request %d (%v) carries %d conditions, want %d", name, i, r.method, sent, want)
		testing.expectf(t, signed == (want == 1), "%s: request %d signs the condition: %v", name, i, signed)
	}
}

@(private = "file")
End :: struct {
	err:      Error,
	refusal:  Upload_Refusal,
	effect:   Upload_Effect,
	status:   int,
	attempts: int,
}

@(private = "file")
Case :: struct {
	name:       string,
	commits:    []Step,
	only_parts: bool, // an error inside a 200 exists only for the completing request
	on, off:    End, // with and without create_only
}

@(private = "file")
expect_end :: proc(t: ^testing.T, name: string, s: ^Script, f: Upload_Failure, want: End, parts: bool) {
	got := End{f.err, f.refusal, f.effect, f.status, f.attempts}
	testing.expectf(t, got == want, "%s: got %v, want %v", name, got, want)
	testing.expectf(t, commits_of(s) == want.attempts, "%s: %d committing requests, want %d", name, commits_of(s), want.attempts)
	testing.expectf(t, f.stage == (Upload_Stage.Complete if parts else .Put), "%s: stage %v", name, f.stage)
	testing.expectf(t, deletes_of(s) == (1 if parts else 0), "%s: %d DELETEs", name, deletes_of(s))
	testing.expectf(t, f.abort == (Upload_Abort.Succeeded if parts else .Unneeded) && !f.cleanup_failed, "%s: abort %v", name, f.abort)
}

@(private = "file")
broken :: proc(phase: http.Phase, status: int) -> Step {
	return {fail = .Truncated, phase = phase, status = status}
}

@(test)
test_create_only_answers :: proc(t: ^testing.T) {
	busy, taken := ok_step(503, nil, doc("SlowDown")), ok_step(412, nil, doc("PreconditionFailed"))
	failed := ok_step(500, nil, doc("InternalError"))
	cases := []Case {
		{"412", {taken}, false,
			{.Precondition_Failed, .Exists, .None, 412, 1}, {.Precondition_Failed, .None, .None, 412, 1}},
		{"412 without a document", {ok_step(412)}, false,
			{.Precondition_Failed, .Exists, .None, 412, 1}, {.Precondition_Failed, .None, .None, 412, 1}},
		{"refused inside a 200", {ok_step(200, nil, doc("PreconditionFailed"))}, true,
			{.Precondition_Failed, .Exists, .None, 200, 1}, {.Http_Error, .None, .None, 200, 1}},
		{"500, then 412", {failed, taken}, false,
			{.Precondition_Failed, .Exists, .Commit_Unknown, 412, 2}, {.Precondition_Failed, .None, .None, 412, 2}},
		{"both inside 200s", {ok_step(200, nil, doc("InternalError")), ok_step(200, nil, doc("PreconditionFailed"))}, true,
			{.Precondition_Failed, .Exists, .Commit_Unknown, 200, 2}, {.Http_Error, .None, .None, 200, 2}},
		{"503 twice", {busy, busy}, false,
			{.Unavailable, .None, .Commit_Unknown, 503, 2}, {.Unavailable, .None, .None, 503, 2}},
		{"503, then 404", {busy, ok_step(404, nil, doc("NoSuchUpload"))}, false,
			{.Not_Found_Object, .None, .Commit_Unknown, 404, 2}, {.Not_Found_Object, .None, .None, 404, 2}},
		{"501 NotImplemented", {ok_step(501, nil, doc("NotImplemented"))}, false,
			{.Unsupported, .Unsupported, .None, 501, 1}, {.Unavailable, .None, .None, 501, 2}},
		{"NotImplemented inside a 200", {ok_step(200, nil, doc("NotImplemented"))}, true,
			{.Unsupported, .Unsupported, .None, 200, 1}, {.Http_Error, .None, .None, 200, 1}},
		{"501 without a document", {ok_step(501)}, false,
			{.Unavailable, .None, .Commit_Unknown, 501, 1}, {.Unavailable, .None, .Commit_Unknown, 501, 1}},
		{"409 conflict", {ok_step(409, nil, doc("ConditionalRequestConflict"))}, false,
			{.Http_Error, .Conflict, .None, 409, 1}, {.Http_Error, .None, .None, 409, 1}},
		{"503, then 409 conflict", {busy, ok_step(409, nil, doc("ConditionalRequestConflict"))}, false,
			{.Http_Error, .Conflict, .Commit_Unknown, 409, 2}, {.Http_Error, .None, .None, 409, 2}},
		{"409 with another code", {ok_step(409, nil, doc("OperationAborted"))}, false,
			{.Http_Error, .None, .None, 409, 1}, {.Http_Error, .None, .None, 409, 1}},
		{"403", {ok_step(403, nil, doc("AccessDenied"))}, false,
			{.Access_Denied, .None, .None, 403, 1}, {.Access_Denied, .None, .None, 403, 1}},
		{"412 with its body cut", {broken(.Body, 412)}, false,
			{.Unavailable, .None, .Commit_Unknown, 412, 1}, {.Unavailable, .None, .Commit_Unknown, 412, 1}},
		{"reply lost", {broken(.Head, 0)}, false,
			{.Unavailable, .None, .Commit_Unknown, 0, 1}, {.Unavailable, .None, .Commit_Unknown, 0, 1}},
	}
	cfg := test_config()
	cfg.retries = 1
	for cs in cases {
		for parts in ([?]bool{true, false}) {
			if cs.only_parts && !parts { continue }
			for create_only in ([?]bool{false, true}) {
				name := fmt.tprintf("%s, parts %v, create_only %v", cs.name, parts, create_only)
				s := script_of(cs.commits)
				c := new_client(t, &s, cfg)
				defer client_destroy(&c)
				r, f := send(&c, options(parts, create_only))
				defer put_result_destroy(&r, c.allocator)
				expect_end(t, name, &s, f, cs.on if create_only else cs.off, parts)
				expect_condition(t, name, &s, create_only)
			}
		}
	}
}

@(test)
test_create_only_success :: proc(t: ^testing.T) {
	cfg := test_config()
	cfg.retries = 1
	for parts in ([?]bool{true, false}) {
		for create_only in ([?]bool{false, true}) {
			name := fmt.tprintf("parts %v, create_only %v", parts, create_only)
			// The repeat carries the condition too.
			s := script_of({ok_step(503, nil, doc("SlowDown")), ok_step(200, {{"ETag", "\"made\""}}, COMPLETED if parts else "")})
			c := new_client(t, &s, cfg)
			defer client_destroy(&c)
			r, f := send(&c, options(parts, create_only))
			defer put_result_destroy(&r, c.allocator)
			testing.expectf(t, f == {}, "%s: %v", name, f)
			testing.expectf(t, r.size == len(BODY) && r.etag == "made", "%s: %v", name, r)
			testing.expectf(t, commits_of(&s) == 2 && deletes_of(&s) == 0, "%s: requests", name)
			expect_condition(t, name, &s, create_only)
		}
	}
}

// The first request made the object, so the abort finds no upload.
@(test)
test_create_only_refused_by_our_own_object :: proc(t: ^testing.T) {
	cfg := test_config()
	cfg.retries = 1
	s := script_of({ok_step(500, nil, doc("InternalError")), ok_step(412)}, ok_step(404, nil, doc("NoSuchUpload")))
	c := new_client(t, &s, cfg)
	defer client_destroy(&c)
	_, f := send(&c, options(true, true))
	testing.expect_value(t, f.refusal, Upload_Refusal.Exists)
	testing.expect_value(t, f.effect, Upload_Effect.Commit_Unknown)
	testing.expect_value(t, f.abort, Upload_Abort.Failed)
	testing.expect(t, f.cleanup_failed)
	testing.expect_value(t, f.abort_status, 404)
	testing.expect_value(t, deletes_of(&s), 1)
}

@(private = "file")
cancel_after_sleep :: proc(user: rawptr) -> bool {
	return len((^Script)(user).sleeps) > 0 // lifetime: the test owns the script
}

@(test)
test_create_only_cancelled_before_a_repeat :: proc(t: ^testing.T) {
	cfg := test_config()
	cfg.retries = 1
	for parts in ([?]bool{true, false}) {
		for create_only in ([?]bool{false, true}) {
			s := script_of({ok_step(503, nil, doc("SlowDown"))})
			c := new_client(t, &s, cfg)
			defer client_destroy(&c)
			o := options(parts, create_only)
			o.cancel, o.cancel_user = cancel_after_sleep, &s
			_, f := send(&c, o)
			testing.expect(t, f.cancelled)
			testing.expect_value(t, f.err, Error.Invalid_Input)
			testing.expect_value(t, f.refusal, Upload_Refusal.None)
			testing.expect_value(t, f.effect, Upload_Effect.Commit_Unknown if create_only else .None)
			testing.expect_value(t, commits_of(&s), 1)
			testing.expect_value(t, deletes_of(&s), 1 if parts else 0)
		}
	}
}

@(test)
test_create_only_clock_fails_before_a_repeat :: proc(t: ^testing.T) {
	cfg := test_config()
	cfg.retries = 1
	for parts in ([?]bool{true, false}) {
		for create_only in ([?]bool{false, true}) {
			s := script_of({ok_step(503, nil, doc("SlowDown"))})
			s.clock_fail_at = 4 if parts else 2 // Create, the part and the first POST read it before
			c := new_client(t, &s, cfg)
			defer client_destroy(&c)
			_, f := send(&c, options(parts, create_only))
			testing.expect_value(t, f.err, Error.Clock)
			testing.expect_value(t, f.effect, Upload_Effect.Commit_Unknown if create_only else .None)
			testing.expect_value(t, commits_of(&s), 1)
			testing.expect_value(t, deletes_of(&s), 1 if parts else 0)
		}
	}
}

// Every allocation of a refused upload fails once. The tracking allocator of the test runner finds
// what is not released.
@(test)
test_create_only_allocation_sweep :: proc(t: ^testing.T) {
	cfg := test_config()
	cfg.retries = 1
	for parts in ([?]bool{true, false}) {
		refused := false
		for k in 1 ..= 2000 {
			s := script_of({ok_step(412, nil, doc("PreconditionFailed"))})
			fault := Fault{fail_at = k, inner = context.allocator}
			hooks := Hooks{user = &s, clock = script_clock, sleep = script_sleep, transport = sweep_transport}
			c: Client
			if client_init(&c, cfg, hooks, fault_allocator(&fault)) != .None { continue }
			r, f := send(&c, options(parts, true))
			testing.expect(t, f.err != .None && r == {})
			// Without an allocation for the request, or for its answer, nothing may be claimed.
			testing.expectf(t, f.refusal != .Exists || f.err == .Precondition_Failed, "allocation %d: %v", k, f)
			testing.expectf(t, f.effect != .Committed, "allocation %d: %v", k, f)
			client_destroy(&c)
			free_all(context.temp_allocator)
			if fault.count < k {
				testing.expect_value(t, f.refusal, Upload_Refusal.Exists)
				refused = true
				break
			}
		}
		testing.expectf(t, refused, "parts %v: the sweep did not end", parts)
	}
}

// The script does not check its own allocations, so it gets the allocator below the fault. An
// answer that would need one that failed is not simulated: the client frees with the same allocator.
@(private = "file")
sweep_transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	return script_transport(user, req, (^Fault)(allocator.data).inner)
}

// The table is written on its own: what each code means, and that 412 alone means "exists".
@(test)
test_refusal_table :: proc(t: ^testing.T) {
	rows := [?]struct {
		code:         string,
		other, at412: Upload_Refusal,
	} {
		{"", .None, .Exists},
		{"PreconditionFailed", .Exists, .Exists},
		{"ConditionalRequestConflict", .Conflict, .Exists},
		{"NotImplemented", .Unsupported, .Exists},
		{"UnknownError", .None, .Exists},
		{"InternalError", .None, .Exists},
		{"preconditionfailed", .None, .Exists},
		{"PreconditionFailed ", .None, .Exists},
		{"OperationAborted", .None, .Exists},
	}
	for row in rows {
		for status in 0 ..= 999 {
			want := row.at412 if status == 412 else row.other
			got := refusal_of(status, row.code)
			if got != want { testing.expectf(t, false, "%d %q: got %v, want %v", status, row.code, got, want) }
		}
	}
}
