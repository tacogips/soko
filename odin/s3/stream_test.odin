#+test
package s3

import "core:mem"
import "core:testing"
import "../../vendor/odin-http-client/odin/http"

@(private = "file")
OBJECT :: "0123456789"
@(private = "file")
MODIFIED :: "Thu, 01 Jan 2026 00:00:00 GMT"

@(private = "file")
Rule :: enum {
	Follows, // does what the client decides, as the HTTP client does
	Too_Many, // one byte more than was decided, then success
	Too_Many_Then_More, // the same, and after the refusal a byte that would fit
	Success_After_8,
	Deaf, // goes on after Stop, then success
	Deaf_Then_Cut, // goes on after Stop, then says that the connection broke
	Second_Head, // asks again after the first piece
	Never_Asks, // calls no decision, then success
	Forgets_To_Ask, // sends pieces into the decision of the attempt before
	Empty_Piece, // an empty slice before the first piece
	Wrong_Count, // counts one byte too many
	Other_Status, // the response has another status than the head
}

@(private = "file")
Answer :: struct {
	status: int,
	fields: []http.Field,
	body:   string,
	fail:   http.Error, // status 0: before a head. Else after `cut` bytes of the body
	cut:    int,
	rule:   Rule,
}

// Wire is a transport that streams. Its answers go out in pieces of 4 bytes.
@(private = "file")
Wire :: struct {
	answers: []Answer,
	sent:    int,
	sleeps:  [8]u64,
	slept:   int,
	kept:    http.Stream_Proc, // of the last decision
}

@(private = "file")
wire_sleep :: proc(user: rawptr, ms: u64) {
	w := (^Wire)(user) // lifetime: owned by the test during the call
	w.sleeps[w.slept] = ms
	w.slept += 1
}

@(private = "file")
wire_clock :: proc(_: rawptr) -> (i64, bool) { return 1767225600, true }

@(private = "file")
wire_transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	context.allocator = mem.nil_allocator() // not the caller's, as in the HTTP client
	w := (^Wire)(user) // lifetime: owned by the test during the call
	a := w.answers[min(w.sent, len(w.answers) - 1)]
	w.sent += 1
	if a.status == 0 { return {}, {err = a.fail, phase = .Dial} }

	fields, fe := make([]http.Field, len(a.fields), allocator)
	if fe != nil { return {}, {err = .Allocation, phase = .Head} }
	copy(fields, a.fields)
	head := http.Head{status = a.status, fields = fields}
	done := false
	defer if !done { http.head_destroy(&head, allocator) }
	body := transmute([]u8)a.body

	decision: http.Decision
	#partial switch a.rule {
	case .Never_Asks:
		decision = {action = .Stream, limit = max(u64)}
	case .Forgets_To_Ask:
		decision = {action = .Stream, limit = max(u64), stream = w.kept}
	case:
		decision = req.decide(req.user, &head)
	}
	if decision.action == .Reject { return {}, {err = .Head_Rejected, phase = .Head, status = a.status} }
	cap := decision.limit
	if a.status >= 200 && a.status < 300 { cap = min(cap, req.limits.max_response) }

	if decision.action == .Memory {
		if u64(len(body)) > cap { return {}, {err = .Limit, phase = .Body, status = a.status} }
		if a.fail != .None { return {}, {err = a.fail, phase = .Body, status = a.status} }
		kept, ke := make([]u8, len(body), allocator)
		if ke != nil { return {}, {err = .Allocation, phase = .Body, status = a.status} }
		copy(kept, body)
		done = true
		return {head = head, body = kept, count = u64(len(body)), allocator = allocator}, {}
	}

	w.kept = decision.stream
	want, stated := decision.expected.?
	if stated && want > cap { return {}, {err = .Limit, phase = .Head, status = a.status} }
	if stated && a.rule == .Follows && a.fail == .None && want != u64(len(body)) {
		return {}, {err = .Length_Mismatch, phase = .Head, status = a.status}
	}
	if a.fail != .None { body = body[:a.cut] }
	if a.rule == .Success_After_8 { body = body[:8] }
	if a.rule == .Empty_Piece && decision.stream(req.user, nil) != .Continue { return {}, {err = .Cancelled, phase = .Body, status = a.status} }
	count := u64(0)
	if a.rule != .Never_Asks {
		for at := 0; at < len(body); {
			piece := body[at:min(at + 4, len(body))]
			// The HTTP client stops before the piece that passes the cap.
			if a.rule == .Follows && count + u64(len(piece)) > cap { return {}, {err = .Limit, phase = .Body, status = a.status} }
			act := decision.stream(req.user, piece)
			count += u64(len(piece))
			at += len(piece)
			if act != .Continue && a.rule != .Deaf && a.rule != .Deaf_Then_Cut {
				return {}, {err = .Cancelled, phase = .Body, status = a.status}
			}
			if a.rule == .Second_Head && at == 4 && req.decide(req.user, &head).action == .Reject {
				return {}, {err = .Head_Rejected, phase = .Head, status = a.status}
			}
		}
	}
	if a.rule == .Too_Many || a.rule == .Too_Many_Then_More {
		more := [2]u8{'x', 'y'}
		decision.stream(req.user, more[:])
		if a.rule == .Too_Many_Then_More { decision.stream(req.user, more[:1]) }
	}
	if a.fail != .None { return {}, {err = a.fail, phase = .Body, status = a.status, committed = count} }
	if a.rule == .Deaf_Then_Cut { return {}, {err = .Truncated, phase = .Body, status = a.status} }
	if a.rule == .Wrong_Count { count += 1 }
	if a.rule == .Other_Status { head.status = 206 }
	done = true
	return {head = head, count = count, allocator = allocator}, {}
}

// Heard is a caller. It copies what it needs, because the head and the data end with the call.
@(private = "file")
Heard :: struct {
	opens, chunks:  int,
	etag, type:     [16]u8,
	etag_n, type_n: int,
	first:          u64,
	length, total:  Maybe(u64),
	meta:           Object_Meta, // its strings are not used
	body:           [64]u8,
	n:              int,
	empty, late:    bool, // an empty slice; a chunk before open
	allocator:      mem.Allocator, // of the caller
	stranger:       bool, // a hook saw another one
	open_says:      Stream_Action,
	stop_at:        int, // this chunk, counted from one
	stop_with:      Stream_Action,
}

@(private = "file")
hear_open :: proc(user: rawptr, head: ^Stream_Head) -> Stream_Action {
	h := (^Heard)(user) // lifetime: owned by the test during the call
	h.opens += 1
	h.stranger ||= context.allocator != h.allocator
	h.etag_n = copy(h.etag[:], head.meta.etag)
	h.type_n = copy(h.type[:], head.meta.content_type)
	h.first, h.length, h.total = head.first, head.length, head.total
	h.meta = head.meta
	return h.open_says
}

@(private = "file")
hear_chunk :: proc(user: rawptr, data: []u8) -> Stream_Action {
	h := (^Heard)(user) // lifetime: owned by the test during the call
	h.chunks += 1
	h.stranger ||= context.allocator != h.allocator
	h.late ||= h.opens == 0
	h.empty ||= len(data) == 0
	h.n += copy(h.body[h.n:], data)
	return h.stop_with if h.chunks == h.stop_at else .Continue
}

@(private = "file")
hooks_of :: proc(h: ^Heard) -> Stream_Hooks {
	return {user = h, open = hear_open, chunk = hear_chunk}
}

@(private = "file")
wire_client :: proc(t: ^testing.T, w: ^Wire, cfg: Config) -> Client {
	c: Client
	e := client_init(&c, cfg, {user = w, clock = wire_clock, sleep = wire_sleep, transport = wire_transport}, context.allocator)
	testing.expect_value(t, e, Error.None)
	return c
}

@(private = "file")
two_retries :: proc() -> Config {
	cfg := test_config()
	cfg.retries = 2
	return cfg
}

@(private = "file")
WHOLE := [?]http.Field{{"Content-Length", "10"}, {"ETag", "\"v1\""}, {"Content-Type", "text/plain"}, {"Last-Modified", MODIFIED}}

@(private = "file")
Case :: struct {
	name:              string,
	answers:           []Answer,
	opts:              Stream_Options,
	caller:            Heard, // what it says
	want:              Error,
	status:            int, // of the failure
	attempts:          int,
	cancelled:         bool,
	opens, chunks:     int,
	body:              string, // what the caller got
}

@(private = "file")
run_case :: proc(t: ^testing.T, cs: Case) -> Heard {
	w := Wire{answers = cs.answers}
	c := wire_client(t, &w, two_retries())
	defer client_destroy(&c)
	h := cs.caller
	h.allocator = context.allocator
	f: Failure
	defer failure_destroy(&f)
	r, e := get_object_stream(&c, "example-bucket", "k", hooks_of(&h), cs.opts, &f)
	defer stream_result_destroy(&r, c.allocator)

	testing.expectf(t, e == cs.want, "%s: error %v, want %v", cs.name, e, cs.want)
	testing.expectf(t, w.sent == cs.attempts, "%s: %d requests, want %d", cs.name, w.sent, cs.attempts)
	testing.expectf(t, w.slept == max(cs.attempts - 1, 0), "%s: %d sleeps", cs.name, w.slept)
	for ms, i in w.sleeps[:w.slept] { testing.expectf(t, ms == u64(50) << u64(i), "%s: sleep %d is %d ms", cs.name, i, ms) }
	testing.expectf(t, h.opens == cs.opens, "%s: open was called %d times, want %d", cs.name, h.opens, cs.opens)
	testing.expectf(t, h.chunks == cs.chunks, "%s: %d chunks, want %d", cs.name, h.chunks, cs.chunks)
	testing.expectf(t, string(h.body[:h.n]) == cs.body, "%s: got %q, want %q", cs.name, string(h.body[:h.n]), cs.body)
	testing.expectf(t, !h.stranger, "%s: a hook saw another allocator", cs.name)
	testing.expectf(t, !h.empty && !h.late, "%s: an empty chunk, or one before open", cs.name)
	if e == .None {
		testing.expectf(t, r.delivered == u64(len(cs.body)), "%s: %d delivered", cs.name, r.delivered)
		testing.expectf(t, r.head.meta.etag == string(h.etag[:h.etag_n]), "%s: the result has another object", cs.name)
		testing.expectf(t, r.head.first == h.first && r.head.length == h.length && r.head.total == h.total, "%s: the result has another range", cs.name)
		return h
	}
	testing.expectf(t, r == {}, "%s: a result with an error: %v", cs.name, r)
	testing.expectf(t, f.err == e && f.operation == .Get_Object, "%s: failure %v", cs.name, f)
	testing.expectf(t, f.status == cs.status, "%s: status %d, want %d", cs.name, f.status, cs.status)
	testing.expectf(t, f.attempts == cs.attempts && f.retries == max(cs.attempts - 1, 0), "%s: %d attempts, %d retries", cs.name, f.attempts, f.retries)
	testing.expectf(t, f.cancelled == cs.cancelled, "%s: cancelled %v", cs.name, f.cancelled)
	testing.expectf(t, f.delivered == u64(len(cs.body)), "%s: %d delivered", cs.name, f.delivered)
	testing.expectf(t, f.effect == .None, "%s: effect %v", cs.name, f.effect)
	return h
}

@(test)
test_stream_whole_object :: proc(t: ^testing.T) {
	answers := []Answer{{status = 200, fields = WHOLE[:], body = OBJECT}}
	h := run_case(t, {name = "whole", answers = answers, attempts = 1, opens = 1, chunks = 3, body = OBJECT})
	testing.expect(t, h.first == 0 && h.length == u64(10) && h.total == u64(10))
	testing.expect_value(t, string(h.etag[:h.etag_n]), "v1")
	testing.expect_value(t, string(h.type[:h.type_n]), "text/plain")
	testing.expect(t, h.meta.status == 200 && h.meta.has_length && h.meta.length == 10 && h.meta.has_modified && h.meta.modified_unix == 1767225600)

	// Without open, and without a place for the failure.
	w := Wire{answers = answers}
	c := wire_client(t, &w, two_retries())
	defer client_destroy(&c)
	quiet: Heard
	r, e := get_object_stream(&c, "example-bucket", "k", {user = &quiet, chunk = hear_chunk})
	defer stream_result_destroy(&r, c.allocator)
	testing.expect(t, e == .None && r.delivered == 10 && r.head.meta.etag == "v1" && quiet.chunks == 3)
}

@(test)
test_stream_ranges_and_lengths :: proc(t: ^testing.T) {
	middle := []http.Field{{"Content-Range", "bytes 2-7/10"}, {"Content-Length", "6"}, {"ETag", "\"v1\""}}
	h := run_case(t, {
		name = "2 to 7", answers = {{status = 206, fields = middle, body = "234567"}},
		opts = {range = Range_Spec{kind = .Closed, first = 2, last = 7}, pin_total = 10},
		attempts = 1, opens = 1, chunks = 2, body = "234567",
	})
	testing.expect(t, h.first == 2 && h.length == u64(6) && h.total == u64(10))

	// No Content-Length: the range says how much there is.
	end := []http.Field{{"Content-Range", "bytes 7-9/10"}}
	h = run_case(t, {
		name = "the last 3", answers = {{status = 206, fields = end, body = "789"}},
		opts = {range = Range_Spec{kind = .Suffix, count = 3}}, attempts = 1, opens = 1, chunks = 1, body = "789",
	})
	testing.expect(t, h.first == 7 && h.length == u64(3) && h.total == u64(10) && !h.meta.has_etag)

	h = run_case(t, {name = "no length", answers = {{status = 200, body = OBJECT}}, attempts = 1, opens = 1, chunks = 3, body = OBJECT})
	testing.expect(t, h.first == 0 && h.length == nil && h.total == nil)
}

@(test)
test_stream_empty_object :: proc(t: ^testing.T) {
	empty := []http.Field{{"Content-Length", "0"}, {"ETag", "\"v1\""}}
	for fields in ([][]http.Field{empty, nil}) {
		answers := []Answer{{status = 200, fields = fields}}
		h := run_case(t, {name = "empty", answers = answers, attempts = 1, opens = 1})
		testing.expect(t, h.length == (Maybe(u64)(0) if fields != nil else nil))
		run_case(t, {
			name = "empty and refused", answers = answers, caller = {open_says = .Stop},
			want = .Invalid_Input, status = 200, attempts = 1, cancelled = true, opens = 1,
		})
	}
}

@(test)
test_stream_repeats_only_before_the_first_byte :: proc(t: ^testing.T) {
	second := []http.Field{{"Content-Length", "10"}, {"ETag", "\"v2\""}}
	h := run_case(t, {
		name = "503, cut, another object",
		answers = {{status = 503}, {status = 200, fields = WHOLE[:], fail = .Truncated}, {status = 200, fields = second, body = "abcdefghij"}},
		attempts = 3, opens = 1, chunks = 3, body = "abcdefghij",
	})
	testing.expect_value(t, string(h.etag[:h.etag_n]), "v2")

	for fail in ([?]http.Error{.Truncated, .Timeout, .Socket_Io}) {
		run_case(t, {
			name = "cut after 4", answers = {{status = 200, fields = WHOLE[:], body = OBJECT, fail = fail, cut = 4}},
			want = .Unavailable, status = 200, attempts = 1, opens = 1, chunks = 1, body = "0123",
		})
		run_case(t, {
			name = "cut after the last byte", answers = {{status = 200, fields = WHOLE[:], body = OBJECT, fail = fail, cut = 10}},
			want = .Unavailable, status = 200, attempts = 1, opens = 1, chunks = 3, body = OBJECT,
		})
	}
	run_case(t, {
		name = "garbled", answers = {{status = 200, body = OBJECT, fail = .Invalid_Framing, cut = 8}},
		want = .Invalid_Response, status = 200, attempts = 1, opens = 1, chunks = 2, body = "01234567",
	})
	run_case(t, {name = "never connects", answers = {{fail = .Connect}}, want = .Unavailable, attempts = 3})
	run_case(t, {
		name = "always cut early", answers = {{status = 200, fields = WHOLE[:], fail = .Truncated}},
		want = .Unavailable, status = 200, attempts = 3,
	})
}

@(test)
test_stream_stops :: proc(t: ^testing.T) {
	answers := []Answer{{status = 200, fields = WHOLE[:], body = OBJECT}}
	for says in ([?]Stream_Action{.Stop, Stream_Action(7)}) {
		run_case(t, {
			name = "second chunk", answers = answers, caller = {stop_at = 2, stop_with = says},
			want = .Invalid_Input, status = 200, attempts = 1, cancelled = true, opens = 1, chunks = 2, body = "01234567",
		})
		run_case(t, {
			name = "last chunk", answers = answers, caller = {stop_at = 3, stop_with = says},
			want = .Invalid_Input, status = 200, attempts = 1, cancelled = true, opens = 1, chunks = 3, body = OBJECT,
		})
		run_case(t, {
			name = "open", answers = answers, caller = {open_says = says},
			want = .Invalid_Input, status = 200, attempts = 1, cancelled = true, opens = 1,
		})
	}
}

@(test)
test_stream_limits :: proc(t: ^testing.T) {
	eleven := []http.Field{{"Content-Length", "11"}}
	answers := []Answer{{status = 200, fields = eleven, body = "0123456789a"}}
	run_case(t, {name = "11 of 10", answers = answers, opts = {max_bytes = 10}, want = .Limit, status = 200, attempts = 1})
	run_case(t, {name = "11 of 11", answers = answers, opts = {max_bytes = 11}, attempts = 1, opens = 1, chunks = 3, body = "0123456789a"})
	ranged := []http.Field{{"Content-Range", "bytes 0-9/99"}}
	run_case(t, {
		name = "a range of 10 of 9", answers = {{status = 206, fields = ranged, body = OBJECT}},
		opts = {max_bytes = 9, range = Range_Spec{kind = .Closed, last = 9}}, want = .Limit, status = 206, attempts = 1,
	})
	run_case(t, {
		name = "no length, 10 of 9", answers = {{status = 200, body = OBJECT}}, opts = {max_bytes = 9},
		want = .Limit, status = 200, attempts = 1, opens = 1, chunks = 2, body = "01234567",
	})

	// The cap for answers in memory is not a cap for a stream.
	cfg := two_retries()
	cfg.max_response_bytes = 5
	w := Wire{answers = {{status = 200, fields = WHOLE[:], body = OBJECT}}}
	c := wire_client(t, &w, cfg)
	defer client_destroy(&c)
	h: Heard
	r, e := get_object_stream(&c, "example-bucket", "k", hooks_of(&h))
	defer stream_result_destroy(&r, c.allocator)
	testing.expect(t, e == .None && string(h.body[:h.n]) == OBJECT)
	_, e = get_object_bytes(&c, "example-bucket", "k")
	testing.expect_value(t, e, Error.Limit)
}

@(test)
test_stream_refuses_a_head_that_does_not_fit :: proc(t: ^testing.T) {
	range := Range_Spec{kind = .Closed, first = 2, last = 7}
	for cs in ([]struct {
		name:   string,
		status: int,
		fields: []http.Field,
		opts:   Stream_Options,
	} {
		{"a malformed date", 200, {{"Last-Modified", "yesterday"}}, {}},
		{"a malformed length", 200, {{"Content-Length", "ten"}}, {}},
		{"two tags", 200, {{"ETag", "\"v1\""}, {"ETag", "\"v1\""}}, {}},
		{"two tags in a range", 206, {{"Content-Range", "bytes 2-7/10"}, {"ETag", "\"v1\""}, {"ETag", "\"v1\""}}, {range = range}},
		{"200 for a range", 200, {{"Content-Length", "10"}}, {range = range}},
		{"206 unasked", 206, {{"Content-Range", "bytes 2-7/10"}}, {}},
		{"204", 204, nil, {}},
		{"another total", 206, {{"Content-Range", "bytes 2-7/11"}}, {range = range, pin_total = 10}},
		{"another range", 206, {{"Content-Range", "bytes 1-7/10"}}, {range = range}},
	}) {
		run_case(t, {
			name = cs.name, answers = {{status = cs.status, fields = cs.fields, body = "234567"}}, opts = cs.opts,
			want = .Invalid_Response, status = cs.status, attempts = 1,
		})
	}
}

@(test)
test_stream_errors_are_those_of_get_object_bytes :: proc(t: ^testing.T) {
	range := Range_Spec{kind = .Closed, first = 2, last = 7}
	slow := "<Error><Code>SlowDown</Code><RequestId>r1</RequestId></Error>"
	for cs in ([]struct {
		name:   string,
		answer: Answer,
		opts:   Get_Options,
		want:   Error,
	} {
		{"another strong tag", {status = 200, fields = WHOLE[:], body = OBJECT}, {if_match = "\"v2\""}, .Precondition_Failed},
		{"the same tag, now weak", {status = 200, fields = {{"ETag", "W/\"v1\""}}, body = OBJECT}, {if_match = "\"v1\""}, .Precondition_Failed},
		{"another tag in a range", {status = 206, fields = {{"Content-Range", "bytes 2-7/10"}, {"ETag", "\"v2\""}}, body = "234567"}, {if_match = "\"v1\"", range = range}, .Precondition_Failed},
		{"weak if_match", {status = 200, fields = WHOLE[:], body = OBJECT}, {if_match = "W/\"v1\""}, .Invalid_Header},
		{"if_match is no tag", {status = 200, fields = WHOLE[:], body = OBJECT}, {if_match = "v1"}, .Invalid_Header},
		{"304", {status = 304, fields = {{"ETag", "\"v1\""}}}, {if_none_match = "\"v1\""}, .Not_Modified},
		{"412", {status = 412, body = "<Error><Code>PreconditionFailed</Code></Error>"}, {if_match = "\"v1\""}, .Precondition_Failed},
		{"404", {status = 404, body = "<Error><Code>NoSuchKey</Code></Error>"}, {}, .Not_Found_Object},
		{"416", {status = 416, body = "<Error><Code>InvalidRange</Code></Error>"}, {range = range}, .Invalid_Range},
		{"503", {status = 503, body = slow}, {}, .Unavailable},
		{"redirect", {status = 307}, {}, .Redirect_Refused},
		{"no trust", {fail = .Tls_Validation}, {}, .Tls_Validation},
		{"range outside", {status = 206}, {range = Range_Spec{kind = .Open, first = 10}, pin_total = 10}, .Invalid_Range},
		{"inverted range", {status = 206}, {range = Range_Spec{kind = .Closed, first = 3, last = 2}}, .Invalid_Input},
	}) {
		answers := []Answer{cs.answer}
		one, two := Wire{answers = answers}, Wire{answers = answers}
		a, b := wire_client(t, &one, two_retries()), wire_client(t, &two, two_retries())
		defer client_destroy(&a)
		defer client_destroy(&b)
		fa, fb: Failure
		defer failure_destroy(&fa)
		defer failure_destroy(&fb)
		h: Heard
		s, ea := get_object_stream(&a, "example-bucket", "k", hooks_of(&h),
			{range = cs.opts.range, if_match = cs.opts.if_match, if_none_match = cs.opts.if_none_match, pin_total = cs.opts.pin_total}, &fa)
		g, eb := get_object_bytes(&b, "example-bucket", "k", cs.opts, &fb)
		testing.expectf(t, ea == cs.want && eb == cs.want, "%s: %v and %v, want %v", cs.name, ea, eb, cs.want)
		testing.expectf(t, s == {} && g.data == nil && h.opens + h.chunks == 0, "%s: something was given", cs.name)
		testing.expectf(t, one.sent == two.sent && one.slept == two.slept && one.sleeps == two.sleeps, "%s: %d and %d requests", cs.name, one.sent, two.sent)
		testing.expectf(t, fa == fb || fa.code == fb.code && fa.request_id == fb.request_id && fa.status == fb.status &&
			fa.attempts == fb.attempts && fa.retries == fb.retries && fa.err == fb.err, "%s: %v and %v", cs.name, fa, fb)
		testing.expectf(t, fa.delivered == 0 && !fa.cancelled, "%s: %v", cs.name, fa)
	}
}

@(test)
test_stream_input_is_checked_before_a_request :: proc(t: ^testing.T) {
	w := Wire{answers = {{status = 200}}}
	cfg := two_retries()
	c := wire_client(t, &w, cfg)
	defer client_destroy(&c)
	cfg.capabilities = ALL_CAPABILITIES - {.Read}
	blind := wire_client(t, &w, cfg)
	defer client_destroy(&blind)
	h: Heard
	f: Failure
	defer failure_destroy(&f)
	_, e := get_object_stream(&blind, "example-bucket", "", {}, {}, &f) // the right comes first
	testing.expect(t, e == .Policy_Denied && f.err == e)
	_, e = get_object_stream(&c, "example-bucket", "", {user = &h, open = hear_open}, {}, &f) // then the hook
	testing.expect(t, e == .Invalid_Input && f.err == e && !f.cancelled)
	_, e = get_object_stream(&c, "example-bucket", "", hooks_of(&h), {}, &f)
	testing.expect(t, e == .Invalid_Key && f.err == e)
	_, e = get_object_stream(&c, "X", "k", hooks_of(&h), {}, &f)
	testing.expect(t, e == .Invalid_Bucket && f.err == e)
	testing.expect(t, w.sent == 0 && h.opens == 0 && h.chunks == 0)
}

// A transport hook of the caller may be wrong. The caller of the stream must not pay for it.
@(test)
test_stream_transports_that_break_the_rules :: proc(t: ^testing.T) {
	answer :: proc(rule: Rule) -> Answer { return {status = 200, fields = WHOLE[:], body = OBJECT, rule = rule} }
	run_case(t, {
		name = "too many", answers = {answer(.Too_Many)},
		want = .Invalid_Response, status = 200, attempts = 1, opens = 1, chunks = 3, body = OBJECT,
	})
	// Nine bytes may still come, but not after two that did not fit.
	run_case(t, {
		name = "too many, then one that fits", answers = {{status = 200, body = OBJECT, rule = .Too_Many_Then_More}}, opts = {max_bytes = 11},
		want = .Invalid_Response, status = 200, attempts = 1, opens = 1, chunks = 3, body = OBJECT,
	})
	run_case(t, {
		name = "success after 8", answers = {answer(.Success_After_8)},
		want = .Invalid_Response, status = 200, attempts = 1, opens = 1, chunks = 2, body = "01234567",
	})
	for rule in ([?]Rule{.Deaf, .Deaf_Then_Cut}) {
		run_case(t, {
			name = "goes on after Stop", answers = {answer(rule)}, caller = {stop_at = 1, stop_with = .Stop},
			want = .Invalid_Input, status = 200, attempts = 1, cancelled = true, opens = 1, chunks = 1, body = "0123",
		})
		run_case(t, {
			name = "goes on after Stop in open", answers = {answer(rule)}, caller = {open_says = .Stop},
			want = .Invalid_Input, status = 200, attempts = 1, cancelled = true, opens = 1,
		})
	}
	run_case(t, {
		name = "second head", answers = {answer(.Second_Head)},
		want = .Invalid_Response, status = 200, attempts = 1, opens = 1, chunks = 1, body = "0123",
	})
	run_case(t, {name = "never asks", answers = {answer(.Never_Asks)}, want = .Invalid_Response, status = 200, attempts = 1})
	cut := Answer{status = 200, fields = WHOLE[:], fail = .Truncated}
	run_case(t, {name = "asks only the first time", answers = {cut, answer(.Never_Asks)}, want = .Invalid_Response, status = 200, attempts = 2})
	run_case(t, {name = "sends into an old decision", answers = {cut, answer(.Forgets_To_Ask)}, want = .Invalid_Response, status = 200, attempts = 2})
	run_case(t, {name = "an empty piece", answers = {answer(.Empty_Piece)}, attempts = 1, opens = 1, chunks = 3, body = OBJECT})
	for rule in ([?]Rule{.Wrong_Count, .Other_Status}) {
		run_case(t, {
			name = "another count or status", answers = {answer(rule)}, want = .Invalid_Response,
			status = 206 if rule == .Other_Status else 200, attempts = 1, opens = 1, chunks = 3, body = OBJECT,
		})
	}
}

@(test)
test_stream_allocation_sweep :: proc(t: ^testing.T) {
	ended := false
	for k in 1 ..= 400 {
		w := Wire{answers = {{status = 200, fields = WHOLE[:], fail = .Truncated}, {status = 200, fields = WHOLE[:], body = OBJECT}}}
		c := wire_client(t, &w, two_retries())
		defer client_destroy(&c)
		plain := c.allocator
		fault := Fault{fail_at = k, inner = plain}
		c.allocator = fault_allocator(&fault)
		h: Heard
		f: Failure
		r, e := get_object_stream(&c, "example-bucket", "k", hooks_of(&h), {if_match = "\"v1\"", max_bytes = 100}, &f)
		got := r.delivered
		stream_result_destroy(&r, c.allocator)
		failure_destroy(&f)
		c.allocator = plain
		testing.expectf(t, h.opens <= 1, "fault %d: open was called %d times", k, h.opens)
		if fault.count < k {
			testing.expectf(t, e == .None && got == 10 && w.sent == 2 && k > 10, "%v after %d allocations", e, k)
			ended = true
			break
		}
		testing.expectf(t, e == .Allocation && got == 0, "fault %d gave %v", k, e)
	}
	testing.expect(t, ended, "the sweep did not end")
}
