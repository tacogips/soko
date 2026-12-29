#+test
package s3

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "../../vendor/odin-http-client/odin/http"
import "retry"

// Tests of the request machine through the public operations: what is repeated, what is
// final, and what a failure reports. The scripted transport runs the real gate.

// oversize is an error body one byte longer than the client reads.
@(private = "file")
oversize :: proc() -> string {
	return strings.repeat("x", int(ERROR_BODY_CAP) + 1, context.temp_allocator)
}

@(private = "file")
Get_Case :: struct {
	name:     string,
	steps:    []Step,
	opts:     Get_Options,
	want:     Error,
	status:   int,
	attempts: int,
	code:     string,
}

@(private = "file")
run_get :: proc(t: ^testing.T, cs: Get_Case) {
	cfg := test_config()
	cfg.retries = 2
	s := Script{steps = cs.steps}
	c := new_client(t, &s, cfg)
	defer client_destroy(&c)
	f: Failure
	defer failure_destroy(&f)
	r, e := get_object_bytes(&c, "example-bucket", "k", cs.opts, &f)
	defer get_result_destroy(&r, c.allocator)
	testing.expectf(t, e == cs.want, "%s: error %v, want %v", cs.name, e, cs.want)
	testing.expectf(t, len(s.captured) == cs.attempts, "%s: %d sends, want %d", cs.name, len(s.captured), cs.attempts)
	testing.expectf(t, len(s.sleeps) == cs.attempts - 1, "%s: %d sleeps", cs.name, len(s.sleeps))
	for ms, i in s.sleeps { testing.expectf(t, ms == u64(50) << u64(i), "%s: sleep %d is %d ms", cs.name, i, ms) }
	if e == .None {
		testing.expectf(t, string(r.data) == cs.steps[len(cs.steps) - 1].body, "%s: wrong bytes", cs.name)
		return
	}
	testing.expectf(t, r.data == nil, "%s: bytes with an error", cs.name)
	testing.expectf(t, f.err == cs.want, "%s: failure %v", cs.name, f.err)
	testing.expectf(t, f.status == cs.status, "%s: status %d, want %d", cs.name, f.status, cs.status)
	testing.expectf(t, f.attempts == cs.attempts, "%s: %d attempts, want %d", cs.name, f.attempts, cs.attempts)
	testing.expectf(t, f.retries == cs.attempts - 1, "%s: %d retries", cs.name, f.retries)
	testing.expectf(t, f.code == cs.code, "%s: code %q, want %q", cs.name, f.code, cs.code)
}

@(test)
test_oversize_error_body_keeps_the_status :: proc(t: ^testing.T) {
	big := oversize()
	fields := []http.Field{{"Content-Length", "2"}, {"ETag", "\"v1\""}}
	run_get(t, {name = "503 then 200", steps = {ok_step(503, nil, big), ok_step(200, fields, "ok")}, attempts = 2})
	for status in ([?]int{503, 500, 408, 429}) {
		run_get(t, {name = "transient", steps = {ok_step(status, nil, big)}, want = .Unavailable, status = status, attempts = 3})
	}
	// A final status stays a local limit, and so does a success over the caller's limit.
	for status in ([?]int{403, 404, 412, 301}) {
		run_get(t, {name = "final", steps = {ok_step(status, nil, big)}, want = .Limit, status = status, attempts = 1})
	}
	// The gate allows one byte, and the body has two.
	run_get(t, {
		name = "200 over the caller's limit", steps = {ok_step(200, fields, "ok")},
		opts = {max_bytes = 1}, want = .Limit, status = 200, attempts = 1,
	})
}

@(test)
test_oversize_503_leaves_a_write_unknown :: proc(t: ^testing.T) {
	cfg := test_config()
	cfg.retries = 0
	s := Script{steps = []Step{ok_step(503, nil, oversize())}}
	c := new_client(t, &s, cfg)
	defer client_destroy(&c)
	f: Failure
	defer failure_destroy(&f)
	_, e := put_object_bytes(&c, "example-bucket", "k", []u8{1}, "", &f)
	testing.expect_value(t, e, Error.Unavailable)
	testing.expect_value(t, f.status, 503)
	testing.expect_value(t, f.attempts, 1)
	testing.expect_value(t, f.effect, Write_Effect.Unknown)
}

@(test)
test_error_documents :: proc(t: ^testing.T) {
	open, close := "<Error><Code>SignatureDoesNotMatch</Code><Message>", "</Message></Error>"
	fill := strings.repeat("m", int(ERROR_BODY_CAP) - len(open) - len(close), context.temp_allocator)
	full := strings.concatenate({open, fill, close}, context.temp_allocator)
	testing.expect_value(t, u64(len(full)), ERROR_BODY_CAP)
	cut := "<Error><Code>SlowDown</Code><Mess"
	range := Get_Options{range = Range_Spec{kind = .Closed, first = 5, last = 6}}
	cases := []Get_Case {
		{"403 exactly at the cap", {ok_step(403, nil, full)}, {}, .Access_Denied, 403, 1, "SignatureDoesNotMatch"},
		{"403 cut document", {ok_step(403, nil, cut)}, {}, .Access_Denied, 403, 1, "AccessDenied"},
		{"403 no body", {ok_step(403)}, {}, .Access_Denied, 403, 1, "AccessDenied"},
		{"500 cut document", {ok_step(500, nil, cut)}, {}, .Unavailable, 500, 3, "UnknownError"},
		{"500 no body", {ok_step(500)}, {}, .Unavailable, 500, 3, "UnknownError"},
		{"401 with a code", {ok_step(401, nil, "<Error><Code>InvalidAccessKeyId</Code></Error>")}, {}, .Access_Denied, 401, 1, "InvalidAccessKeyId"},
		{"401 no body", {ok_step(401)}, {}, .Access_Denied, 401, 1, "UnknownError"},
		{"416 with a code", {ok_step(416, nil, "<Error><Code>InvalidRange</Code></Error>")}, range, .Invalid_Range, 416, 1, "InvalidRange"},
		{"416 no body", {ok_step(416)}, range, .Invalid_Range, 416, 1, "UnknownError"},
	}
	for cs in cases { run_get(t, cs) }
}

@(test)
test_failure_never_repeats_server_text :: proc(t: ^testing.T) {
	secret := test_config().credentials.secret_access_key
	body := strings.concatenate({
		"<Error><Code>", secret, " ", TEST_TOKEN, "</Code><Message>", secret, " ", TEST_TOKEN,
		"</Message><Resource>/", secret, "/", TEST_TOKEN, "</Resource><RequestId>", secret, " x</RequestId></Error>",
	}, context.temp_allocator)
	s := Script{steps = []Step{ok_step(403, []http.Field{{"x-amz-request-id", "id with spaces"}}, body)}}
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)
	f: Failure
	defer failure_destroy(&f)
	_, e := get_object_bytes(&c, "example-bucket", "k", {}, &f)
	testing.expect_value(t, e, Error.Access_Denied)
	testing.expect_value(t, f.code, "AccessDenied")
	testing.expect_value(t, f.request_id, "")
}

// call_operation makes one of the calls, each with its own source file or destination.
@(private = "file")
call_operation :: proc(c: ^Client, n: int, source, dest: string, f: ^Failure) -> (name: string, e: Error) {
	switch n {
	case 0:
		return "head_bucket", head_bucket(c, "example-bucket", f)
	case 1:
		_, e = head_object(c, "example-bucket", "k", nil, f)
		return "head_object", e
	case 2:
		_, e = get_object_bytes(c, "example-bucket", "k", {}, f)
		return "get_object_bytes", e
	case 3:
		_, e = put_object_bytes(c, "example-bucket", "k", []u8{1}, "", f)
		return "put_object_bytes", e
	case 4:
		_, e = put_object_file(c, "example-bucket", "k", source, "", f)
		return "put_object_file", e
	case 5:
		return "delete_object", delete_object(c, "example-bucket", "k", f)
	case 6:
		_, e = list_page(c, "example-bucket", {max_keys = 1}, 0, f)
		return "list_page", e
	case 7:
		_, e = download_file(c, "example-bucket", "k", dest, {}, f)
		return "download_file", e
	case 8:
		return "create_bucket", create_bucket(c, "example-bucket", f)
	case 9:
		return "delete_bucket", delete_bucket(c, "example-bucket", f)
	case 10:
		_, e = list_buckets(c, f)
		return "list_buckets", e
	case 11:
		_, e = get_object_stream(c, "example-bucket", "k", {chunk = proc(_: rawptr, _: []u8) -> Stream_Action { return .Continue }}, {}, f)
		return "get_object_stream", e
	}
	return "", .None
}

@(test)
test_failing_clock_ends_every_operation :: proc(t: ^testing.T) {
	dir := fresh_dir("clock")
	source := strings.concatenate({dir, "/source"}, context.temp_allocator)
	dest := strings.concatenate({dir, "/dest"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(source, "x") == nil)
	cfg := test_config()
	cfg.scratch_dir = dir
	cfg.capabilities = ALL_CAPABILITIES + {.Admin}
	for reading in 1 ..= 2 {
		for n in 0 ..< 12 {
			s := Script{steps = []Step{ok_step(503)}, clock_fail_at = reading}
			c := new_client(t, &s, cfg)
			f: Failure
			name, e := call_operation(&c, n, source, dest, &f)
			testing.expectf(t, e == .Clock && f.err == .Clock, "%s: %v", name, e)
			testing.expectf(t, f.attempts == reading, "%s: %d attempts, want %d", name, f.attempts, reading)
			testing.expectf(t, f.status == 0 && f.code == "", "%s: status %d code %q", name, f.status, f.code)
			testing.expectf(t, len(s.captured) == reading - 1, "%s: %d sends", name, len(s.captured))
			testing.expectf(t, dir_count(dir) == 1, "%s: left a file", name)
			failure_destroy(&f)
			client_destroy(&c)
		}
	}
}

@(test)
test_downloads_report_the_attempts_of_the_head :: proc(t: ^testing.T) {
	dir := fresh_dir("head-attempts")
	dest := strings.concatenate({dir, "/dest"}, context.temp_allocator)
	for parallel in ([?]bool{false, true}) {
		s := Script{steps = []Step{ok_step(503), ok_step(200, []http.Field{{"Content-Length", "2"}})}}
		c := new_client(t, &s, test_config())
		defer client_destroy(&c)
		f: Failure
		defer failure_destroy(&f)
		e: Error
		if parallel {
			_, e = download_file_parallel(&c, "example-bucket", "k", dest, {}, &f)
		} else {
			_, e = download_file(&c, "example-bucket", "k", dest, {}, &f)
		}
		testing.expect_value(t, e, Error.Invalid_Response)
		testing.expect_value(t, f.operation, Operation.Get_Object)
		testing.expect_value(t, f.status, 200)
		testing.expect_value(t, f.attempts, 2)
		testing.expect_value(t, f.retries, 1)
		testing.expect_value(t, len(s.captured), 2)
		testing.expect_value(t, dir_count(dir), 0)
	}
}

// sweep_transport answers 503 with an error document, then the object. Unlike the scripted
// transport it reports a failed allocation.
@(private = "file")
sweep_transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	n := (^int)(user) // lifetime: owned by the test during the call
	n^ += 1
	status, text := 503, "<Error><Code>SlowDown</Code><RequestId>r1</RequestId></Error>"
	if n^ > 1 { status, text = 200, "ok" }
	fields, fe := make([]http.Field, 2, allocator)
	if fe != nil { return {}, {err = .Allocation, phase = .Head} }
	fields[0], fields[1] = {"etag", "\"v1\""}, {"content-type", "text/plain"}
	head := http.Head{status = status, fields = fields}
	if req.decide(req.user, &head).action != .Memory {
		http.head_destroy(&head, allocator)
		return {}, {err = .Head_Rejected, phase = .Head, status = status}
	}
	body, be := make([]u8, len(text), allocator)
	if be != nil {
		http.head_destroy(&head, allocator)
		return {}, {err = .Allocation, phase = .Body, status = status}
	}
	copy(body, text)
	return {head = head, body = body, count = u64(len(body)), allocator = allocator}, {}
}

@(test)
test_get_allocation_sweep_with_a_repeat :: proc(t: ^testing.T) {
	failed := 0
	for k in 1 ..= 400 {
		sends := 0
		c: Client
		hooks := Hooks{user = &sends, transport = sweep_transport, sleep = proc(_: rawptr, _: u64) {}}
		if !testing.expect_value(t, client_init(&c, test_config(), hooks), Error.None) { return }
		inner := c.allocator
		fault := Fault{fail_at = k, inner = inner}
		c.allocator = fault_allocator(&fault)
		f: Failure
		r, e := get_object_bytes(&c, "example-bucket", "k", {}, &f)
		if e == .None {
			testing.expect_value(t, string(r.data), "ok")
			testing.expect_value(t, sends, 2)
		} else {
			failed += 1
			testing.expectf(t, e == .Allocation && f.err == e, "allocation %d: %v", k, e)
			testing.expect(t, r.data == nil && r.meta.etag == "")
		}
		get_result_destroy(&r, c.allocator)
		failure_destroy(&f)
		c.allocator = inner
		client_destroy(&c)
		if fault.count < k {
			testing.expect_value(t, e, Error.None)
			testing.expect(t, failed > 10)
			return
		}
	}
	testing.fail_now(t, "the sweep did not reach the last allocation")
}

@(test)
test_send_once_checks_the_capability_first :: proc(t: ^testing.T) {
	s := Script{steps = []Step{ok_step(200)}}
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)
	target, te := build_target(c.parts, c.addressing, "example-bucket", "k", nil, c.allocator)
	testing.expect_value(t, te, Error.None)
	defer target_destroy(&target, c.allocator)
	g := Gate{op = .Get_Object, max_memory = 10}
	// A digest that the signer refuses: with the capability the call ends there.
	spec := Request_Spec{op = .Get_Object, method = .GET, target = target, digest = "short", gate = &g}
	now := i64(-1)

	c.caps = {.Write, .Delete, .List}
	_, hf, sent, e := send_once(&c, &spec, &now)
	testing.expect_value(t, e, Error.Policy_Denied)
	testing.expect(t, !sent && hf.err == .None)
	testing.expect_value(t, now, i64(-1))
	testing.expect_value(t, s.clock_calls, 0)

	c.caps = {.Read}
	_, _, sent, e = send_once(&c, &spec, &now)
	testing.expect(t, e != .None && e != .Policy_Denied && !sent)
	testing.expect_value(t, s.clock_calls, 1)
	testing.expect_value(t, len(s.captured), 0)
}

// The first exchange takes the capability away.
@(test)
test_capability_lost_between_attempts :: proc(t: ^testing.T) {
	s := Script{steps = []Step{ok_step(503)}}
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)
	s.client = &c
	s.on_call = proc(s: ^Script, _: int) { s.client.caps = {} }
	f: Failure
	defer failure_destroy(&f)
	_, e := get_object_bytes(&c, "example-bucket", "k", {}, &f)
	testing.expect_value(t, e, Error.Policy_Denied)
	testing.expect_value(t, len(s.captured), 1)
	testing.expect_value(t, s.clock_calls, 1)
}

@(test)
test_retry_wrappers_agree_with_the_package :: proc(t: ^testing.T) {
	statuses := make([dynamic]int, 0, 1010, context.temp_allocator)
	append(&statuses, min(int), -503, -1, 1503, (1 << 32) + 503, max(int))
	for status in 0 ..= 999 { append(&statuses, status) }
	counts := [?]int{min(int), -1, 0, 1, 6, 7, max(int)}
	for status in statuses {
		known := u32(status) if status >= 0 && status <= 999 else 0
		testing.expect_value(t, retryable_status(status), retry.transient_status(known))
		for kind in ([?]Attempt_Failure{.Transport, .Status, .Trust, .Local}) {
			for code in ([?]string{"", "SlowDown", "AccessDenied"}) {
				for replayable in ([?]bool{false, true}) {
					for left in counts {
						n := u64(left) if left > 0 else 0
						want := retry.again(kind, known, code == "SlowDown", replayable, n)
						testing.expect_value(t, should_retry(kind, status, code, replayable, left), want)
						b := Retry_Budget{total = left, remaining = left}
						wait, repeat := retry_next(&b, kind, status, code, replayable)
						testing.expect_value(t, repeat, want)
						testing.expect_value(t, wait, u64(50) if want else 0)
						testing.expect_value(t, b, Retry_Budget{left, left - 1, 1} if want else Retry_Budget{left, left, 0})
					}
				}
			}
		}
	}
	for n in counts { testing.expect_value(t, backoff_ms(n), retry.wait_ms(u64(n) if n > 0 else 0)) }
	testing.expect_value(t, backoff_ms(0), u64(BACKOFF_BASE_MS))
	testing.expect_value(t, backoff_ms(MAX_RETRY_SHIFT), u64(BACKOFF_BASE_MS) << MAX_RETRY_SHIFT)
	testing.expect_value(t, backoff_ms(MAX_RETRY_SHIFT + 1), backoff_ms(MAX_RETRY_SHIFT))
	testing.expect(t, backoff_ms(MAX_RETRY_SHIFT - 1) < backoff_ms(MAX_RETRY_SHIFT))
}
