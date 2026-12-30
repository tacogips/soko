#+test
package s3

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "../../vendor/odin-http-client/odin/http"
import "../s3xml"
import "../sigv4"
import "../testdir"

// Scripted-transport tests of the orchestration layer. The fake transport
// replaces only the socket: it still runs the production gate (`decide`) the
// way ../http does, so ranges, validators and sinks are exercised for real.

TEST_TOKEN :: "opaque/+=="

Step :: struct {
	status: int,
	fields: []http.Field,
	body:   string,
	fail:   http.Error,
	phase:  Maybe(http.Phase), // of a failure; nil is Handshake, so nothing was sent
}

Captured :: struct {
	method: http.Method,
	uri:    string,
	fields: []http.Field,
	body:   []u8,
	limits: http.Limits,
}

Script :: struct {
	steps:    []Step,
	on_call:  proc(s: ^Script, n: int), // runs after capture, before the reply
	dir:      string, // scratch directory for on_call
	client:   ^Client, // borrowed, for on_call
	next:     int,
	captured: [dynamic]Captured,
	sleeps:   [dynamic]u64,
	clocks:   []i64,
	clock_at: int,
	clock_calls: int,
	clock_fail_at: int, // this reading fails, counted from one; zero never
}

@(private)
script_clock :: proc(user: rawptr) -> (i64, bool) {
	s := (^Script)(user)
	s.clock_calls += 1
	if s.clock_calls == s.clock_fail_at { return 0, false }
	if len(s.clocks) == 0 { return 1767225600, true }
	i := min(s.clock_at, len(s.clocks) - 1)
	s.clock_at += 1
	return s.clocks[i], true
}

@(private)
script_sleep :: proc(user: rawptr, ms: u64) {
	s := (^Script)(user)
	if cap(s.sleeps) == 0 {s.sleeps = make([dynamic]u64, 0, 8, context.temp_allocator)}
	append(&s.sleeps, ms)
}

@(private)
script_transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	s := (^Script)(user)
	ta := context.temp_allocator
	cap := Captured{method = req.method, uri = strings.clone(req.uri, ta), limits = req.limits}
	cap.fields = make([]http.Field, len(req.headers), ta)
	for f, i in req.headers { cap.fields[i] = http.Field{strings.clone(f.name, ta), strings.clone(f.value, ta)} }
	if b, ok := req.source.([]u8); ok {
		cap.body = make([]u8, len(b), ta)
		copy(cap.body, b)
	} else if region, is_file := req.source.(http.File_Region); is_file {
		cap.body = make([]u8, int(region.length), ta)
		at := 0
		for at < len(cap.body) {
			rest := cap.body[at:]
			n := sys_pread(region.fd, raw_data(rest), uint(len(rest)), i64(region.offset) + i64(at))
			if n <= 0 { return {}, http.Failure{err = .File_Io, phase = .Send} }
			at += n
		}
	}
	if len(s.captured) == 0 {s.captured = make([dynamic]Captured, 0, 8, ta)}
	append(&s.captured, cap)
	if s.on_call != nil { s.on_call(s, s.next) }

	step := s.steps[min(s.next, len(s.steps) - 1)]
	s.next += 1
	if step.fail != .None { return {}, http.Failure{err = step.fail, phase = step.phase.? or_else .Handshake, status = step.status} }

	head := http.Head{status = step.status}
	head.raw = make([]u8, 1, allocator)
	head.fields = make([]http.Field, len(step.fields), allocator)
	for f, i in step.fields { head.fields[i] = f }

	dec := http.Decision{action = .Memory, limit = http.DEFAULT_ERROR_CAP}
	if req.decide != nil { dec = req.decide(req.user, &head) }
	if dec.action == .Reject {
		http.head_destroy(&head, allocator)
		return {}, http.Failure{err = .Head_Rejected, phase = .Head, status = step.status}
	}
	body := transmute([]u8)step.body
	if req.method == .HEAD { body = nil }
	if e, has := dec.expected.?; has && e != u64(len(body)) {
		http.head_destroy(&head, allocator)
		return {}, http.Failure{err = .Length_Mismatch, phase = .Head, status = step.status}
	}
	if u64(len(body)) > dec.limit {
		http.head_destroy(&head, allocator)
		return {}, http.Failure{err = .Limit, phase = .Body, status = step.status}
	}
	resp := http.Response{head = head, count = u64(len(body)), allocator = allocator}
	if dec.action == .File {
		if len(body) > 0 && sys_write(i32(dec.region.fd), raw_data(body), uint(len(body))) != len(body) {
			http.head_destroy(&head, allocator)
			return {}, http.Failure{err = .File_Io, phase = .Body}
		}
	} else if len(body) > 0 {
		resp.body = make([]u8, len(body), allocator)
		copy(resp.body, body)
	}
	return resp, {}
}

@(private)
test_config :: proc() -> Config {
	cfg := default_config()
	cfg.endpoint = "http://127.0.0.1:9"
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.credentials = Credentials{"EXAMPLE", "fixture-only", TEST_TOKEN}
	return cfg
}

@(private)
new_client :: proc(t: ^testing.T, s: ^Script, cfg: Config) -> Client {
	c: Client
	hooks := Hooks{user = s, clock = script_clock, sleep = script_sleep, transport = script_transport}
	e := client_init(&c, cfg, hooks, context.allocator)
	testing.expect_value(t, e, Error.None)
	return c
}

@(private)
field_of :: proc(f: []http.Field, name: string) -> string {
	for x in f { if strings.equal_fold(x.name, name) { return x.value } }
	return ""
}

@(private = "file")
fields_count :: proc(f: []http.Field, name: string) -> int {
	n := 0
	for x in f { if strings.equal_fold(x.name, name) { n += 1 } }
	return n
}

@(private)
ok_step :: proc(status: int, fields: []http.Field = nil, body: string = "") -> Step {
	return Step{status = status, fields = fields, body = body}
}

// ---------------------------------------------------------------- init

@(test)
test_client_init_policy :: proc(t: ^testing.T) {
	c: Client
	cfg := test_config()
	cfg.credentials = {}
	testing.expect_value(t, client_init(&c, cfg), Error.Invalid_Credentials) // never downgrade silently
	cfg = test_config()
	cfg.auth = .Anonymous
	testing.expect_value(t, client_init(&c, cfg), Error.Invalid_Credentials) // creds with anonymous
	cfg.credentials = {}
	testing.expect_value(t, client_init(&c, cfg), Error.None)
	client_destroy(&c)
	cfg = test_config()
	cfg.allow_plain_http = false
	testing.expect_value(t, client_init(&c, cfg), Error.Plain_Http_Not_Allowed)
	cfg = test_config()
	cfg.region = ""
	testing.expect_value(t, client_init(&c, cfg), Error.Invalid_Region)
	cfg = test_config()
	cfg.credentials.session_token = ""
	testing.expect_value(t, client_init(&c, cfg), Error.Invalid_Credentials)
	cfg = test_config()
	cfg.credentials.access_key_id = "bad id"
	testing.expect(t, client_init(&c, cfg) != .None)
	cfg = test_config()
	cfg.addressing = .Virtual_Host // IP literal endpoint
	testing.expect_value(t, client_init(&c, cfg), Error.Invalid_Endpoint)
	cfg = test_config()
	cfg.endpoint = "http://127.0.0.1:9?"
	testing.expect_value(t, client_init(&c, cfg), Error.Invalid_Endpoint)
}

// ---------------------------------------------------------------- signed heads

@(test)
test_head_bucket_signed :: proc(t: ^testing.T) {
	s := Script{steps = []Step{ok_step(200)}}
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)
	testing.expect_value(t, head_bucket(&c, "example-bucket"), Error.None)
	testing.expect_value(t, len(s.captured), 1)
	r := s.captured[0]
	testing.expect_value(t, r.method, http.Method.HEAD)
	testing.expect_value(t, r.uri, "http://127.0.0.1:9/example-bucket")
	testing.expect_value(t, fields_count(r.fields, "host"), 1)
	testing.expect_value(t, field_of(r.fields, "host"), "127.0.0.1:9")
	testing.expect_value(t, field_of(r.fields, "x-amz-security-token"), TEST_TOKEN)
	testing.expect_value(t, field_of(r.fields, "x-amz-content-sha256"), EMPTY_SHA256_HEX)
	testing.expect(t, strings.has_prefix(field_of(r.fields, "authorization"), "AWS4-HMAC-SHA256 Credential=EXAMPLE/20260101/ap-northeast-1/s3/aws4_request"))
}

@(test)
test_capability_denied_sends_nothing :: proc(t: ^testing.T) {
	cfg := test_config()
	cfg.capabilities = Capabilities{.Read}
	s := Script{steps = []Step{ok_step(200)}}
	c := new_client(t, &s, cfg)
	defer client_destroy(&c)
	f: Failure
	defer failure_destroy(&f)
	testing.expect_value(t, delete_object(&c, "example-bucket", "k", &f), Error.Policy_Denied)
	_, pe := put_object_bytes(&c, "example-bucket", "k", []u8{1}, "", &f)
	testing.expect_value(t, pe, Error.Policy_Denied)
	_, le := list_all(&c, "example-bucket", {}, &f)
	testing.expect_value(t, le, Error.Policy_Denied)
	// A file upload must not even open the source when write is denied.
	_, fe := put_object_file(&c, "example-bucket", "k", "/definitely/not/there", "", &f)
	testing.expect_value(t, fe, Error.Policy_Denied)
	testing.expect_value(t, len(s.captured), 0)
	testing.expect_value(t, head_bucket(&c, "example-bucket"), Error.None) // read still allowed
}

@(test)
test_invalid_inputs_send_nothing :: proc(t: ^testing.T) {
	s := Script{steps = []Step{ok_step(200)}}
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)
	testing.expect_value(t, head_bucket(&c, "AB"), Error.Invalid_Bucket)
	_, e := head_object(&c, "example-bucket", "")
	testing.expect_value(t, e, Error.Invalid_Key)
	_, e = head_object(&c, "example-bucket", "k", "not-an-etag")
	testing.expect_value(t, e, Error.Invalid_Header)
	testing.expect_value(t, len(s.captured), 0)
}

// ---------------------------------------------------------------- retry

@(test)
test_retry_fresh_signature_across_midnight :: proc(t: ^testing.T) {
	s := Script{steps = []Step{ok_step(503), ok_step(200)}, clocks = []i64{86399, 86401}}
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)
	testing.expect_value(t, head_bucket(&c, "example-bucket"), Error.None)
	testing.expect_value(t, len(s.captured), 2)
	d0 := field_of(s.captured[0].fields, "x-amz-date")
	d1 := field_of(s.captured[1].fields, "x-amz-date")
	testing.expect_value(t, d0, "19700101T235959Z")
	testing.expect_value(t, d1, "19700102T000001Z")
	testing.expect(t, field_of(s.captured[0].fields, "authorization") != field_of(s.captured[1].fields, "authorization"))
	testing.expect_value(t, len(s.sleeps), 1)
	testing.expect_value(t, s.sleeps[0], u64(50))
}

@(test)
test_retry_exhaustion_and_non_retryable :: proc(t: ^testing.T) {
	{
		cfg := test_config()
		cfg.retries = 2
		s := Script{steps = []Step{ok_step(503)}}
		c := new_client(t, &s, cfg)
		defer client_destroy(&c)
		f: Failure
		defer failure_destroy(&f)
		testing.expect_value(t, head_bucket(&c, "example-bucket", &f), Error.Unavailable)
		testing.expect_value(t, len(s.captured), 3)
		testing.expect_value(t, f.attempts, 3)
		testing.expect_value(t, f.status, 503)
		testing.expect_value(t, len(s.sleeps), 2)
		testing.expect(t, s.sleeps[0] == 50 && s.sleeps[1] == 100)
	}
	{
		cfg := test_config()
		cfg.retries = 0
		s := Script{steps = []Step{ok_step(503)}}
		c := new_client(t, &s, cfg)
		defer client_destroy(&c)
		testing.expect_value(t, head_bucket(&c, "example-bucket"), Error.Unavailable)
		testing.expect_value(t, len(s.captured), 1)
	}
	cases := []struct{ step: Step, want: Error }{
		{ok_step(412), .Precondition_Failed},
		{ok_step(301, []http.Field{{"Location", "http://elsewhere.test/"}}), .Redirect_Refused},
		{ok_step(307), .Redirect_Refused},
		{ok_step(403), .Access_Denied},
		{ok_step(404), .Not_Found_Bucket},
		{Step{fail = .Tls_Validation}, .Tls_Validation},
		{Step{fail = .Policy_Denied}, .Plain_Http_Not_Allowed},
		{Step{fail = .Invalid_Framing}, .Invalid_Response},
	}
	for cs in cases {
		s := Script{steps = []Step{cs.step, ok_step(200)}}
		c := new_client(t, &s, test_config())
		testing.expect_value(t, head_bucket(&c, "example-bucket"), cs.want)
		testing.expectf(t, len(s.captured) == 1, "%v must not be retried", cs.want)
		client_destroy(&c)
	}
	// Transport faults and coded errors are retried.
	{
		slow := `<Error><Code>SlowDown</Code><Message>x</Message></Error>`
		s := Script{steps = []Step{Step{fail = .Timeout}, ok_step(400, nil, slow), ok_step(200)}}
		c := new_client(t, &s, test_config())
		defer client_destroy(&c)
		// GET carries a decodable error document, so the coded SlowDown is seen.
		_, e := get_object_bytes(&c, "example-bucket", "k")
		testing.expect_value(t, e, Error.None)
		testing.expect_value(t, len(s.captured), 3)
		testing.expect(t, len(s.sleeps) == 2 && s.sleeps[0] == 50 && s.sleeps[1] == 100)
	}
}

// ---------------------------------------------------------------- PUT / GET / DELETE

@(test)
test_put_get_delete_bytes :: proc(t: ^testing.T) {
	key := "東 &+"
	etag := []http.Field{{"ETag", "\"test\""}}
	s := Script{steps = []Step{ok_step(200, etag), ok_step(200, etag), ok_step(204)}}
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)

	data := []u8{0x00, 0xff}
	p, e := put_object_bytes(&c, "example-bucket", key, data)
	testing.expect_value(t, e, Error.None)
	defer put_result_destroy(&p, c.allocator)
	want := sigv4.digest_hex(sigv4.sha256(data))
	testing.expect_value(t, string(p.sha256[:]), string(want[:]))
	testing.expect(t, p.has_etag && p.etag == "test" && p.size == 2)
	r := s.captured[0]
	testing.expect_value(t, r.method, http.Method.PUT)
	testing.expect_value(t, r.uri, "http://127.0.0.1:9/example-bucket/%E6%9D%B1%20%26%2B")
	testing.expect_value(t, field_of(r.fields, "x-amz-content-sha256"), string(want[:]))
	testing.expect_value(t, field_of(r.fields, "content-type"), DEFAULT_OCTET_STREAM)
	testing.expect_value(t, len(r.body), 2)

	// Empty body signs the empty digest.
	p2, e2 := put_object_bytes(&c, "example-bucket", "a", nil)
	testing.expect_value(t, e2, Error.None)
	defer put_result_destroy(&p2, c.allocator)
	testing.expect_value(t, field_of(s.captured[1].fields, "x-amz-content-sha256"), EMPTY_SHA256_HEX)

	testing.expect_value(t, delete_object(&c, "example-bucket", key), Error.None)
	testing.expect_value(t, s.captured[2].method, http.Method.DELETE)
}

@(test)
test_put_limits :: proc(t: ^testing.T) {
	cfg := test_config()
	cfg.max_upload_bytes = 4
	s := Script{steps = []Step{ok_step(200)}}
	c := new_client(t, &s, cfg)
	defer client_destroy(&c)
	_, e := put_object_bytes(&c, "example-bucket", "k", []u8{1, 2, 3, 4})
	testing.expect_value(t, e, Error.None)
	_, e = put_object_bytes(&c, "example-bucket", "k", []u8{1, 2, 3, 4, 5})
	testing.expect_value(t, e, Error.Limit)
	testing.expect_value(t, len(s.captured), 1)
	// Absent or unparseable PUT ETag is tolerated.
	s2 := Script{steps = []Step{ok_step(200, []http.Field{{"ETag", "junk"}})}}
	c2 := new_client(t, &s2, test_config())
	defer client_destroy(&c2)
	p, e2 := put_object_bytes(&c2, "example-bucket", "k", nil)
	testing.expect(t, e2 == .None && !p.has_etag)
}

@(test)
test_head_object_and_missing :: proc(t: ^testing.T) {
	hdr := []http.Field{
		{"Content-Length", "2"}, {"ETag", "\"test\""}, {"Content-Type", "application/octet-stream"},
		{"Last-Modified", "Thu, 01 Jan 2026 00:00:00 GMT"},
	}
	notfound := `<Error><Code>NoSuchKey</Code><Message>fixture-only opaque/+==</Message><RequestId>r1</RequestId></Error>`
	s := Script{steps = []Step{ok_step(200, hdr), ok_step(304), ok_step(404, []http.Field{{"x-amz-request-id", "rid-9"}}, notfound)}}
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)
	m, e := head_object(&c, "example-bucket", "k")
	testing.expect_value(t, e, Error.None)
	testing.expect(t, m.has_length && m.length == 2 && m.etag == "test" && m.modified_unix == 1767225600)
	object_meta_destroy(&m, c.allocator)

	_, e = head_object(&c, "example-bucket", "k", "\"test\"")
	testing.expect_value(t, e, Error.Not_Modified)
	testing.expect_value(t, field_of(s.captured[1].fields, "if-none-match"), "\"test\"")

	f: Failure
	defer failure_destroy(&f)
	_, ge := get_object_bytes(&c, "example-bucket", "k", {}, &f)
	testing.expect_value(t, ge, Error.Not_Found_Object)
	testing.expect_value(t, f.status, 404)
	testing.expect_value(t, f.code, "NoSuchKey")
	testing.expect_value(t, f.request_id, "rid-9")
}

@(test)
test_get_ranges :: proc(t: ^testing.T) {
	good := []http.Field{{"Content-Range", "bytes 0-1/2"}, {"Content-Length", "2"}, {"ETag", "\"test\""}}
	s := Script{steps = []Step{
		ok_step(206, good, "ab"),
		ok_step(200, []http.Field{{"Content-Length", "2"}}, "ab"), // Range ignored
		ok_step(206, []http.Field{{"Content-Range", "bytes 0-1/2"}, {"Content-Range", "bytes 0-1/2"}}, "ab"),
		ok_step(206, []http.Field{{"Content-Range", "bytes 0-0/2"}}, "a"), // wrong bounds
		ok_step(206, []http.Field{{"Content-Length", "1"}}, "a"), // unsolicited 206
		ok_step(200, []http.Field{{"Content-Length", "2"}, {"ETag", "\"test\""}}, "ab"),
	}}
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)
	opts := Get_Options{range = Range_Spec{kind = .Closed, first = 0, last = 1}}
	r, e := get_object_bytes(&c, "example-bucket", "k", opts)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, string(r.data), "ab")
	testing.expect_value(t, r.meta.status, 206)
	testing.expect_value(t, field_of(s.captured[0].fields, "range"), "bytes=0-1")
	get_result_destroy(&r, c.allocator)

	for i in 0 ..< 3 {
		_, e = get_object_bytes(&c, "example-bucket", "k", opts)
		testing.expectf(t, e == .Invalid_Response, "bad range response %d: %v", i, e)
	}
	_, e = get_object_bytes(&c, "example-bucket", "k")
	testing.expect_value(t, e, Error.Invalid_Response) // 206 without Range

	// Pinned strong ETag: matching succeeds and sends If-Match.
	r, e = get_object_bytes(&c, "example-bucket", "k", Get_Options{if_match = "\"test\""})
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, field_of(s.captured[5].fields, "if-match"), "\"test\"")
	get_result_destroy(&r, c.allocator)

	// Weak tags cannot pin.
	_, e = get_object_bytes(&c, "example-bucket", "k", Get_Options{if_match = "W/\"test\""})
	testing.expect_value(t, e, Error.Invalid_Header)
}

// ---------------------------------------------------------------- list

@(private = "file")
page_xml :: proc(key, token: string, truncated: bool, size: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>example-bucket</Name><Prefix></Prefix><KeyCount>1</KeyCount><MaxKeys>1000</MaxKeys>`)
	strings.write_string(&b, truncated ? "<IsTruncated>true</IsTruncated>" : "<IsTruncated>false</IsTruncated>")
	if len(token) > 0 {
		strings.write_string(&b, "<NextContinuationToken>")
		strings.write_string(&b, token)
		strings.write_string(&b, "</NextContinuationToken>")
	}
	strings.write_string(&b, "<Contents><Key>")
	strings.write_string(&b, key)
	strings.write_string(&b, "</Key><Size>")
	strings.write_int(&b, size)
	strings.write_string(&b, `</Size><LastModified>2026-01-01T00:00:00Z</LastModified><ETag>"test"</ETag></Contents></ListBucketResult>`)
	return strings.to_string(b)
}

@(test)
test_list_opaque_encoded_tokens :: proc(t: ^testing.T) {
	cases := []struct { token, encoding, query: string }{
		{"%2F", "", "%252F"},
		{"%252F", "<EncodingType>url</EncodingType>", "%252F"},
		{"%2F", "<EncodingType>url</EncodingType>", "%2F"},
	}
	for tc in cases {
		first, _ := strings.replace_all(page_xml("a", tc.token, true, 0), "</ListBucketResult>", strings.concatenate({tc.encoding, "</ListBucketResult>"}, context.temp_allocator), context.temp_allocator)
		s := Script{steps = []Step{ok_step(200, nil, first), ok_step(200, nil, page_xml("b", "", false, 0))}}
		c := new_client(t, &s, test_config())
		l, e := list_all(&c, "example-bucket")
		testing.expect_value(t, e, Error.None)
		testing.expect_value(t, len(s.captured), 2)
		if len(s.captured) == 2 {
			expected := strings.concatenate({"http://127.0.0.1:9/example-bucket?list-type=2&continuation-token=", tc.query, "&max-keys=1000"}, context.temp_allocator)
			testing.expect_value(t, s.captured[1].uri, expected)
		}
		listing_destroy(&l, c.allocator)
		client_destroy(&c)
	}
}

@(test)
test_list_entry_budget_cleanup :: proc(t: ^testing.T) {
	// Both object entries and common prefixes consume the shared entry budget.
	for common in ([]bool{false, true}) {
		second := page_xml("b", "", false, 0)
		if common {
			second = `<ListBucketResult><Name>example-bucket</Name><MaxKeys>1000</MaxKeys><IsTruncated>false</IsTruncated><CommonPrefixes><Prefix>b/</Prefix></CommonPrefixes></ListBucketResult>`
		}
		for limit in ([]int{1, 2}) {
			cfg := test_config()
			cfg.max_entries = limit
			s := Script{steps = []Step{ok_step(200, nil, page_xml("a", "A", true, 0)), ok_step(200, nil, second)}}
			c := new_client(t, &s, cfg)
			l, e := list_all(&c, "example-bucket")
			if limit == 1 {
				testing.expect_value(t, e, Error.Page_Budget)
				testing.expect_value(t, l.pages, 0)
				testing.expect_value(t, len(l.objects), 0)
			} else {
				testing.expect_value(t, e, Error.None)
				testing.expect_value(t, l.pages, 2)
			}
			testing.expect_value(t, len(s.captured), 2)
			listing_destroy(&l, c.allocator)
			client_destroy(&c)
		}
	}
}

@(test)
test_list_two_pages :: proc(t: ^testing.T) {
	s := Script{steps = []Step{
		ok_step(200, nil, page_xml("a", "page+/=&amp;", true, 0)),
		ok_step(200, nil, page_xml("東 &amp;+", "", false, 2)),
	}}
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)
	l, e := list_all(&c, "example-bucket")
	testing.expect_value(t, e, Error.None)
	defer listing_destroy(&l, c.allocator)
	testing.expect_value(t, len(l.objects), 2)
	testing.expect_value(t, l.pages, 2)
	testing.expect_value(t, l.objects[0].key, "a")
	testing.expect_value(t, l.objects[1].key, "東 &+")
	testing.expect_value(t, l.objects[1].size, u64(2))
	testing.expect_value(t, s.captured[0].uri, "http://127.0.0.1:9/example-bucket?list-type=2&max-keys=1000")
	testing.expect_value(t, s.captured[1].uri, "http://127.0.0.1:9/example-bucket?list-type=2&continuation-token=page%2B%2F%3D%26&max-keys=1000")
}

@(test)
test_list_prefix_and_failures :: proc(t: ^testing.T) {
	{
		s := Script{steps = []Step{ok_step(200, nil, page_xml("documents/h/x", "", false, 1))}}
		c := new_client(t, &s, test_config())
		defer client_destroy(&c)
		l, e := list_all(&c, "example-bucket", List_Options{prefix = "documents/h/", delimiter = "/"})
		testing.expect_value(t, e, Error.None)
		listing_destroy(&l, c.allocator)
		testing.expect_value(t, s.captured[0].uri, "http://127.0.0.1:9/example-bucket?list-type=2&prefix=documents%2Fh%2F&delimiter=%2F&max-keys=1000")
	}
	{
		// A -> A cycle.
		s := Script{steps = []Step{ok_step(200, nil, page_xml("a", "A", true, 0))}}
		c := new_client(t, &s, test_config())
		defer client_destroy(&c)
		_, e := list_all(&c, "example-bucket")
		testing.expect_value(t, e, Error.Page_Cycle)
		testing.expect_value(t, len(s.captured), 2)
	}
	{
		// Truncated without a token must not be reported complete.
		s := Script{steps = []Step{ok_step(200, nil, page_xml("a", "", true, 0))}}
		c := new_client(t, &s, test_config())
		defer client_destroy(&c)
		_, e := list_all(&c, "example-bucket")
		testing.expect_value(t, e, Error.Page_Missing_Token)
	}
	{
		// Page budget: unique tokens forever stop at the configured count.
		cfg := test_config()
		cfg.max_pages = 3
		toks := []string{"t1", "t2", "t3", "t4"}
		steps := make([]Step, 4, context.temp_allocator)
		for tk, i in toks { steps[i] = ok_step(200, nil, page_xml("a", tk, true, 0)) }
		s := Script{steps = steps}
		c := new_client(t, &s, cfg)
		defer client_destroy(&c)
		_, e := list_all(&c, "example-bucket")
		testing.expect_value(t, e, Error.Page_Budget)
		testing.expect_value(t, len(s.captured), 3)
	}
	{
		// A root Error on HTTP 200 is not a list.
		s := Script{steps = []Step{ok_step(200, nil, `<Error><Code>AccessDenied</Code></Error>`)}}
		c := new_client(t, &s, test_config())
		defer client_destroy(&c)
		_, e := list_all(&c, "example-bucket")
		testing.expect_value(t, e, Error.Http_Error)
	}
	{
		// Malformed page.
		s := Script{steps = []Step{ok_step(200, nil, `<ListBucketResult>`)}}
		c := new_client(t, &s, test_config())
		defer client_destroy(&c)
		_, e := list_all(&c, "example-bucket")
		testing.expect_value(t, e, Error.Invalid_Response)
	}
	_ = s3xml.MAX_DEPTH
}

// ---------------------------------------------------------------- files

test_dir :: proc() -> string {
	return strings.concatenate({testdir.root(), "/s3/test-files"}, context.temp_allocator)
}

@(private)
fresh_dir :: proc(name: string) -> string {
	dir := strings.concatenate({test_dir(), "/", name}, context.temp_allocator)
	os.remove_all(dir)
	os.make_directory_all(dir)
	return dir
}

@(private)
dir_count :: proc(dir: string) -> int {
	infos, err := os.read_directory_by_path(dir, -1, context.temp_allocator)
	if err != nil { return -1 }
	return len(infos)
}

@(test)
test_download_file_whole_and_range :: proc(t: ^testing.T) {
	dir := fresh_dir("download")
	dest := strings.concatenate({dir, "/sub/dir/out.bin"}, context.temp_allocator)
	head := []http.Field{{"Content-Length", "5"}, {"ETag", "\"v1\""}, {"Last-Modified", "Thu, 01 Jan 2026 00:00:00 GMT"}}
	s := Script{steps = []Step{
		ok_step(200, head),
		ok_step(200, []http.Field{{"Content-Length", "5"}, {"ETag", "\"v1\""}}, "hello"),
		ok_step(200, head),
		ok_step(206, []http.Field{{"Content-Range", "bytes 1-3/5"}, {"Content-Length", "3"}, {"ETag", "\"v1\""}}, "ell"),
	}}
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)

	r, e := download_file(&c, "example-bucket", "k", dest)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, r.downloaded, u64(5))
	testing.expect(t, r.meta.etag == "v1" && r.meta.length == 5)
	download_result_destroy(&r, c.allocator)
	data, rerr := os.read_entire_file(dest, context.temp_allocator)
	testing.expect(t, rerr == nil && string(data) == "hello")
	testing.expect_value(t, field_of(s.captured[1].fields, "if-match"), "\"v1\"")
	testing.expect_value(t, fields_count(s.captured[1].fields, "range"), 0)
	// Only the destination remains in its directory.
	testing.expect_value(t, dir_count(strings.concatenate({dir, "/sub/dir"}, context.temp_allocator)), 1)

	// Resolved suffix range replaces the destination atomically.
	r, e = download_file(&c, "example-bucket", "k", dest, Download_Options{range = Range_Spec{kind = .Closed, first = 1, last = 3}})
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, r.downloaded, u64(3))
	download_result_destroy(&r, c.allocator)
	data, _ = os.read_entire_file(dest, context.temp_allocator)
	testing.expect_value(t, string(data), "ell")
	testing.expect_value(t, field_of(s.captured[3].fields, "range"), "bytes=1-3")
}

@(test)
test_download_failures_keep_destination :: proc(t: ^testing.T) {
	dir := fresh_dir("download-fail")
	dest := strings.concatenate({dir, "/out.bin"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(dest, transmute([]byte)string("old")) == nil)
	head := []http.Field{{"Content-Length", "5"}, {"ETag", "\"v1\""}}

	run_case :: proc(t: ^testing.T, dir, dest: string, steps: []Step, opts: Download_Options, want: Error) {
		s := Script{steps = steps}
		c := new_client(t, &s, test_config())
		defer client_destroy(&c)
		f: Failure
		defer failure_destroy(&f)
		_, e := download_file(&c, "example-bucket", "k", dest, opts, &f)
		testing.expectf(t, e == want, "want %v got %v", want, e)
		data, _ := os.read_entire_file(dest, context.temp_allocator)
		testing.expect_value(t, string(data), "old")
		testing.expect_value(t, dir_count(dir), 1)
		testing.expect(t, !f.cleanup_failed)
	}
	// Validator changed between HEAD and GET.
	run_case(t, dir, dest, []Step{ok_step(200, head), ok_step(200, []http.Field{{"Content-Length", "5"}, {"ETag", "\"v2\""}}, "hello")}, {}, .Precondition_Failed)
	// Precondition failed on the GET itself.
	run_case(t, dir, dest, []Step{ok_step(200, head), ok_step(412)}, {}, .Precondition_Failed)
	// Short body.
	run_case(t, dir, dest, []Step{ok_step(200, head), ok_step(200, []http.Field{{"ETag", "\"v1\""}}, "hel")}, {}, .Invalid_Response)
	// Weak HEAD tag cannot pin.
	run_case(t, dir, dest, []Step{ok_step(200, []http.Field{{"Content-Length", "5"}, {"ETag", "W/\"v1\""}})}, {}, .Invalid_Response)
	// No length on HEAD.
	run_case(t, dir, dest, []Step{ok_step(200, []http.Field{{"ETag", "\"v1\""}})}, {}, .Invalid_Response)
	// Unsatisfiable range is known before staging.
	run_case(t, dir, dest, []Step{ok_step(200, head)}, Download_Options{range = Range_Spec{kind = .Open, first = 9}}, .Invalid_Range)
	// 304 leaves no stage.
	run_case(t, dir, dest, []Step{ok_step(304)}, Download_Options{if_none_match = "\"v1\""}, .Not_Modified)
	// Size cap.
	run_case(t, dir, dest, []Step{ok_step(200, head)}, Download_Options{max_bytes = 4}, .Limit)
	// Mid-body disconnect is retried then reported; the failed stage is discarded.
	run_case(t, dir, dest, []Step{ok_step(200, head), Step{fail = .Truncated}, Step{fail = .Truncated}, Step{fail = .Truncated}, Step{fail = .Truncated}}, {}, .Unavailable)
}

@(test)
test_download_retry_replaces_stage :: proc(t: ^testing.T) {
	dir := fresh_dir("download-retry")
	dest := strings.concatenate({dir, "/out.bin"}, context.temp_allocator)
	head := []http.Field{{"Content-Length", "2"}, {"ETag", "\"v1\""}}
	s := Script{steps = []Step{
		ok_step(200, head), ok_step(503), ok_step(200, []http.Field{{"ETag", "\"v1\""}}, "ok"),
	}}
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)
	r, e := download_file(&c, "example-bucket", "k", dest)
	testing.expect_value(t, e, Error.None)
	download_result_destroy(&r, c.allocator)
	data, _ := os.read_entire_file(dest, context.temp_allocator)
	testing.expect_value(t, string(data), "ok")
	testing.expect_value(t, dir_count(dir), 1)
	testing.expect_value(t, len(s.captured), 3)
}

@(test)
test_upload_file_snapshot :: proc(t: ^testing.T) {
	dir := fresh_dir("upload")
	src := strings.concatenate({dir, "/src.bin"}, context.temp_allocator)
	big := make([]u8, SCRATCH_BYTES * 2 + 17, context.temp_allocator)
	for i in 0 ..< len(big) { big[i] = u8(i * 7 + 3) }
	testing.expect(t, os.write_entire_file(src, big) == nil)

	cfg := test_config()
	cfg.scratch_dir = dir
	s := Script{steps = []Step{ok_step(200, []http.Field{{"ETag", "\"test\""}})}}
	c := new_client(t, &s, cfg)
	defer client_destroy(&c)
	p, e := put_object_file(&c, "example-bucket", "big", src)
	testing.expect_value(t, e, Error.None)
	defer put_result_destroy(&p, c.allocator)
	want := sigv4.digest_hex(sigv4.sha256(big))
	testing.expect_value(t, p.size, u64(len(big)))
	testing.expect_value(t, string(p.sha256[:]), string(want[:]))
	testing.expect_value(t, field_of(s.captured[0].fields, "x-amz-content-sha256"), string(want[:]))
	// The snapshot is anonymous: only the source remains.
	testing.expect_value(t, dir_count(dir), 1)

	// Limits are checked before any send.
	cfg.max_upload_bytes = u64(len(big)) - 1
	s2 := Script{steps = []Step{ok_step(200)}}
	c2 := new_client(t, &s2, cfg)
	defer client_destroy(&c2)
	_, e = put_object_file(&c2, "example-bucket", "big", src)
	testing.expect_value(t, e, Error.Limit)
	_, e = put_object_file(&c2, "example-bucket", "big", strings.concatenate({dir, "/missing"}, context.temp_allocator))
	testing.expect_value(t, e, Error.File_Io)
	_, e = put_object_file(&c2, "example-bucket", "big", dir) // not a regular file
	testing.expect_value(t, e, Error.File_Io)
	testing.expect_value(t, len(s2.captured), 0)
	testing.expect_value(t, dir_count(dir), 1)
}

// ================================================================ round 2

// ---------------------------------------------------------------- config

@(test)
test_capability_defaults :: proc(t: ^testing.T) {
	// An absent set selects everything; default_config says so explicitly.
	dc, dc_set := default_config().capabilities.?
	testing.expect(t, dc_set && dc == ALL_CAPABILITIES)
	c: Client
	cfg := test_config()
	cfg.capabilities = nil
	testing.expect_value(t, client_init(&c, cfg), Error.None)
	testing.expect_value(t, c.caps, ALL_CAPABILITIES)
	client_destroy(&c)

	// An explicit empty set is deny-all and is never promoted.
	cfg.capabilities = Capabilities{}
	s := Script{steps = []Step{ok_step(200)}}
	c = new_client(t, &s, cfg)
	defer client_destroy(&c)
	testing.expect_value(t, c.caps, Capabilities{})
	f: Failure
	defer failure_destroy(&f)
	testing.expect_value(t, head_bucket(&c, "example-bucket", &f), Error.Policy_Denied)
	_, he := head_object(&c, "example-bucket", "k", nil, &f)
	testing.expect_value(t, he, Error.Policy_Denied)
	_, ge := get_object_bytes(&c, "example-bucket", "k", {}, &f)
	testing.expect_value(t, ge, Error.Policy_Denied)
	_, pe := put_object_bytes(&c, "example-bucket", "k", []u8{1}, "", &f)
	testing.expect_value(t, pe, Error.Policy_Denied)
	testing.expect_value(t, delete_object(&c, "example-bucket", "k", &f), Error.Policy_Denied)
	_, le := list_all(&c, "example-bucket", {}, &f)
	testing.expect_value(t, le, Error.Policy_Denied)
	_, de := download_file(&c, "example-bucket", "k", strings.concatenate({test_dir(), "/denied"}, context.temp_allocator), {}, &f)
	testing.expect_value(t, de, Error.Policy_Denied)
	testing.expect_value(t, len(s.captured), 0)
}

@(test)
test_config_validation :: proc(t: ^testing.T) {
	c: Client
	cfg := test_config()
	cfg.ca_cert_pem = "-----BEGIN CERTIFICATE-----"
	testing.expect_value(t, client_init(&c, cfg), Error.Invalid_Input)
	cfg = test_config()
	dir := fresh_dir("config-ca")
	defer os.remove_all(dir)
	cfg.ca_cert_path = strings.concatenate({dir, "/missing.pem"}, context.temp_allocator)
	testing.expect_value(t, client_init(&c, cfg), Error.File_Io)
	cfg = test_config()
	cfg.connect_timeout = -1
	testing.expect_value(t, client_init(&c, cfg), Error.Invalid_Input)
	cfg = test_config()
	cfg.request_timeout = -1
	testing.expect_value(t, client_init(&c, cfg), Error.Invalid_Input)
	cfg = test_config()
	cfg.idle_timeout = -1
	testing.expect_value(t, client_init(&c, cfg), Error.Invalid_Input)
	cfg = test_config()
	cfg.max_pages = -1
	testing.expect_value(t, client_init(&c, cfg), Error.Invalid_Input)
	cfg = test_config()
	cfg.max_entries = -1
	testing.expect_value(t, client_init(&c, cfg), Error.Invalid_Input)
	// Mapped IPv6 endpoints fail at init, like on every request in ../http.
	cfg = test_config()
	cfg.endpoint = "https://[::ffff:127.0.0.1]"
	testing.expect_value(t, client_init(&c, cfg), Error.Invalid_Endpoint)
}

@(test)
test_timeouts_reach_http :: proc(t: ^testing.T) {
	s := Script{steps = []Step{ok_step(200)}}
	c := new_client(t, &s, test_config())
	testing.expect_value(t, head_bucket(&c, "example-bucket"), Error.None)
	defer_def := http.default_limits()
	testing.expect_value(t, s.captured[0].limits.connect, defer_def.connect)
	testing.expect_value(t, s.captured[0].limits.request, defer_def.request)
	client_destroy(&c)

	cfg := test_config()
	cfg.connect_timeout = 3 * time.Second
	cfg.request_timeout = 7 * time.Second
	cfg.idle_timeout = 5 * time.Second
	s2 := Script{steps = []Step{ok_step(200)}}
	c2 := new_client(t, &s2, cfg)
	defer client_destroy(&c2)
	testing.expect_value(t, head_bucket(&c2, "example-bucket"), Error.None)
	testing.expect_value(t, s2.captured[0].limits.connect, 3 * time.Second)
	testing.expect_value(t, s2.captured[0].limits.request, 7 * time.Second)
	testing.expect_value(t, s2.captured[0].limits.idle, 5 * time.Second)

	cfg.idle_timeout = 0
	s3 := Script{steps = []Step{ok_step(200)}}
	c3 := new_client(t, &s3, cfg)
	defer client_destroy(&c3)
	testing.expect_value(t, head_bucket(&c3, "example-bucket"), Error.None)
	testing.expect_value(t, s3.captured[0].limits.idle, cfg.request_timeout)
}

// ---------------------------------------------------------------- PUT

@(test)
test_put_conditions_and_content_type :: proc(t: ^testing.T) {
	s := Script{steps = []Step{ok_step(200, []http.Field{{"ETag", "\"x\""}})}}
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)
	p, e := put_object_bytes(&c, "example-bucket", "k", []u8{1, 2}, " \ttext/plain; charset=utf-8 \t", nil, Put_Conditions{if_none_match = "*"})
	testing.expect_value(t, e, Error.None)
	put_result_destroy(&p, c.allocator)
	h := s.captured[0].fields
	testing.expect_value(t, field_of(h, "content-type"), "text/plain; charset=utf-8")
	testing.expect_value(t, field_of(h, "if-none-match"), "*")
	testing.expect_value(t, fields_count(h, "if-match"), 0)
	// Conditions and content type are part of the signature.
	auth := field_of(h, "authorization")
	testing.expect(t, strings.contains(auth, "content-type") && strings.contains(auth, "if-none-match"))

	p, e = put_object_bytes(&c, "example-bucket", "k", []u8{1}, "   ", nil, Put_Conditions{if_match = "\"abc\""})
	testing.expect_value(t, e, Error.None)
	put_result_destroy(&p, c.allocator)
	h = s.captured[1].fields
	testing.expect_value(t, field_of(h, "content-type"), DEFAULT_OCTET_STREAM)
	testing.expect_value(t, field_of(h, "if-match"), "\"abc\"")
	testing.expect_value(t, fields_count(h, "if-none-match"), 0)
}

@(test)
test_put_validation_precedes_io :: proc(t: ^testing.T) {
	bad_types := []string{"text/plain\r\nx-evil: 1", "a\nb", "a\rb", "a\x00b", "a\x7fb", "a\x01b"}
	for auth in ([]Auth_Mode{.Signed, .Anonymous}) {
		cfg := test_config()
		cfg.auth = auth
		if auth == .Anonymous { cfg.credentials = {} }
		s := Script{steps = []Step{ok_step(200)}}
		c := new_client(t, &s, cfg)
		for ct in bad_types {
			f: Failure
			_, e := put_object_bytes(&c, "example-bucket", "k", []u8{1}, ct, &f)
			testing.expect_value(t, e, Error.Invalid_Header)
			testing.expect_value(t, f.err, Error.Invalid_Header)
			failure_destroy(&f)
			// A missing source must not be touched: the header error wins, not File_Io.
			_, e = put_object_file(&c, "example-bucket", "k", "/definitely/not/there", ct)
			testing.expect_value(t, e, Error.Invalid_Header)
		}
		_, e := put_object_bytes(&c, "example-bucket", "k", []u8{1}, "", nil, Put_Conditions{if_match = "not-an-etag"})
		testing.expect_value(t, e, Error.Invalid_Header)
		_, e = put_object_bytes(&c, "example-bucket", "k", []u8{1}, "", nil, Put_Conditions{if_none_match = "*\r\nx: y"})
		testing.expect_value(t, e, Error.Invalid_Header)
		_, e = put_object_file(&c, "example-bucket", "k", "/definitely/not/there", "", nil, Put_Conditions{if_none_match = "\"a\"\n"})
		testing.expect_value(t, e, Error.Invalid_Header)
		testing.expect_value(t, len(s.captured), 0)
		client_destroy(&c)
	}
}

@(test)
test_anonymous_sends_unsigned :: proc(t: ^testing.T) {
	cfg := test_config()
	cfg.auth = .Anonymous
	cfg.credentials = {}
	s := Script{steps = []Step{ok_step(200, []http.Field{{"ETag", "\"x\""}})}}
	c := new_client(t, &s, cfg)
	defer client_destroy(&c)
	p, e := put_object_bytes(&c, "example-bucket", "k", []u8{1}, "text/plain", nil, Put_Conditions{if_none_match = "*"})
	testing.expect_value(t, e, Error.None)
	put_result_destroy(&p, c.allocator)
	h := s.captured[0].fields
	testing.expect_value(t, fields_count(h, "authorization"), 0)
	testing.expect_value(t, fields_count(h, "x-amz-date"), 0)
	testing.expect_value(t, fields_count(h, "x-amz-security-token"), 0)
	testing.expect_value(t, field_of(h, "if-none-match"), "*")
}

// ---------------------------------------------------------------- status

@(test)
test_head_status_codes :: proc(t: ^testing.T) {
	{
		s := Script{steps = []Step{ok_step(403)}}
		c := new_client(t, &s, test_config())
		defer client_destroy(&c)
		f: Failure
		defer failure_destroy(&f)
		_, e := head_object(&c, "example-bucket", "k", nil, &f)
		testing.expect_value(t, e, Error.Access_Denied)
		testing.expect_value(t, f.code, "AccessDenied")
		testing.expect_value(t, f.status, 403)
		testing.expect_value(t, f.attempts, 1)
		testing.expect_value(t, f.retries, 0)
	}
	{
		s := Script{steps = []Step{ok_step(304)}}
		c := new_client(t, &s, test_config())
		defer client_destroy(&c)
		f: Failure
		defer failure_destroy(&f)
		_, e := head_object(&c, "example-bucket", "k", "\"v\"", &f)
		testing.expect_value(t, e, Error.Not_Modified)
		testing.expect_value(t, f.code, "NotModified")
	}
}

@(test)
test_failure_bookkeeping :: proc(t: ^testing.T) {
	// Exhausted retries record every attempt.
	{
		cfg := test_config()
		cfg.retries = 2
		s := Script{steps = []Step{ok_step(503)}}
		c := new_client(t, &s, cfg)
		defer client_destroy(&c)
		f: Failure
		defer failure_destroy(&f)
		testing.expect_value(t, head_bucket(&c, "example-bucket", &f), Error.Unavailable)
		testing.expect_value(t, f.attempts, 3)
		testing.expect_value(t, f.retries, 2)
	}
	// A non-retryable trust failure is never retried and reports one attempt.
	{
		s := Script{steps = []Step{Step{fail = .Tls_Validation}}}
		c := new_client(t, &s, test_config())
		defer client_destroy(&c)
		f: Failure
		defer failure_destroy(&f)
		testing.expect_value(t, head_bucket(&c, "example-bucket", &f), Error.Tls_Validation)
		testing.expect_value(t, f.attempts, 1)
		testing.expect_value(t, f.retries, 0)
	}
	// A retried transport failure followed by a final status keeps the retry count.
	{
		s := Script{steps = []Step{Step{fail = .Truncated}, ok_step(403)}}
		c := new_client(t, &s, test_config())
		defer client_destroy(&c)
		f: Failure
		defer failure_destroy(&f)
		testing.expect_value(t, head_bucket(&c, "example-bucket", &f), Error.Access_Denied)
		testing.expect_value(t, f.attempts, 2)
		testing.expect_value(t, f.retries, 1)
	}
	// A failure after a successful retry still reports the attempts used.
	{
		s := Script{steps = []Step{ok_step(503), ok_step(204)}}
		c := new_client(t, &s, test_config())
		defer client_destroy(&c)
		f: Failure
		defer failure_destroy(&f)
		_, e := head_object(&c, "example-bucket", "k", nil, &f)
		testing.expect_value(t, e, Error.Invalid_Response)
		testing.expect_value(t, f.attempts, 2)
		testing.expect_value(t, f.retries, 1)
	}
}

@(test)
test_list_error_keeps_request_id :: proc(t: ^testing.T) {
	body := "<Error><Code>InternalError</Code><Message>m</Message><RequestId>XMLID</RequestId></Error>"
	{
		s := Script{steps = []Step{ok_step(200, []http.Field{{"x-amz-request-id", "HDRID"}}, body)}}
		c := new_client(t, &s, test_config())
		defer client_destroy(&c)
		f: Failure
		defer failure_destroy(&f)
		_, e := list_page(&c, "example-bucket", Page_Query{}, 0, &f)
		testing.expect_value(t, e, Error.Unavailable)
		testing.expect_value(t, f.request_id, "HDRID")
		testing.expect_value(t, f.code, "InternalError")
	}
	{
		s := Script{steps = []Step{ok_step(200, nil, body)}}
		c := new_client(t, &s, test_config())
		defer client_destroy(&c)
		f: Failure
		defer failure_destroy(&f)
		_, e := list_page(&c, "example-bucket", Page_Query{}, 0, &f)
		testing.expect_value(t, e, Error.Unavailable)
		testing.expect_value(t, f.request_id, "XMLID")
	}
}

// ---------------------------------------------------------------- local validation

@(test)
test_get_pinned_total_resolves_locally :: proc(t: ^testing.T) {
	s := Script{steps = []Step{ok_step(200)}}
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)
	_, e := get_object_bytes(&c, "example-bucket", "k", Get_Options{range = Range_Spec{kind = .Open, first = 10}, pin_total = u64(5)})
	testing.expect_value(t, e, Error.Invalid_Range)
	_, e = get_object_bytes(&c, "example-bucket", "k", Get_Options{range = Range_Spec{kind = .Closed, first = 0, last = 0}, pin_total = u64(0)})
	testing.expect(t, e != .None)
	testing.expect_value(t, len(s.captured), 0)
}

@(test)
test_download_validates_before_head :: proc(t: ^testing.T) {
	dir := fresh_dir("download-validate")
	out := strings.concatenate({dir, "/out.bin"}, context.temp_allocator)
	s := Script{steps = []Step{ok_step(200, []http.Field{{"Content-Length", "5"}, {"ETag", "\"v1\""}})}}
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)
	f: Failure
	defer failure_destroy(&f)
	_, e := download_file(&c, "example-bucket", "k", "", {}, &f)
	testing.expect_value(t, e, Error.Invalid_Input)
	_, e = download_file(&c, "example-bucket", "k", strings.concatenate({dir, "/"}, context.temp_allocator), {}, &f)
	testing.expect_value(t, e, Error.Invalid_Input)
	_, e = download_file(&c, "example-bucket", "k", out, Download_Options{range = Range_Spec{kind = .Closed, first = 5, last = 2}}, &f)
	testing.expect(t, e != .None)
	_, e = download_file(&c, "example-bucket", "k", out, Download_Options{range = Range_Spec{kind = .Suffix, count = 0}}, &f)
	testing.expect(t, e != .None)
	_, e = download_file(&c, "example-bucket", "k", out, Download_Options{if_none_match = "bad"}, &f)
	testing.expect_value(t, e, Error.Invalid_Header)
	testing.expect_value(t, len(s.captured), 0) // no signed HEAD was sent
	testing.expect_value(t, dir_count(dir), 0) // and no stage was created
}

// ---------------------------------------------------------------- files

@(test)
test_stage_lifecycle_and_promote_failure :: proc(t: ^testing.T) {
	dir := fresh_dir("stage")
	dest := strings.concatenate({dir, "/out.bin"}, context.temp_allocator)

	st, e := stage_create(dest, context.allocator)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, dir_count(dir), 1)
	testing.expect_value(t, stage_discard(&st), Error.None)
	testing.expect_value(t, stage_discard(&st), Error.None) // idempotent
	testing.expect_value(t, dir_count(dir), 0)

	st, e = stage_create(dest, context.allocator)
	testing.expect_value(t, e, Error.None)
	msg := "hi"
	testing.expect_value(t, sys_write(st.fd, raw_data(msg), uint(len(msg))), 2)
	testing.expect_value(t, stage_promote(&st), Error.None)
	testing.expect_value(t, dir_count(dir), 1)
	data, _ := os.read_entire_file(dest, context.temp_allocator)
	testing.expect_value(t, string(data), "hi")

	// Rename over a non-empty directory fails; the stage stays owned and is
	// removed by discard, and the directory is untouched.
	dd := strings.concatenate({dir, "/d"}, context.temp_allocator)
	os.make_directory_all(strings.concatenate({dd, "/inner"}, context.temp_allocator))
	st, e = stage_create(dd, context.allocator)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, stage_promote(&st), Error.File_Io)
	testing.expect(t, st.armed)
	testing.expect_value(t, stage_discard(&st), Error.None)
	testing.expect_value(t, dir_count(dir), 2) // out.bin and d

	// A stage that vanished makes unlink fail: Cleanup_Failed, no double close.
	st, e = stage_create(dest, context.allocator)
	testing.expect_value(t, e, Error.None)
	os.remove(string(st.path_c))
	testing.expect_value(t, stage_discard(&st), Error.Cleanup_Failed)
	testing.expect_value(t, dir_count(dir), 2)
}

@(test)
test_empty_file_round_trip :: proc(t: ^testing.T) {
	dir := fresh_dir("empty")
	src := strings.concatenate({dir, "/empty.bin"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(src, []u8{}) == nil)
	cfg := test_config()
	cfg.scratch_dir = dir
	s := Script{steps = []Step{ok_step(200, []http.Field{{"ETag", "\"e\""}})}}
	c := new_client(t, &s, cfg)
	defer client_destroy(&c)
	p, e := put_object_file(&c, "example-bucket", "k", src)
	testing.expect_value(t, e, Error.None)
	defer put_result_destroy(&p, c.allocator)
	testing.expect_value(t, p.size, u64(0))
	testing.expect_value(t, string(p.sha256[:]), EMPTY_SHA256_HEX)
	testing.expect_value(t, dir_count(dir), 1)

	// Empty download publishes a zero-byte file.
	out := strings.concatenate({dir, "/got.bin"}, context.temp_allocator)
	s2 := Script{steps = []Step{
		ok_step(200, []http.Field{{"Content-Length", "0"}, {"ETag", "\"e\""}}),
		ok_step(200, []http.Field{{"Content-Length", "0"}, {"ETag", "\"e\""}}),
	}}
	c2 := new_client(t, &s2, cfg)
	defer client_destroy(&c2)
	r, e2 := download_file(&c2, "example-bucket", "k", out)
	testing.expect_value(t, e2, Error.None)
	testing.expect_value(t, r.downloaded, u64(0))
	download_result_destroy(&r, c2.allocator)
	data, rerr := os.read_entire_file(out, context.temp_allocator)
	testing.expect(t, rerr == nil && len(data) == 0)
	testing.expect_value(t, dir_count(dir), 2)
}

@(private = "file")
remove_stages :: proc(s: ^Script, n: int) {
	if n != 1 { return } // the first GET attempt, after the HEAD
	infos, err := os.read_directory_by_path(s.dir, -1, context.temp_allocator)
	if err != nil { return }
	for info in infos {
		if strings.has_prefix(info.name, STAGE_PREFIX) {
			os.remove(strings.concatenate({s.dir, "/", info.name}, context.temp_allocator))
		}
	}
}

@(test)
test_retry_cleanup_failure_keeps_cause :: proc(t: ^testing.T) {
	dir := fresh_dir("cleanup-cause")
	dest := strings.concatenate({dir, "/out.bin"}, context.temp_allocator)
	head := []http.Field{{"Content-Length", "2"}, {"ETag", "\"v1\""}}
	// The first GET attempt fails with a retryable 503 and its stage vanishes,
	// so discarding it before the retry fails.
	s := Script{steps = []Step{ok_step(200, head), ok_step(503)}, on_call = remove_stages, dir = dir}
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)
	f: Failure
	defer failure_destroy(&f)
	_, e := download_file(&c, "example-bucket", "k", dest, {}, &f)
	testing.expect_value(t, e, Error.Unavailable) // the original cause survives
	testing.expect_value(t, f.err, Error.Unavailable)
	testing.expect_value(t, f.status, 503)
	testing.expect(t, f.cleanup_failed)
	testing.expect_value(t, f.attempts, 1)
	testing.expect_value(t, f.retries, 1)
	testing.expect_value(t, dir_count(dir), 0)
}

// ---------------------------------------------------------------- allocation faults

// Fault fails exactly one allocation (the fail_at-th) and forwards the rest.
Fault :: struct {
	count:   int,
	fail_at: int,
	inner:   mem.Allocator,
}

@(private = "file")
fault_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	f := (^Fault)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.count += 1
		if f.count == f.fail_at { return nil, .Out_Of_Memory }
	}
	return f.inner.procedure(f.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private)
fault_allocator :: proc(f: ^Fault) -> mem.Allocator {
	return mem.Allocator{procedure = fault_proc, data = f}
}

@(test)
test_stage_create_allocation_faults :: proc(t: ^testing.T) {
	dir := fresh_dir("stage-faults")
	dest := strings.concatenate({dir, "/sub/out.bin"}, context.temp_allocator)
	for k in 1 ..= 24 {
		f := Fault{fail_at = k, inner = context.allocator}
		st, e := stage_create(dest, fault_allocator(&f))
		if e == .None { testing.expect_value(t, stage_discard(&st), Error.None) }
		// No stage file may survive a failed or discarded creation.
		left := dir_count(strings.concatenate({dir, "/sub"}, context.temp_allocator))
		testing.expectf(t, left <= 0, "fail_at=%d left %d entries", k, left) // -1: parent never created
	}
}

@(test)
test_client_allocation_faults :: proc(t: ^testing.T) {
	for k in 1 ..= 16 {
		f := Fault{fail_at = k, inner = context.allocator}
		c: Client
		if client_init(&c, test_config(), {}, fault_allocator(&f)) == .None { client_destroy(&c) }
	}
	// Fixed operations under a failing allocator end in an error or a complete
	// result; the test allocator's leak report covers every path.
	for k in 1 ..= 80 {
		s := Script{steps = []Step{
			ok_step(200, nil, page_xml("a", "tok", true, 1)),
			ok_step(200, nil, page_xml("b", "", false, 2)),
		}}
		f := Fault{fail_at = k, inner = context.allocator}
		c: Client
		hooks := Hooks{user = &s, clock = script_clock, sleep = script_sleep, transport = script_transport}
		if client_init(&c, test_config(), hooks, fault_allocator(&f)) != .None { continue }
		l, e := list_all(&c, "example-bucket")
		if e == .None {
			testing.expect_value(t, len(l.objects), 2)
			listing_destroy(&l, c.allocator)
		} else {
			testing.expect(t, l.objects == nil && l.prefixes == nil)
		}
		client_destroy(&c)
	}
}

@(test)
test_list_later_page_failure_cleanup :: proc(t: ^testing.T) {
	cases := []struct { second: string, want: Error }{
		{page_xml("b", "", true, 0), .Page_Missing_Token},
		{`<ListBucketResult>`, .Invalid_Response},
	}
	for tc in cases {
		s := Script{steps = []Step{
			ok_step(200, nil, page_xml("a", "A", true, 1)),
			ok_step(200, nil, tc.second),
		}}
		c := new_client(t, &s, test_config())
		l, e := list_all(&c, "example-bucket")
		testing.expect_value(t, e, tc.want)
		testing.expect_value(t, len(s.captured), 2)
		testing.expect_value(t, len(l.objects), 0)
		testing.expect_value(t, l.pages, 0)
		listing_destroy(&l, c.allocator)
		client_destroy(&c)
	}
}

@(test)
test_list_nonadjacent_token_cycle_cleanup :: proc(t: ^testing.T) {
	s := Script{steps = []Step{
		ok_step(200, nil, page_xml("a", "A", true, 1)),
		ok_step(200, nil, page_xml("b", "B", true, 1)),
		ok_step(200, nil, page_xml("c", "A", true, 1)),
	}}
	c := new_client(t, &s, test_config())
	l, e := list_all(&c, "example-bucket")
	testing.expect_value(t, e, Error.Page_Cycle)
	testing.expect_value(t, len(s.captured), 3)
	testing.expect_value(t, len(l.objects), 0)
	testing.expect_value(t, l.pages, 0)
	listing_destroy(&l, c.allocator)
	client_destroy(&c)
}

@(test)
test_list_empty_truncated_page_then_final_stray_token :: proc(t: ^testing.T) {
	s := Script{steps = []Step{
		ok_step(200, nil, `<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>example-bucket</Name><Prefix></Prefix><KeyCount>0</KeyCount><MaxKeys>1000</MaxKeys><IsTruncated>true</IsTruncated><NextContinuationToken>A</NextContinuationToken></ListBucketResult>`),
		ok_step(200, nil, `<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>example-bucket</Name><Prefix></Prefix><KeyCount>0</KeyCount><MaxKeys>1000</MaxKeys><IsTruncated>false</IsTruncated><NextContinuationToken>ignored</NextContinuationToken></ListBucketResult>`),
	}}
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)
	l, e := list_all(&c, "example-bucket")
	defer listing_destroy(&l, c.allocator)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, len(s.captured), 2)
	testing.expect_value(t, l.pages, 2)
	testing.expect_value(t, len(l.objects), 0)
}

@(test)
test_list_explicit_empty_token_after_accepted_page :: proc(t: ^testing.T) {
	s := Script{steps = []Step{
		ok_step(200, nil, page_xml("a", "A", true, 1)),
		ok_step(200, nil, `<ListBucketResult><Name>example-bucket</Name><MaxKeys>1000</MaxKeys><IsTruncated>true</IsTruncated><NextContinuationToken></NextContinuationToken><Contents><Key>b</Key><LastModified>d</LastModified><ETag>e</ETag><Size>1</Size></Contents></ListBucketResult>`),
	}}
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)
	l, e := list_all(&c, "example-bucket")
	defer listing_destroy(&l, c.allocator)
	testing.expect_value(t, e, Error.Page_Missing_Token)
	testing.expect_value(t, len(s.captured), 2)
	testing.expect_value(t, l.pages, 0)
	testing.expect(t, l.objects == nil && l.prefixes == nil)
}

@(test)
test_list_composed_budget_boundaries :: proc(t: ^testing.T) {
 p := `<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>true</IsTruncated><NextContinuationToken>A</NextContinuationToken><Contents><Key>a</Key><LastModified>d</LastModified><ETag>e</ETag><Size>1</Size></Contents></ListBucketResult>`
 q := `<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated><Contents><Key>bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb</Key><LastModified>d</LastModified><ETag>e</ETag><Size>1</Size></Contents></ListBucketResult>`
 r := `<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>true</IsTruncated><NextContinuationToken>B</NextContinuationToken><Contents><Key>b</Key><LastModified>d</LastModified><ETag>e</ETag><Size>1</Size></Contents></ListBucketResult>`
 testing.expect_value(t, len(p), 241)
 testing.expect_value(t, len(q), 243)
 testing.expect_value(t, len(r), 241)
 backing_lengths := [?]int{11, 60, 11}
 for body, i in ([?]string{p, q, r}) {
  parsed, outcome := s3xml.parse_list_objects_v2(200, body)
  testing.expect(t, outcome.kind == .Success)
  testing.expect_value(t, len(parsed.backing), backing_lengths[i])
  s3xml.destroy_outcome(&outcome)
  s3xml.destroy_list_objects_v2(&parsed)
 }
	two_pages := []string{p, q}
	three_pages := []string{p, r, q}
	Case :: struct {
		response_bytes, decoded_bytes, token_bytes: u64,
		max_pages, calls: int,
		bodies: []string,
		expected: Error,
	}
	// Boundaries derive from the asserted fixture sizes: the second page is
	// len(q) bytes and the first page decodes to backing_lengths[0] bytes.
	cases := []Case{
		{response_bytes = u64(len(q)), calls = 2, bodies = two_pages},
		{response_bytes = u64(len(q) - 1), calls = 2, bodies = two_pages, expected = .Limit},
		{decoded_bytes = u64(backing_lengths[0] + len(q)), calls = 2, bodies = two_pages},
		{decoded_bytes = u64(backing_lengths[0] + len(q) - 1), calls = 2, bodies = two_pages, expected = .Limit},
		{max_pages = 2, token_bytes = 1, calls = 2, bodies = two_pages},
		{max_pages = 2, calls = 2, bodies = three_pages, expected = .Page_Budget},
		{max_pages = 3, token_bytes = 2, calls = 3, bodies = three_pages},
		{max_pages = 3, token_bytes = 1, calls = 2, bodies = three_pages, expected = .Page_Budget},
	}
	for tc in cases {
		cfg := test_config()
		if tc.response_bytes != 0 {cfg.max_response_bytes = tc.response_bytes}
		if tc.decoded_bytes != 0 {cfg.max_decoded_bytes = tc.decoded_bytes}
		if tc.max_pages != 0 {cfg.max_pages = tc.max_pages}
		if tc.token_bytes != 0 {cfg.max_token_bytes = tc.token_bytes}
		steps := make([]Step, len(tc.bodies), context.temp_allocator)
		for body, i in tc.bodies {steps[i] = ok_step(200, nil, body)}
		s := Script{steps = steps}
		c := new_client(t, &s, cfg)
		l, e := list_all(&c, "example-bucket")
		testing.expect_value(t, e, tc.expected)
		testing.expect_value(t, len(s.captured), tc.calls)
		if tc.expected != .None {
			testing.expect_value(t, l.pages, 0)
			testing.expect_value(t, len(l.objects), 0)
			testing.expect_value(t, len(l.prefixes), 0)
		}
		listing_destroy(&l, c.allocator)
		client_destroy(&c)
	}
}
