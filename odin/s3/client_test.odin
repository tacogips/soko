package s3

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "../http"
import "../s3xml"
import "../sigv4"

// Scripted-transport tests of the orchestration layer. The fake transport
// replaces only the socket: it still runs the production gate (`decide`) the
// way ../http does, so ranges, validators and sinks are exercised for real.

TEST_TOKEN :: "opaque/+=="

Step :: struct {
	status: int,
	fields: []http.Field,
	body:   string,
	fail:   http.Error,
}

Captured :: struct {
	method: http.Method,
	uri:    string,
	fields: []http.Field,
	body:   []u8,
}

Script :: struct {
	steps:    []Step,
	next:     int,
	captured: [dynamic]Captured,
	sleeps:   [dynamic]u64,
	clocks:   []i64,
	clock_at: int,
}

@(private = "file")
script_clock :: proc(user: rawptr) -> (i64, bool) {
	s := (^Script)(user)
	if len(s.clocks) == 0 { return 1767225600, true }
	i := min(s.clock_at, len(s.clocks) - 1)
	s.clock_at += 1
	return s.clocks[i], true
}

@(private = "file")
script_sleep :: proc(user: rawptr, ms: u64) {
	s := (^Script)(user)
	if cap(s.sleeps) == 0 {s.sleeps = make([dynamic]u64, 0, 8, context.temp_allocator)}
	append(&s.sleeps, ms)
}

@(private = "file")
script_transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	s := (^Script)(user)
	ta := context.temp_allocator
	cap := Captured{method = req.method, uri = strings.clone(req.uri, ta)}
	cap.fields = make([]http.Field, len(req.headers), ta)
	for f, i in req.headers { cap.fields[i] = http.Field{strings.clone(f.name, ta), strings.clone(f.value, ta)} }
	if b, ok := req.source.([]u8); ok {
		cap.body = make([]u8, len(b), ta)
		copy(cap.body, b)
	}
	if len(s.captured) == 0 {s.captured = make([dynamic]Captured, 0, 8, ta)}
	append(&s.captured, cap)

	step := s.steps[min(s.next, len(s.steps) - 1)]
	s.next += 1
	if step.fail != .None { return {}, http.Failure{err = step.fail, phase = .Handshake} }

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
		return {}, http.Failure{err = .Length_Mismatch, phase = .Head}
	}
	if u64(len(body)) > dec.limit {
		http.head_destroy(&head, allocator)
		return {}, http.Failure{err = .Limit, phase = .Body}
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

@(private = "file")
test_config :: proc() -> Config {
	cfg := default_config()
	cfg.endpoint = "http://127.0.0.1:9"
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.credentials = Credentials{"EXAMPLE", "fixture-only", TEST_TOKEN}
	return cfg
}

@(private = "file")
new_client :: proc(t: ^testing.T, s: ^Script, cfg: Config) -> Client {
	c: Client
	hooks := Hooks{user = s, clock = script_clock, sleep = script_sleep, transport = script_transport}
	e := client_init(&c, cfg, hooks, context.allocator)
	testing.expect_value(t, e, Error.None)
	return c
}

@(private = "file")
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

@(private = "file")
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
	cfg.capabilities = {.Read}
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

TEST_DIR :: ".raven/s3/test-files"

@(private = "file")
fresh_dir :: proc(name: string) -> string {
	dir := strings.concatenate({TEST_DIR, "/", name}, context.temp_allocator)
	os.remove_all(dir)
	os.make_directory_all(dir)
	return dir
}

@(private = "file")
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
