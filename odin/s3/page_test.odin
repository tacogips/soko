#+test
package s3

import "core:mem"
import "core:strings"
import "core:testing"
import "../../vendor/odin-http-client/odin/http"

// Tests of the page walk through `Walk` and through list_all, and of answers with repeated
// fields or a body of the wrong length. The budgets of a single page are in core_test.odin.

WIDE_WALK :: Walk_Limits{max_pages = 9, max_entries = 9, max_decoded = 99, max_tokens = 99, per_response = 50}

// ---------------------------------------------------------------- Walk

@(test)
test_walk_limits_at_the_largest_values :: proc(t: ^testing.T) {
	Case :: struct {
		name:             string,
		pages, entries:   int, // counters before the page
		decoded, tokens:  u64,
		add:              int, // entries of the page
		bytes:            u64,
		truncated:        bool,
		token:            string,
		want:             Error,
	}
	I, U := max(int), max(u64)
	cases := []Case {
		{name = "last page", pages = I - 1},
		{name = "page too many", pages = I, want = .Page_Budget},
		{name = "no page left for the token", pages = I - 1, truncated = true, token = "a", want = .Page_Budget},
		{name = "last entry", entries = I - 1, add = 1},
		{name = "entry too many", entries = I - 1, add = 2, want = .Page_Budget},
		{name = "last byte", decoded = U - 1, bytes = 1},
		{name = "byte too many", decoded = U - 1, bytes = 2, want = .Page_Budget},
		{name = "last token byte", tokens = U - 1, truncated = true, token = "a"},
		{name = "token byte too many", tokens = U - 1, truncated = true, token = "ab", want = .Page_Budget},
	}
	for cs in cases {
		w: Walk
		limits := Walk_Limits{max_pages = I, max_entries = I, max_decoded = U, max_tokens = U, per_response = U}
		if !testing.expect_value(t, walk_init(&w, limits, nil, context.allocator), Error.None) { continue }
		defer walk_destroy(&w)
		testing.expect_value(t, walk_response_cap(&w), U)
		w.pages, w.entries, w.decoded, w.token_bytes = cs.pages, cs.entries, cs.decoded, cs.tokens
		step, e := walk_accept(&w, cs.add, cs.bytes, cs.truncated, cs.token)
		testing.expectf(t, e == cs.want, "%s: %v, want %v", cs.name, e, cs.want)
		testing.expectf(t, w.err == cs.want, "%s: the walk holds %v", cs.name, w.err)
		testing.expectf(t, w.entries >= cs.entries && w.decoded >= cs.decoded && w.token_bytes >= cs.tokens, "%s: a counter wrapped", cs.name)
		if cs.want != .None { continue }
		testing.expectf(t, step.done == !cs.truncated && step.token == cs.token, "%s: step %v", cs.name, step)
		testing.expectf(t, w.pages == cs.pages + 1 && w.entries == cs.entries + cs.add, "%s: pages or entries", cs.name)
		testing.expectf(t, w.decoded == cs.decoded + cs.bytes, "%s: decoded", cs.name)
		testing.expectf(t, w.token_bytes == cs.tokens + u64(len(cs.token)), "%s: tokens", cs.name)
	}
}

@(test)
test_walk_negative_entries :: proc(t: ^testing.T) {
	w: Walk
	testing.expect_value(t, walk_init(&w, WIDE_WALK, nil, context.allocator), Error.None)
	defer walk_destroy(&w)
	_, e := walk_accept(&w, -1, 1, false, nil)
	testing.expect_value(t, e, Error.Page_Budget)
	testing.expect_value(t, w.phase, Walk_Phase.Failed)
	testing.expect_value(t, w.pages, 0)
	testing.expect_value(t, w.decoded, u64(0))
}

@(test)
test_walk_allocation_failure_keeps_the_tokens :: proc(t: ^testing.T) {
	// walk_init reserves room for four tokens, so only the fifth append allocates.
	tokens := [?]string{"a", "bb", "c", "dd", "eee"}
	for append_fails in ([?]bool{false, true}) {
		f := Fault{inner = context.allocator}
		w: Walk
		if !testing.expect_value(t, walk_init(&w, WIDE_WALK, nil, fault_allocator(&f)), Error.None) { continue }
		defer walk_destroy(&w)
		for tok in tokens[:4] {
			_, e := walk_accept(&w, 0, 1, true, tok)
			testing.expect_value(t, e, Error.None)
		}
		f.fail_at = f.count + (2 if append_fails else 1)
		step, e := walk_accept(&w, 1, 1, true, tokens[4])
		testing.expect_value(t, f.count, f.fail_at) // the intended allocation failed
		testing.expect_value(t, e, Error.Allocation)
		testing.expect_value(t, w.err, Error.Allocation)
		testing.expect_value(t, w.phase, Walk_Phase.Failed)
		testing.expect_value(t, step, Walk_Step{})
		testing.expect_value(t, w.token_bytes, u64(6))
		testing.expect_value(t, len(w.seen), 4)
		testing.expect(t, !walk_can_request(&w))
	}
}

// ---------------------------------------------------------------- list_all

@(private = "file")
listed_page :: proc(objects, prefixes: []string, next := "") -> Step {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "<ListBucketResult><Name>example-bucket</Name><MaxKeys>2</MaxKeys>")
	strings.write_string(&b, "<IsTruncated>true</IsTruncated>" if next != "" else "<IsTruncated>false</IsTruncated>")
	if next != "" {
		for s in ([?]string{"<NextContinuationToken>", next, "</NextContinuationToken>"}) { strings.write_string(&b, s) }
	}
	for key in objects {
		for s in ([?]string{"<Contents><Key>", key, `</Key><LastModified>2026-01-01T00:00:00Z</LastModified><ETag>"v1"</ETag><Size>1</Size></Contents>`}) {
			strings.write_string(&b, s)
		}
	}
	for p in prefixes {
		for s in ([?]string{"<CommonPrefixes><Prefix>", p, "</Prefix></CommonPrefixes>"}) { strings.write_string(&b, s) }
	}
	strings.write_string(&b, "</ListBucketResult>")
	return ok_step(200, nil, strings.to_string(b))
}

@(private = "file")
FOLDER :: List_Options{prefix = "p/", delimiter = "/", start_after = "p/!", max_keys = 2}

// folder_steps are three pages with two objects and three common prefixes.
@(private = "file")
folder_steps :: proc() -> []Step {
	steps := make([]Step, 3, context.temp_allocator)
	steps[0] = listed_page({"a"}, {"x/"}, "t/1")
	steps[1] = listed_page({}, {"y/"}, "t+2")
	steps[2] = listed_page({"b"}, {"z/"})
	return steps
}

@(private = "file")
folder_complete :: proc(l: Listing) -> bool {
	if l.pages != 3 || len(l.objects) != 2 || len(l.prefixes) != 3 { return false }
	for key, i in ([?]string{"a", "b"}) {
		if l.objects[i] != (Listed_Object{key, "2026-01-01T00:00:00Z", "\"v1\"", 1}) { return false }
	}
	for p, i in ([?]string{"x/", "y/", "z/"}) { if l.prefixes[i] != p { return false } }
	return true
}

@(test)
test_list_folder_repeats_every_filter :: proc(t: ^testing.T) {
	s := Script{steps = folder_steps()}
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)
	l, e := list_all(&c, "example-bucket", FOLDER)
	defer listing_destroy(&l, c.allocator)
	testing.expect_value(t, e, Error.None)
	testing.expectf(t, folder_complete(l), "%v", l)
	if !testing.expect_value(t, len(s.captured), 3) { return }
	for token, i in ([?]string{"", "&continuation-token=t%2F1", "&continuation-token=t%2B2"}) {
		want := strings.concatenate({
			"http://127.0.0.1:9/example-bucket?list-type=2&prefix=p%2F&delimiter=%2F", token, "&start-after=p%2F%21&max-keys=2",
		}, context.temp_allocator)
		testing.expect_value(t, s.captured[i].uri, want)
		testing.expect_value(t, s.captured[i].method, http.Method.GET)
	}
}

@(test)
test_list_folder_ends :: proc(t: ^testing.T) {
	gone := folder_steps()
	gone[2] = ok_step(404)
	cases := []struct {
		name:        string,
		steps:       []Step,
		max_entries: int,
		want:        Error,
	} {
		{"exactly the entry budget", folder_steps(), 5, .None},
		{"one entry over the budget", folder_steps(), 4, .Page_Budget},
		{"the last page is gone", gone, 0, .Not_Found_Bucket},
	}
	for cs in cases {
		cfg := test_config()
		cfg.max_entries = cs.max_entries
		s := Script{steps = cs.steps}
		c := new_client(t, &s, cfg)
		defer client_destroy(&c)
		f: Failure
		defer failure_destroy(&f)
		l, e := list_all(&c, "example-bucket", FOLDER, &f)
		defer listing_destroy(&l, c.allocator)
		testing.expectf(t, e == cs.want && f.err == cs.want, "%s: %v and %v, want %v", cs.name, e, f.err, cs.want)
		testing.expectf(t, len(s.captured) == 3, "%s: %d requests", cs.name, len(s.captured))
		if cs.want == .None {
			testing.expectf(t, folder_complete(l), "%s: %v", cs.name, l)
		} else {
			testing.expectf(t, l.objects == nil && l.prefixes == nil && l.pages == 0, "%s: a partial list", cs.name)
		}
	}
}

// The answers come from another allocator: only what the client allocates itself may fail.
@(private = "file")
steady_transport :: proc(user: rawptr, req: http.Request, _: mem.Allocator) -> (http.Response, http.Failure) {
	return script_transport(user, req, context.allocator)
}

@(test)
test_list_folder_allocation_sweep :: proc(t: ^testing.T) {
	failed := 0
	for k in 1 ..= 2000 {
		s := Script{steps = folder_steps()}
		f := Fault{inner = context.allocator}
		c: Client
		hooks := Hooks{user = &s, clock = script_clock, sleep = script_sleep, transport = steady_transport}
		if !testing.expect_value(t, client_init(&c, test_config(), hooks, fault_allocator(&f)), Error.None) { return }
		defer client_destroy(&c)
		f.count, f.fail_at = 0, k
		l, e := list_all(&c, "example-bucket", FOLDER)
		defer listing_destroy(&l, c.allocator)
		if e == .None {
			testing.expectf(t, folder_complete(l), "allocation %d: %v", k, l)
			if f.count < k {
				testing.expectf(t, failed > 20, "only %d allocations failed", failed)
				return
			}
			continue
		}
		failed += 1
		testing.expectf(t, e == .Allocation, "allocation %d: %v", k, e)
		testing.expectf(t, l.objects == nil && l.prefixes == nil && l.pages == 0, "allocation %d: a partial list", k)
	}
	testing.fail_now(t, "the listing never succeeded")
}

// ---------------------------------------------------------------- repeated fields

@(private = "file")
DATE :: "Thu, 01 Jan 2026 00:00:00 GMT"

@(test)
test_head_refuses_repeated_fields_in_any_case :: proc(t: ^testing.T) {
	cases := [][]http.Field {
		{{"ETag", "\"v1\""}, {"etag", "\"v1\""}},
		{{"Content-Length", "3"}, {"content-length", "3"}},
		{{"Last-Modified", DATE}, {"LAST-MODIFIED", DATE}},
	}
	for fields in cases {
		for n in 1 ..= 2 {
			s := Script{steps = []Step{ok_step(200, fields[:n])}}
			c := new_client(t, &s, test_config())
			defer client_destroy(&c)
			f: Failure
			defer failure_destroy(&f)
			m, e := head_object(&c, "example-bucket", "k", nil, &f)
			defer object_meta_destroy(&m, c.allocator)
			testing.expectf(t, e == (.None if n == 1 else .Invalid_Response), "%s given %d times: %v", fields[0].name, n, e)
			testing.expect_value(t, len(s.captured), 1)
			if n == 2 { testing.expect_value(t, f.attempts, 1) }
		}
	}
}

@(test)
test_get_refuses_repeated_fields_in_any_case :: proc(t: ^testing.T) {
	range := Range_Spec{kind = .Closed, first = 2, last = 4}
	whole, part, pinned := Get_Options{}, Get_Options{range = range}, Get_Options{range = range, if_match = "\"v1\""}
	tag, length, span := http.Field{"ETag", "\"v1\""}, http.Field{"Content-Length", "3"}, http.Field{"Content-Range", "bytes 2-4/9"}
	tag2, length2, span2 := http.Field{"etag", "\"v1\""}, http.Field{"content-length", "3"}, http.Field{"content-range", "bytes 2-4/9"}
	cases := []struct {
		name:   string,
		opts:   Get_Options,
		status: int,
		fields: []http.Field, // the last one repeats an earlier one
		want:   Error,
	} {
		{"whole, ETag", whole, 200, {tag, length, tag2}, .Invalid_Response},
		{"whole, Content-Length", whole, 200, {tag, length, length2}, .Invalid_Response},
		{"range, ETag", part, 206, {tag, length, span, tag2}, .Invalid_Response},
		{"range, Content-Length", part, 206, {tag, length, span, length2}, .Invalid_Response},
		{"range, Content-Range", part, 206, {tag, length, span, span2}, .Invalid_Response},
		{"pinned range, ETag", pinned, 206, {tag, length, span, tag2}, .Precondition_Failed},
	}
	for cs in cases {
		for repeated in ([?]bool{false, true}) {
			fields := cs.fields if repeated else cs.fields[:len(cs.fields) - 1]
			s := Script{steps = []Step{ok_step(cs.status, fields, "cde")}}
			c := new_client(t, &s, test_config())
			defer client_destroy(&c)
			f: Failure
			defer failure_destroy(&f)
			r, e := get_object_bytes(&c, "example-bucket", "k", cs.opts, &f)
			defer get_result_destroy(&r, c.allocator)
			testing.expectf(t, len(s.captured) == 1, "%s: %d requests", cs.name, len(s.captured))
			if !repeated {
				testing.expectf(t, e == .None && string(r.data) == "cde", "%s given once: %v", cs.name, e)
				continue
			}
			testing.expectf(t, e == cs.want && f.attempts == 1, "%s: %v after %d attempts", cs.name, e, f.attempts)
			testing.expectf(t, r.data == nil, "%s: bytes with an error", cs.name)
		}
	}
}

@(test)
test_range_body_of_the_wrong_length :: proc(t: ^testing.T) {
	range := Range_Spec{kind = .Closed, first = 2, last = 4}
	declared := []http.Field{{"ETag", "\"v1\""}, {"Content-Range", "bytes 2-4/9"}, {"Content-Length", "3"}}
	for fields in ([?][]http.Field{declared, declared[:2]}) {
		for body in ([?]string{"cd", "cdef"}) {
			s := Script{steps = []Step{ok_step(206, fields, body)}}
			c := new_client(t, &s, test_config())
			defer client_destroy(&c)
			f: Failure
			defer failure_destroy(&f)
			r, e := get_object_bytes(&c, "example-bucket", "k", {range = range}, &f)
			defer get_result_destroy(&r, c.allocator)
			testing.expectf(t, e == .Invalid_Response, "%d bytes: %v", len(body), e)
			testing.expectf(t, f.attempts == 1 && len(s.captured) == 1, "%d bytes: %d attempts", len(body), f.attempts)
			testing.expect(t, r.data == nil)
		}
	}
}

// ---------------------------------------------------------------- host names

@(test)
test_virtual_host_name_length :: proc(t: ^testing.T) {
	label := strings.repeat("a", 63, context.temp_allocator)
	for last in ([?]int{61, 62}) {
		host := strings.concatenate({label, ".", label, ".", label[:last]}, context.temp_allocator)
		p, pe := parse_endpoint(strings.concatenate({"https://", host}, context.temp_allocator))
		if !testing.expect_value(t, pe, Error.None) { continue }
		target, e := build_target(p, .Virtual_Host, label, nil, nil)
		defer target_destroy(&target, context.allocator)
		if last == 61 {
			testing.expect_value(t, len(host), 189)
			testing.expect_value(t, e, Error.None)
			testing.expect_value(t, len(target.host), 253)
		} else {
			testing.expect_value(t, e, Error.Invalid_Endpoint)
		}
	}
}
