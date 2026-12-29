#+test
package s3

import "core:fmt"
import "core:strings"
import "core:testing"
import "../../vendor/odin-http-client/odin/http"

@(test)
test_batch_request :: proc(t: ^testing.T) {
	Case :: struct {
		keys: []string,
		body: string,
		md5:  string,
	}
	for cs in ([]Case {
		{{"a"}, "<Delete><Object><Key>a</Key></Object><Quiet>false</Quiet></Delete>", "wleCFJ5uiKKb0m6uoMQ0ZQ=="},
		{
			{"a&b", "猫/\rx"},
			"<Delete><Object><Key>a&amp;b</Key></Object><Object><Key>猫/&#13;x</Key></Object><Quiet>false</Quiet></Delete>",
			"QFChCQxC1AIvDwOuBS6mew==",
		},
	}) {
		s := Script{steps = []Step{ok_step(200, nil, "<DeleteResult/>")}}
		c := new_client(t, &s, test_config())
		defer client_destroy(&c)
		r, _ := delete_objects(&c, "example-bucket", cs.keys)
		defer delete_report_destroy(&r, c.allocator)
		if !testing.expect_value(t, len(s.captured), 1) { continue }
		sent := s.captured[0]
		testing.expect_value(t, sent.method, http.Method.POST)
		testing.expect_value(t, sent.uri, "http://127.0.0.1:9/example-bucket?delete=")
		testing.expect_value(t, string(sent.body), cs.body)
		testing.expect_value(t, field_of(sent.fields, "content-md5"), cs.md5)
		testing.expectf(t, strings.has_prefix(signed_names(sent), "content-md5;host;"), "signed %s", signed_names(sent))
	}
	cfg := test_config()
	cfg.endpoint = "https://s3.example.com"
	cfg.addressing = .Virtual_Host
	s := Script{steps = []Step{ok_step(200, nil, "<DeleteResult/>")}}
	c := new_client(t, &s, cfg)
	defer client_destroy(&c)
	r, _ := delete_objects(&c, "example-bucket", {"a"})
	delete_report_destroy(&r, c.allocator)
	testing.expect(t, len(s.captured) == 1 && s.captured[0].uri == "https://example-bucket.s3.example.com/?delete=")
}

@(test)
test_batch_key_limits :: proc(t: ^testing.T) {
	keys: [1001]string
	for &k, i in keys { k = fmt.tprintf("key-%d", i) }
	long := strings.repeat("k", 1025, context.temp_allocator)
	Case :: struct {
		bucket: string,
		keys:   []string,
		sent:   int,
		want:   Error,
	}
	for cs in ([]Case {
		{"example-bucket", nil, 0, .Invalid_Input},
		{"example-bucket", keys[:1], 1, .None},
		{"example-bucket", keys[:1000], 1, .None},
		{"example-bucket", keys[:], 0, .Limit},
		{"example-bucket", {"k", ""}, 0, .Invalid_Key},
		{"example-bucket", {"k", long}, 0, .Invalid_Key},
		{"example-bucket", {long[:1024]}, 1, .None},
		{"B", {"k"}, 0, .Invalid_Bucket},
	}) {
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, "<DeleteResult>")
		for k in cs.keys { fmt.sbprintf(&b, "<Deleted><Key>%s</Key></Deleted>", k) }
		strings.write_string(&b, "</DeleteResult>")
		s := Script{steps = []Step{ok_step(200, nil, strings.to_string(b))}}
		c := new_client(t, &s, test_config())
		defer client_destroy(&c)
		f := Failure{effect = .Committed}
		defer failure_destroy(&f)
		r, e := delete_objects(&c, cs.bucket, cs.keys, &f)
		defer delete_report_destroy(&r, c.allocator)
		testing.expectf(t, e == cs.want && len(s.captured) == cs.sent, "%d keys: %v, %d requests", len(cs.keys), e, len(s.captured))
		if e == .None {
			testing.expectf(t, len(r.keys) == len(cs.keys) && r.deleted == len(cs.keys), "%d keys: %d deleted", len(cs.keys), r.deleted)
		} else {
			testing.expect(t, r.keys == nil && f.err == e && f.effect == .None && f.attempts == 0)
		}
	}
	// The body must fit the upload limit.
	s := Script{steps = []Step{ok_step(200, nil, "<DeleteResult/>")}}
	cfg := test_config()
	cfg.max_upload_bytes = 65
	c := new_client(t, &s, cfg)
	defer client_destroy(&c)
	_, e := delete_objects(&c, "example-bucket", {"a"})
	testing.expect(t, e == .Limit && len(s.captured) == 0)
}

// Entry is one element of the answer of a made-up server. `a` fails for good, `b` for a time.
@(private = "file")
Entry :: struct {
	key:   int, // of NAMES
	error: bool,
}

@(private = "file")
NAMES := [3]string{"a", "b", "c"}
@(private = "file")
CODES := [3]string{"AccessDenied", "InternalError", "Odd"}

// check_answer makes one call and compares the report with rules written from the design.
@(private = "file")
check_answer :: proc(t: ^testing.T, c: ^Client, s: ^Replies, call: []int, answer: []Entry) -> bool {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "<DeleteResult>")
	for e in answer {
		if e.error {
			fmt.sbprintf(&b, "<Error><Key>%s</Key><Code>%s</Code><Message/></Error>", NAMES[e.key], CODES[e.key])
		} else {
			fmt.sbprintf(&b, "<Deleted><Key>%s</Key></Deleted>", NAMES[e.key])
		}
	}
	strings.write_string(&b, "</DeleteResult>")
	s.sent = 0
	steps := [1]Step{ok_step(200, nil, strings.to_string(b))}
	s.steps = steps[:]
	defer s.steps = nil
	keys: [2]string
	for k, i in call { keys[i] = NAMES[k] }

	f: Failure
	defer failure_destroy(&f)
	r, err := delete_objects(c, "example-bucket", keys[:len(call)], &f)
	defer delete_report_destroy(&r, c.allocator)

	want_err := Error.None
	want_effect := Write_Effect.None
	counts: [Key_Outcome]int
	strangers := 0
	for e in answer {
		asked := false
		for k in call { asked ||= k == e.key }
		if !asked { strangers += 1 }
	}
	ok := len(r.keys) == len(call)
	for k, i in call {
		if !ok { break }
		deleted, failed := false, false
		for e in answer {
			deleted ||= e.key == k && !e.error
			failed ||= e.key == k && e.error
		}
		want := Key_Result{outcome = .Unclear, effect = .Unknown}
		if deleted && !failed { want = {outcome = .Deleted, effect = .Committed} }
		if failed && !deleted {
			want = {outcome = .Failed, effect = .Unknown if k == 1 else .None, code = CODES[k]}
			if want_err == .None { want_err = .Unavailable if k == 1 else .Access_Denied }
		}
		counts[want.outcome] += 1
		want_effect = max(want_effect, want.effect)
		ok &&= r.keys[i] == want
	}
	if want_err == .None && (counts[.Unclear] > 0 || strangers > 0) { want_err = .Invalid_Response }
	ok &&= err == want_err && r.strangers == strangers
	ok &&= r.deleted == counts[.Deleted] && r.failed == counts[.Failed] && r.unclear == counts[.Unclear]
	if err != .None { ok &&= f.err == err && f.status == 200 && f.attempts == 1 && f.effect == want_effect }
	return testing.expectf(t, ok, "call %v, answer %v: got %v and %v", call, answer, err, r.keys)
}

@(test)
test_batch_every_short_answer :: proc(t: ^testing.T) {
	s: Replies
	c := replies_client(t, &s, 1)
	defer client_destroy(&c)
	calls := [][]int{{0}, {0, 1}, {0, 0}, {1, 0}}
	seen := 0
	total := 1
	for n in 0 ..= 4 {
		for number in 0 ..< total {
			answer: [4]Entry
			rest := number
			for i in 0 ..< n {
				answer[i] = {key = rest % 6 / 2, error = rest % 2 == 1}
				rest /= 6
			}
			for call in calls {
				if !check_answer(t, &c, &s, call, answer[:n]) { return }
				seen += 1
			}
		}
		total *= 6
	}
	testing.expect_value(t, seen, 4 * (1 + 6 + 36 + 216 + 1296))
}

@(test)
test_batch_codes :: proc(t: ^testing.T) {
	Case :: struct {
		code:   string,
		want:   Error,
		effect: Write_Effect,
		shown:  string,
	}
	long := strings.repeat("x", 200, context.temp_allocator)
	cases := []Case {
		{"AccessDenied", .Access_Denied, .None, "AccessDenied"},
		{"NoSuchKey", .Not_Found_Object, .None, "NoSuchKey"},
		{"NoSuchBucket", .Not_Found_Bucket, .None, "NoSuchBucket"},
		{"PreconditionFailed", .Precondition_Failed, .None, "PreconditionFailed"},
		{"InternalError", .Unavailable, .Unknown, "InternalError"},
		{"SlowDown", .Unavailable, .Unknown, "SlowDown"},
		{"ServiceUnavailable", .Unavailable, .Unknown, "ServiceUnavailable"},
		{"RequestTimeout", .Unavailable, .Unknown, "RequestTimeout"},
		{"Throttling", .Unavailable, .Unknown, "Throttling"},
		{"ThrottlingException", .Unavailable, .Unknown, "ThrottlingException"},
		{"Odd", .Http_Error, .None, "Odd"},
		{"", .Http_Error, .None, ""},
		{"a b", .Http_Error, .None, ""},
		{long, .Http_Error, .None, ""},
	}
	entry :: "<Error><Key>%s</Key><Code>%s</Code><Message>secret text</Message></Error>"
	for cs in cases {
		testing.expect_value(t, code_error(cs.shown), cs.want)
		for first in cases { // the first key of the call decides, wherever its entry stands
			body := fmt.tprintf("<DeleteResult>" + entry + entry + "</DeleteResult>", "b", cs.code, "a", first.code)
			s := Replies{steps = []Step{ok_step(200, nil, body)}}
			c := replies_client(t, &s, 1)
			defer client_destroy(&c)
			f: Failure
			defer failure_destroy(&f)
			r, e := delete_objects(&c, "example-bucket", {"a", "b"}, &f)
			defer delete_report_destroy(&r, c.allocator)
			testing.expectf(t, e == first.want && f.code == first.shown && s.sent == 1, "%q before %q: %v %q", first.code, cs.code, e, f.code)
			testing.expect(t, f.effect == max(first.effect, cs.effect))
			if !testing.expect_value(t, len(r.keys), 2) { continue }
			testing.expect_value(t, r.keys[0], Key_Result{.Failed, first.effect, first.shown})
			testing.expect_value(t, r.keys[1], Key_Result{.Failed, cs.effect, cs.shown})
		}
	}
	// Two errors for one key: the first is shown, and one temporary error leaves the key open.
	for swapped in ([]bool{false, true}) {
		one, two := "AccessDenied", "InternalError"
		if swapped { one, two = two, one }
		body := fmt.tprintf("<DeleteResult>" + entry + entry + "</DeleteResult>", "a", one, "a", two)
		s := Replies{steps = []Step{ok_step(200, nil, body)}}
		c := replies_client(t, &s, 1)
		defer client_destroy(&c)
		r, _ := delete_objects(&c, "example-bucket", {"a"})
		defer delete_report_destroy(&r, c.allocator)
		testing.expect(t, len(r.keys) == 1 && r.keys[0] == Key_Result{.Failed, .Unknown, one})
	}
}

@(test)
test_batch_after_a_lost_answer :: proc(t: ^testing.T) {
	denied := "<DeleteResult><Error><Key>a</Key><Code>AccessDenied</Code><Message/></Error><Error><Key>b</Key><Code>AccessDenied</Code><Message/></Error></DeleteResult>"
	gone := "<DeleteResult><Deleted><Key>a</Key></Deleted><Deleted><Key>b</Key></Deleted></DeleteResult>"
	Case :: struct {
		first:  Step,
		second: string,
		want:   Error,
		effect: Write_Effect,
	}
	for cs in ([]Case {
		{lost_step(.Truncated, .Head), denied, .Access_Denied, .Unknown},
		{lost_step(.Truncated, .Body, 200), denied, .Access_Denied, .Unknown},
		{lost_step(.Connect, .Dial), denied, .Access_Denied, .None},
		{lost_step(.Truncated, .Head), gone, .None, .Committed},
	}) {
		s := Replies{steps = []Step{cs.first, ok_step(200, nil, cs.second)}}
		c := replies_client(t, &s, 1)
		defer client_destroy(&c)
		f: Failure
		defer failure_destroy(&f)
		r, e := delete_objects(&c, "example-bucket", {"a", "b"}, &f)
		defer delete_report_destroy(&r, c.allocator)
		testing.expect(t, e == cs.want && s.sent == 2 && len(r.keys) == 2)
		for line in r.keys { testing.expect_value(t, line.effect, cs.effect) }
		if e != .None { testing.expect(t, f.effect == cs.effect && f.attempts == 2 && f.retries == 1) }
	}
}

@(test)
test_batch_allocation_sweep :: proc(t: ^testing.T) {
	gone := "<DeleteResult><Deleted><Key>a</Key></Deleted><Deleted><Key>b</Key></Deleted><Deleted><Key>c</Key></Deleted></DeleteResult>"
	late := ok_step(200, nil, embedded_error("InternalError"))
	sweep(t, "batch", {ok_step(200, nil, gone)}, true)
	sweep(t, "batch with a repeat", {late, ok_step(200, nil, gone)}, true)
}
