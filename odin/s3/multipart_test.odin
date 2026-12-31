#+test
#+build darwin
package s3

import libc "core:c"
import "core:crypto/hmac"
import "core:crypto/sha2"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "../../vendor/odin-http-client/odin/http"
import "../sigv4"
import "../testdir"

// Offline tests of the multipart upload (odin/s3/multipart/tests.md). The
// synthetic transport replaces only the socket. It is thread safe, records
// deep copies of every request, and replies through a scripted handler. The
// signature check below reconstructs SigV4 with core crypto only; it does not
// use the production signer as its oracle.

mp_dir :: proc() -> string {
	return strings.concatenate({testdir.root(), "/s3/multipart-files"}, context.temp_allocator)
}
MP_ID :: "a+/=%2F& ?#"
MP_ID_ENC :: "a%2B%2F%3D%252F%26%20%3F%23"

@(private = "file")
Req :: struct {
	method: http.Method,
	uri:    string,
	fields: []http.Field,
	body:   []u8,
}

@(private = "file")
Reply :: struct {
	status: int,
	fields: []http.Field,
	body:   string,
	fail:   http.Error,
	fail_status: int, // status known when the exchange failed
}

@(private = "file")
Mock :: struct {
	mu:             sync.Mutex,
	reqs:           [dynamic]Req,
	handler:        proc(m: ^Mock, r: Req, n: int) -> Reply,
	inflight, peak: int,
	sleeps:         int,
	clock:          i64,
	// Scripts.
	create_mode:    int, // 0 ok, 1 bare 503, 2 key mismatch, 3 transport truncation
	part_mode:      int, // 0 ok, 1 503 once, 2 disconnect then 503 then ok, 3 403, 4 tls, 5 oversize 503 once
	fail_part:      int,
	part_hits:      int, // attempts seen for fail_part
	complete_mode:  int, // 0 ok, 1 200 Error then ok, 2 permanent 200 Error, 3 bare 503, 4 weak tag, 5 empty 204, 6 always retryable Error
	abort_status:   int, // 0 means 204
	abort_fail:     bool,
	reverse:        bool, // hold part 1 until part 2 arrived
	tag_prefix:     string,
	id:             string, // decoded upload id
	reader:         ^Mem_Reader,
	create_read:    int, // reader position when Create arrived
	on_part:        proc(m: ^Mock, n: int),
	file_path:      string,
	single_mode:    int, // 0 ok, 1 always 503 SlowDown
	abort_err:      http.Error, // transport failure of the abort (None selects a socket error)
	client:         ^Client, // lets a hook change the client in the middle of an upload
	sleep_hold_ms:  int, // real delay inside the sleep hook
	// When set, the mock's own records and responses use this allocator, so a
	// faulting client allocator never breaks the fixture itself.
	alloc:          mem.Allocator,
}

@(private = "file")
mock_alloc :: proc(m: ^Mock, fallback: mem.Allocator) -> mem.Allocator {
	if m.alloc.procedure != nil { return m.alloc }
	return fallback
}

@(private = "file")
Mem_Reader :: struct {
	data:          []u8,
	pos:           int,
	chunk:         int,
	eof_with_data: bool,
	fail_at:       int,
	stall_at:      int,
	cancel_at:     int, // cancel once pos >= cancel_at (0 never)
	eof_sent:      bool,
	violation:     bool,
	cancel_polls:  int,
}

@(private = "file")
mem_read :: proc(user: rawptr, dst: []u8) -> (n: int, eof: bool, err: Error) {
	r := (^Mem_Reader)(user)
	if r.eof_sent { r.violation = true }
	if r.fail_at > 0 && r.pos >= r.fail_at { return 0, false, .Unavailable }
	if r.stall_at > 0 && r.pos >= r.stall_at { return 0, false, .None }
	if r.pos >= len(r.data) {
		r.eof_sent = true
		return 0, true, .None
	}
	want := min(len(dst), len(r.data) - r.pos)
	if r.chunk > 0 { want = min(want, r.chunk) }
	if r.fail_at > 0 && r.pos < r.fail_at && r.pos + want > r.fail_at { want = r.fail_at - r.pos }
	copy(dst, r.data[r.pos:r.pos + want])
	r.pos += want
	if r.eof_with_data && r.pos >= len(r.data) {
		r.eof_sent = true
		return want, true, .None
	}
	return want, false, .None
}

@(private = "file")
mem_cancel :: proc(user: rawptr) -> bool {
	r := (^Mem_Reader)(user)
	r.cancel_polls += 1
	return r.cancel_at > 0 && r.pos >= r.cancel_at
}

@(private = "file")
mock_clock :: proc(user: rawptr) -> (i64, bool) {
	m := (^Mock)(user)
	sync.mutex_lock(&m.mu)
	defer sync.mutex_unlock(&m.mu)
	m.clock += 1
	return m.clock, true
}

@(private = "file")
mock_sleep :: proc(user: rawptr, ms: u64) {
	m := (^Mock)(user)
	sync.mutex_lock(&m.mu)
	m.sleeps += 1
	hold := m.sleep_hold_ms
	sync.mutex_unlock(&m.mu)
	if hold > 0 { time.sleep(time.Duration(hold) * time.Millisecond) }
}

@(private = "file")
mock_transport :: proc(user: rawptr, req: http.Request, client_alloc: mem.Allocator) -> (http.Response, http.Failure) {
	m := (^Mock)(user)
	allocator := mock_alloc(m, client_alloc)
	r := Req{method = req.method, uri = strings.clone(req.uri, allocator)}
	r.fields = make([]http.Field, len(req.headers), allocator)
	for f, i in req.headers { r.fields[i] = http.Field{strings.clone(f.name, allocator), strings.clone(f.value, allocator)} }
	if b, ok := req.source.([]u8); ok && len(b) > 0 {
		r.body = make([]u8, len(b), allocator)
		copy(r.body, b)
	}
	sync.mutex_lock(&m.mu)
	n := len(m.reqs)
	if n < cap(m.reqs) { append(&m.reqs, r) }
	m.inflight += 1
	m.peak = max(m.peak, m.inflight)
	sync.mutex_unlock(&m.mu)
	rep := m.handler(m, r, n)
	sync.mutex_lock(&m.mu)
	m.inflight -= 1
	sync.mutex_unlock(&m.mu)
	if rep.fail != .None { return {}, http.Failure{err = rep.fail, phase = .Body if rep.fail_status != 0 else .Handshake, status = rep.fail_status} }

	head := http.Head{status = rep.status}
	head.raw = make([]u8, 1, allocator)
	head.fields = make([]http.Field, len(rep.fields), allocator)
	for f, i in rep.fields { head.fields[i] = f }
	dec := http.Decision{action = .Memory, limit = http.DEFAULT_ERROR_CAP}
	if req.decide != nil { dec = req.decide(req.user, &head) }
	if dec.action == .Reject {
		http.head_destroy(&head, allocator)
		return {}, http.Failure{err = .Head_Rejected, phase = .Head, status = rep.status}
	}
	body := transmute([]u8)rep.body
	if u64(len(body)) > dec.limit {
		http.head_destroy(&head, allocator)
		return {}, http.Failure{err = .Limit, phase = .Body, status = rep.status}
	}
	resp := http.Response{head = head, count = u64(len(body)), allocator = allocator}
	if len(body) > 0 {
		resp.body = make([]u8, len(body), allocator)
		copy(resp.body, body)
	}
	return resp, {}
}

@(private = "file")
mock_init :: proc(m: ^Mock) {
	m^ = {}
	m.reqs = make([dynamic]Req, 0, 512, context.allocator)
	m.handler = default_handler
	m.clock = 1767225600
	m.id = MP_ID
	m.tag_prefix = "e"
}

@(private = "file")
mock_destroy :: proc(m: ^Mock) {
	a := mock_alloc(m, context.allocator)
	for r in m.reqs {
		delete(r.uri, a)
		for f in r.fields {
			delete(f.name, a)
			delete(f.value, a)
		}
		delete(r.fields, a)
		if r.body != nil { delete(r.body, a) }
	}
	delete(m.reqs)
}

@(private = "file")
mp_config :: proc() -> Config {
	cfg := default_config()
	cfg.endpoint = "http://127.0.0.1:9"
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.retries = 1
	cfg.credentials = Credentials{"EXAMPLE", "fixture-only", "opaque/+=="}
	return cfg
}

@(private = "file")
mp_client :: proc(t: ^testing.T, m: ^Mock, cfg: Config) -> Client {
	c: Client
	hooks := Hooks{user = m, clock = mock_clock, sleep = mock_sleep, transport = mock_transport}
	testing.expect_value(t, client_init(&c, cfg, hooks, context.allocator), Error.None)
	return c
}

// ---------------------------------------------------------------- scripted service

@(private = "file")
xml_escape :: proc(s: string) -> string {
	r, _ := strings.replace_all(s, "&", "&amp;", context.temp_allocator)
	return r
}

@(private = "file")
part_number_of :: proc(uri: string) -> int {
	i := strings.index(uri, "partNumber=")
	if i < 0 { return 0 }
	v := 0
	for j := i + len("partNumber="); j < len(uri) && uri[j] >= '0' && uri[j] <= '9'; j += 1 { v = v * 10 + int(uri[j] - '0') }
	return v
}

@(private = "file")
count_parts :: proc(body: []u8) -> int {
	return strings.count(string(body), "<Part>")
}

@(private = "file")
err_xml :: proc(code: string) -> string {
	return strings.concatenate({"<Error><Code>", code, "</Code><Message>m</Message><RequestId>r1</RequestId></Error>"}, context.temp_allocator)
}

@(private = "file")
default_handler :: proc(m: ^Mock, r: Req, n: int) -> Reply {
	if strings.contains(r.uri, "uploads=") && r.method == .POST {
		if m.reader != nil { m.create_read = m.reader.pos }
		switch m.create_mode {
		case 1: return Reply{status = 503}
		case 3: return Reply{fail = .Truncated}
		case 4: return Reply{status = 503, body = err_xml("SlowDown")}
		}
		key := "dir/k.bin"
		if m.create_mode == 2 { key = "other" }
		body := strings.concatenate({"<InitiateMultipartUploadResult><Bucket>example-bucket</Bucket><Key>", key, "</Key><UploadId>", xml_escape(m.id), "</UploadId></InitiateMultipartUploadResult>"}, context.temp_allocator)
		return Reply{status = 200, body = body}
	}
	if r.method == .PUT && strings.contains(r.uri, "partNumber=") {
		pn := part_number_of(r.uri)
		if m.on_part != nil { m.on_part(m, pn) }
		if m.reverse && (pn == 1 || pn == 2) {
			// The short final part can enter transport first. Wait for its peer in either order.
			for _ in 0 ..< 2000 {
				sync.mutex_lock(&m.mu)
				seen := 0
				for q in m.reqs { if q.method == .PUT && part_number_of(q.uri) == 3-pn { seen += 1 } }
				sync.mutex_unlock(&m.mu)
				if seen > 0 { break }
				time.sleep(time.Millisecond)
			}
		}
		if pn == m.fail_part && m.part_mode != 0 {
			sync.mutex_lock(&m.mu)
			m.part_hits += 1
			hit := m.part_hits
			sync.mutex_unlock(&m.mu)
			switch m.part_mode {
			case 1: if hit == 1 { return Reply{status = 503, body = err_xml("SlowDown")} }
			case 2:
				if hit == 1 { return Reply{fail = .Socket_Io} }
				if hit == 2 { return Reply{status = 503} }
			case 3: return Reply{status = 403, body = err_xml("AccessDenied")}
			case 4: return Reply{fail = .Tls_Validation}
			case 5: if hit == 1 { return Reply{fail = .Limit, fail_status = 503} }
			}
		}
		tag := strings.concatenate({"\"", m.tag_prefix, "-", itoa_tmp(pn), "\""}, context.temp_allocator)
		fields := make([]http.Field, 1, context.temp_allocator)
		fields[0] = http.Field{"ETag", tag}
		return Reply{status = 200, fields = fields}
	}
	if r.method == .POST && strings.contains(r.uri, "uploadId=") {
		np := count_parts(r.body)
		tag := strings.concatenate({"\"final-", itoa_tmp(np), "\""}, context.temp_allocator)
		ok_body := strings.concatenate({"<CompleteMultipartUploadResult><Location>http://x/y</Location><Bucket>example-bucket</Bucket><Key>dir/k.bin</Key><ETag>", tag, "</ETag></CompleteMultipartUploadResult>"}, context.temp_allocator)
		sync.mutex_lock(&m.mu)
		hits := 0
		for q in m.reqs { if q.method == .POST && strings.contains(q.uri, "uploadId=") { hits += 1 } }
		sync.mutex_unlock(&m.mu)
		switch m.complete_mode {
		case 1: if hits == 1 { return Reply{status = 200, body = err_xml("InternalError")} }
		case 2: return Reply{status = 200, body = err_xml("MalformedXML")}
		case 3: return Reply{status = 503}
		case 4: return Reply{status = 200, body = "<CompleteMultipartUploadResult><ETag>W/\"w\"</ETag></CompleteMultipartUploadResult>"}
		case 5: return Reply{status = 204}
		case 6: return Reply{status = 200, body = err_xml("InternalError")}
		}
		return Reply{status = 200, body = ok_body}
	}
	if r.method == .DELETE {
		if m.abort_fail {
			e := m.abort_err
			if e == .None { e = .Socket_Io }
			return Reply{fail = e}
		}
		if m.abort_status != 0 { return Reply{status = m.abort_status, body = err_xml("NoSuchUpload")} }
		return Reply{status = 204}
	}
	// Single PUT.
	if m.single_mode == 1 { return Reply{status = 503, body = err_xml("SlowDown")} }
	fields := make([]http.Field, 1, context.temp_allocator)
	fields[0] = http.Field{"ETag", "\"single\""}
	return Reply{status = 200, fields = fields}
}

@(private = "file")
itoa_tmp :: proc(v: int) -> string {
	if v == 0 { return "0" }
	buf: [20]u8
	i := len(buf)
	x := v
	for x > 0 {
		i -= 1
		buf[i] = u8('0' + x % 10)
		x /= 10
	}
	return strings.clone(string(buf[i:]), context.temp_allocator)
}

@(private = "file")
reqs_where :: proc(m: ^Mock, method: http.Method, needle: string) -> int {
	n := 0
	for r in m.reqs { if r.method == method && strings.contains(r.uri, needle) { n += 1 } }
	return n
}

@(private = "file")
field_of :: proc(f: []http.Field, name: string) -> string {
	for x in f { if strings.equal_fold(x.name, name) { return x.value } }
	return ""
}

@(private = "file")
hex_of :: proc(b: []u8) -> string {
	out := make([]u8, 2 * len(b), context.temp_allocator)
	sigv4.hex_lower(b, out)
	return string(out)
}

@(private = "file")
sha_hex :: proc(data: []u8) -> string {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sum: [32]u8
	sha2.final(&ctx, sum[:])
	return hex_of(sum[:])
}

// ---------------------------------------------------------------- plan

TL :: Plan_Limits{min_part = 16, max_part = 1 << 20, max_parts = 3, max_workers = 64}

@(private = "file")
tl_opts :: proc(t: u64) -> Upload_Options {
	o := default_upload_options()
	o.part_size = 64
	o.multipart_threshold = t
	o.concurrency = 1
	o.max_buffer_bytes = 1 << 20
	return o
}

@(test)
test_plan_boundaries :: proc(t: ^testing.T) {
	o := default_upload_options()
	P := o.part_size
	// Known sizes around the threshold.
	p, e := plan_upload(u64(0), o, 16 << 20)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, p.mode, Upload_Mode.Single)
	testing.expect_value(t, p.buffer_bytes, o.multipart_threshold)
	p, e = plan_upload(o.multipart_threshold, o, 16 << 20)
	testing.expect_value(t, p.mode, Upload_Mode.Single)
	p, e = plan_upload(o.multipart_threshold + 1, o, 16 << 20)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, p.mode, Upload_Mode.Multipart)
	testing.expect_value(t, p.part_count, u32(2))
	testing.expect_value(t, p.workers, 2)
	testing.expect_value(t, p.buffer_bytes, 2 * P)
	// Unknown length.
	p, e = plan_upload(nil, o, 16 << 20)
	testing.expect_value(t, p.mode, Upload_Mode.Probe)
	testing.expect_value(t, p.workers, 1)
	// 10,000 parts exactly and one more byte (auto growth of the part size).
	big := default_upload_options()
	big.part_size = MIN_MULTIPART_PART_SIZE
	big.max_buffer_bytes = 1 << 40
	p, e = plan_upload(10_000 * MIN_MULTIPART_PART_SIZE, big, 1 << 40)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, p.part_count, u32(10_000))
	testing.expect_value(t, p.part_size, MIN_MULTIPART_PART_SIZE)
	p, e = plan_upload(10_000 * MIN_MULTIPART_PART_SIZE + 1, big, 1 << 40)
	testing.expect_value(t, e, Error.None)
	testing.expect(t, p.part_size > MIN_MULTIPART_PART_SIZE)
	testing.expect(t, u64(p.part_count) * p.part_size >= 10_000 * MIN_MULTIPART_PART_SIZE + 1)
	testing.expect(t, p.part_count <= 10_000)
	// Maximum representable object and one byte more.
	_, e = plan_upload(10_000 * MAX_MULTIPART_PART_SIZE, big, 1 << 40)
	testing.expect_value(t, e, Error.None)
	_, e = plan_upload(10_000 * MAX_MULTIPART_PART_SIZE + 1, big, 1 << 40)
	testing.expect_value(t, e, Error.Limit)
	_, e = plan_upload(max(u64), big, 1 << 40)
	testing.expect_value(t, e, Error.Limit)
	// Per-request cap and budget +-1.
	_, e = plan_upload(u64(100 << 20), o, 4 << 20)
	testing.expect_value(t, e, Error.Limit)
	b := default_upload_options()
	b.concurrency = 4
	b.max_buffer_bytes = 4 * b.part_size
	_, e = plan_upload(u64(100 << 20), b, 16 << 20)
	testing.expect_value(t, e, Error.None)
	b.max_buffer_bytes = 4 * b.part_size - 1
	_, e = plan_upload(u64(100 << 20), b, 16 << 20)
	testing.expect_value(t, e, Error.Limit)
	// Invalid static options fail even for an empty input.
	bad := default_upload_options()
	bad.concurrency = 0
	_, e = plan_upload(u64(0), bad, 16 << 20)
	testing.expect_value(t, e, Error.Invalid_Input)
	bad.concurrency = 65
	_, e = plan_upload(u64(0), bad, 16 << 20)
	testing.expect_value(t, e, Error.Invalid_Input)
	bad = default_upload_options()
	bad.part_size = MIN_MULTIPART_PART_SIZE - 1
	_, e = plan_upload(u64(0), bad, 16 << 20)
	testing.expect_value(t, e, Error.Invalid_Input)
	bad.part_size = MAX_MULTIPART_PART_SIZE + 1
	_, e = plan_upload(u64(0), bad, 16 << 20)
	testing.expect_value(t, e, Error.Invalid_Input)
	bad = default_upload_options()
	bad.max_buffer_bytes = 0
	_, e = plan_upload(u64(0), bad, 16 << 20)
	testing.expect_value(t, e, Error.Invalid_Input)
	// A reader threshold above the part size and 1 GiB with 8 MiB parts.
	bad = default_upload_options()
	bad.multipart_threshold = 1 << 30
	_, e = plan_upload(nil, bad, 16 << 20)
	testing.expect_value(t, e, Error.Invalid_Input)
	_, e = plan_upload(u64(1 << 20), bad, 16 << 20)
	testing.expect_value(t, e, Error.Limit)
}

@(test)
test_plan_extents_partition :: proc(t: ^testing.T) {
	sizes := [?]u64{1, 63, 64, 65, 127, 128, 129, 1000, 4097}
	for s in sizes {
		for d in ([?]u64{1, 7, 64, 100}) {
			n := ceil_div(s, d)
			total := u64(0)
			prev_end := u64(0)
			for i in u64(1) ..= n {
				off, l, ok := part_extent(s, d, i)
				testing.expect(t, ok)
				testing.expect_value(t, off, prev_end)
				testing.expect(t, l >= 1 && l <= d)
				if i < n { testing.expect_value(t, l, d) }
				prev_end = off + l
				total += l
			}
			testing.expect_value(t, total, s)
			_, _, beyond := part_extent(s, d, n + 1)
			testing.expect(t, !beyond)
		}
	}
	_, _, ok := part_extent(max(u64), 1, max(u64))
	testing.expect(t, ok)
	_, _, ok = part_extent(10, 4, 0)
	testing.expect(t, !ok)
}

// ---------------------------------------------------------------- controller

@(private = "file")
fingerprint :: proc(c: ^Ctl) -> u64 {
	h := u64(1469598103934665603)
	mix :: proc(h: ^u64, v: u64) { h^ = (h^ ~ v) * 1099511628211 }
	mix(&h, u64(c.phase)); mix(&h, u64(c.session)); mix(&h, u64(c.cause)); mix(&h, u64(c.effect))
	mix(&h, u64(c.abort)); mix(&h, u64(c.mode)); mix(&h, u64(c.issued)); mix(&h, u64(c.acked))
	mix(&h, u64(c.in_flight)); mix(&h, c.bytes); mix(&h, u64(c.attempts)); mix(&h, u64(c.req_retries))
	mix(&h, u64(c.completes)); mix(&h, u64(c.aborts))
	for b in ([?]bool{c.authorized, c.failed, c.cancelled, c.eof_seen, c.verified, c.carry}) { mix(&h, b ? 1 : 0) }
	for p in c.parts { mix(&h, u64(p)) }
	for p in c.part_tries { mix(&h, u64(p)) }
	mix(&h, u64(c.write)); mix(&h, c.acked_bytes)
	return h
}

@(test)
test_ctl_random_walks_stay_safe :: proc(t: ^testing.T) {
	cfgs := [?]Ctl_Config{
		{mode = .Probe, known = false, part_size = 2, max_parts = 3, workers = 2, retries = 1},
		{mode = .Single, known = true, size = 1, part_size = 2, max_parts = 3, workers = 1, retries = 1},
		{mode = .Multipart, known = true, size = 5, part_size = 2, part_count = 3, max_parts = 3, workers = 2, retries = 1, needs_check = true},
		{mode = .Single, known = true, size = 1, part_size = 2, max_parts = 3, workers = 1, retries = 1, create_only = true},
		{mode = .Multipart, known = true, size = 3, part_size = 2, part_count = 2, max_parts = 3, workers = 2, retries = 1, needs_check = true, create_only = true},
	}
	seed := u64(88172645463325252)
	next :: proc(s: ^u64) -> u64 {
		s^ ~= s^ << 13
		s^ ~= s^ >> 7
		s^ ~= s^ << 17
		return s^
	}
	for cfg in cfgs {
		saw_success, saw_abort := false, false
		for _ in 0 ..< 4000 {
			c: Ctl
			testing.expect_value(t, ctl_init(&c, cfg, context.allocator), Error.None)
			ctl_apply(&c, Ctl_Event{op = .Authorize, flag = next(&seed) % 8 != 0})
			for _ in 0 ..< 40 {
				r := next(&seed)
				ev := Ctl_Event{
					op = Ctl_Op(r % u64(len(Ctl_Op)) ),
					flag = (r >> 8) & 1 == 1,
					flag2 = (r >> 9) & 3 == 0,
					part = u32((r >> 12) % 5),
					n = (r >> 20) % 4,
					res = Xfer_Result((r >> 28) % 5),
					cause = Ctl_Cause((r >> 36) % 11),
				}
				before := fingerprint(&c)
				ok := ctl_apply(&c, ev)
				if !ok { testing.expect_value(t, fingerprint(&c), before) }
				if !ctl_safe(&c) {
					testing.fail_now(t, "ctl_safe violated")
				}
			}
			if c.phase == .Succeeded { saw_success = true }
			if c.abort != .Unneeded { saw_abort = true }
			ctl_destroy(&c, context.allocator)
		}
		_ = saw_success
		_ = saw_abort
	}
}

@(test)
test_ctl_scripted_paths :: proc(t: ^testing.T) {
	c: Ctl
	cfg := Ctl_Config{mode = .Probe, part_size = 2, max_parts = 2, workers = 1, retries = 1}
	testing.expect_value(t, ctl_init(&c, cfg, context.allocator), Error.None)
	defer ctl_destroy(&c, context.allocator)
	// Nothing is allowed before authorization.
	testing.expect(t, !ctl_apply(&c, Ctl_Event{op = .Probe, flag = true}))
	testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Authorize, flag = true}))
	testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Probe, flag = false}))
	testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Create_Result, res = .Ok}))
	testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Dispatch, part = 1, n = 2}))
	// A second dispatch exceeds the single slot; part 3 never exists.
	testing.expect(t, !ctl_apply(&c, Ctl_Event{op = .Dispatch, part = 2, n = 2}))
	testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Part_Retry, part = 1}))
	testing.expect(t, !ctl_apply(&c, Ctl_Event{op = .Part_Retry, part = 1})) // budget of one
	testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Part_Ack, part = 1}))
	testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Dispatch, part = 2, n = 2}))
	testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Part_Ack, part = 2}))
	// M parts without eof: excess input fails, no part 3, abort is armed.
	testing.expect(t, !ctl_apply(&c, Ctl_Event{op = .Dispatch, part = 3, n = 2}))
	testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Overflow}))
	testing.expect_value(t, c.phase, Ctl_Phase.Aborting)
	testing.expect(t, !ctl_apply(&c, Ctl_Event{op = .Begin_Complete}))
	testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Abort_Result, res = .Ok}))
	testing.expect_value(t, c.abort, Upload_Abort.Succeeded)
	testing.expect(t, !ctl_apply(&c, Ctl_Event{op = .Cancel})) // terminal absorbs
	testing.expect(t, ctl_safe(&c))
}

// ---------------------------------------------------------------- preflight

@(test)
test_preflight_rejections_send_nothing :: proc(t: ^testing.T) {
	m: Mock
	mock_init(&m)
	defer mock_destroy(&m)
	cfg := mp_config()
	c := mp_client(t, &m, cfg)
	defer client_destroy(&c)
	r := Mem_Reader{}
	rd := Upload_Reader{&r, mem_read}
	o := default_upload_options()
	check :: proc(t: ^testing.T, m: ^Mock, f: Upload_Failure, want: Error) {
		testing.expect_value(t, f.err, want)
		testing.expect_value(t, f.stage, Upload_Stage.Validate)
		testing.expect_value(t, len(m.reqs), 0)
	}
	_, f := upload_reader(&c, "example-bucket", "dir/k.bin", Upload_Reader{}, o)
	check(t, &m, f, .Invalid_Input) // nil reader
	_, f = upload_reader(&c, "example-bucket", "", rd, o)
	check(t, &m, f, .Invalid_Key)
	_, f = upload_reader(&c, "Bad_Bucket", "k", rd, o)
	check(t, &m, f, .Invalid_Bucket)
	bad := o
	bad.concurrency = 0
	_, f = upload_reader(&c, "example-bucket", "k", rd, bad)
	check(t, &m, f, .Invalid_Input)
	bad.concurrency = 65
	_, f = upload_reader(&c, "example-bucket", "k", rd, bad)
	check(t, &m, f, .Invalid_Input)
	bad = o
	bad.multipart_threshold = 1 << 30
	_, f = upload_reader(&c, "example-bucket", "k", rd, bad)
	check(t, &m, f, .Invalid_Input)
	bad = o
	bad.content_type = "text/plain\r\nx-evil: 1"
	_, f = upload_reader(&c, "example-bucket", "k", rd, bad)
	check(t, &m, f, .Invalid_Header)
	// A nonexistent path is never opened when the client may not write.
	cfg.capabilities = Capabilities{.Read, .Delete}
	c2 := mp_client(t, &m, cfg)
	defer client_destroy(&c2)
	_, f = upload_file(&c2, "example-bucket", "k", "/definitely/not/here", o)
	check(t, &m, f, .Policy_Denied)
	_, f = upload_reader(&c2, "example-bucket", "k", rd, o)
	check(t, &m, f, .Policy_Denied)
	// Anonymous clients are rejected.
	cfg = mp_config()
	cfg.auth = .Anonymous
	cfg.credentials = {}
	c3 := mp_client(t, &m, cfg)
	defer client_destroy(&c3)
	_, f = upload_reader(&c3, "example-bucket", "k", rd, o)
	check(t, &m, f, .Invalid_Credentials)
	testing.expect_value(t, r.pos, 0)
}

// ---------------------------------------------------------------- reader matrix

@(private = "file")
pattern :: proc(n: int) -> []u8 {
	b := make([]u8, n, context.temp_allocator)
	for i in 0 ..< n { b[i] = u8(i % 253) }
	return b
}

@(private = "file")
concat_parts :: proc(m: ^Mock) -> []u8 {
	out := make([dynamic]u8, 0, 256, context.temp_allocator)
	for i in 1 ..= 10 {
		for r in m.reqs {
			if r.method == .PUT && part_number_of(r.uri) == i && len(r.body) > 0 {
				append(&out, ..r.body)
				break
			}
		}
	}
	return out[:]
}

@(private = "file")
run_reader_case :: proc(t: ^testing.T, data: []u8, T_: u64, chunk: int, eof_with_data: bool) {
	m: Mock
	mock_init(&m)
	defer mock_destroy(&m)
	c := mp_client(t, &m, mp_config())
	defer client_destroy(&c)
	r := Mem_Reader{data = data, chunk = chunk, eof_with_data = eof_with_data}
	m.reader = &r
	res, f := upload_reader_limits(&c, "example-bucket", "dir/k.bin", Upload_Reader{&r, mem_read}, tl_opts(T_), TL)
	defer put_result_destroy(&res, c.allocator)
	testing.expect(t, !r.violation) // never read again after EOF
	n := len(data)
	if u64(n) <= T_ {
		testing.expect_value(t, f.err, Error.None)
		testing.expect_value(t, len(m.reqs), 1)
		testing.expect_value(t, m.reqs[0].method, http.Method.PUT)
		testing.expect(t, !strings.contains(m.reqs[0].uri, "?"))
		testing.expect_value(t, len(m.reqs[0].body), n)
		testing.expect_value(t, res.size, u64(n))
		testing.expect_value(t, string(res.sha256[:]), sha_hex(data))
		return
	}
	testing.expect_value(t, m.create_read, int(T_) + 1) // Create at exactly T+1 consumed bytes
	parts := (n + 63) / 64
	if parts <= 3 {
		testing.expect_value(t, f.err, Error.None)
		testing.expect_value(t, res.size, u64(n))
		testing.expect_value(t, string(res.sha256[:]), sha_hex(data))
		testing.expect_value(t, reqs_where(&m, .PUT, "partNumber="), parts)
		testing.expect_value(t, reqs_where(&m, .POST, "uploadId="), 1)
		testing.expect_value(t, reqs_where(&m, .DELETE, "uploadId="), 0)
		testing.expect(t, string(concat_parts(&m)) == string(data))
		want := strings.concatenate({"final-", itoa_tmp(parts)}, context.temp_allocator)
		testing.expect_value(t, res.etag, want)
		return
	}
	testing.expect_value(t, f.err, Error.Limit)
	testing.expect_value(t, reqs_where(&m, .PUT, "partNumber=4"), 0)
	testing.expect_value(t, reqs_where(&m, .POST, "uploadId="), 0)
	testing.expect_value(t, reqs_where(&m, .DELETE, "uploadId="), 1)
	testing.expect_value(t, f.abort, Upload_Abort.Succeeded)
	testing.expect_value(t, res.etag, "")
}

@(test)
test_reader_matrix :: proc(t: ^testing.T) {
	for T_ in ([?]u64{0, 32, 64}) {
		for n in ([?]int{0, 1, 31, 32, 33, 64, 65, 128, 192, 193}) {
			run_reader_case(t, pattern(n), T_, 0, false)
		}
	}
}

@(test)
test_reader_short_reads_and_eof_with_data :: proc(t: ^testing.T) {
	for T_ in ([?]u64{0, 32, 64}) {
		for n in ([?]int{1, 33, 64, 65, 192, 193}) {
			run_reader_case(t, pattern(n), T_, 7, false)
			run_reader_case(t, pattern(n), T_, 0, true)
			run_reader_case(t, pattern(n), T_, 13, true)
		}
	}
}

@(test)
test_reader_failures :: proc(t: ^testing.T) {
	// Failure at byte 80 after Create (T=32): abort exactly once, no commit.
	{
		m: Mock
		mock_init(&m)
		defer mock_destroy(&m)
		c := mp_client(t, &m, mp_config())
		defer client_destroy(&c)
		r := Mem_Reader{data = pattern(150), fail_at = 80}
		_, f := upload_reader_limits(&c, "example-bucket", "dir/k.bin", Upload_Reader{&r, mem_read}, tl_opts(32), TL)
		testing.expect_value(t, f.err, Error.Unavailable)
		testing.expect_value(t, f.stage, Upload_Stage.Read)
		testing.expect_value(t, reqs_where(&m, .DELETE, "uploadId="), 1)
		testing.expect_value(t, reqs_where(&m, .POST, "uploadId="), 0)
		testing.expect_value(t, f.abort, Upload_Abort.Succeeded)
	}
	// Zero progress without EOF is a failure, not a hang.
	{
		m: Mock
		mock_init(&m)
		defer mock_destroy(&m)
		c := mp_client(t, &m, mp_config())
		defer client_destroy(&c)
		r := Mem_Reader{data = pattern(150), stall_at = 10}
		_, f := upload_reader_limits(&c, "example-bucket", "dir/k.bin", Upload_Reader{&r, mem_read}, tl_opts(32), TL)
		testing.expect_value(t, f.err, Error.File_Io)
		testing.expect_value(t, len(m.reqs), 0)
	}
}

// ---------------------------------------------------------------- cancellation

@(test)
test_cancellation :: proc(t: ^testing.T) {
	// Before any read.
	{
		m: Mock
		mock_init(&m)
		defer mock_destroy(&m)
		c := mp_client(t, &m, mp_config())
		defer client_destroy(&c)
		r := Mem_Reader{data = pattern(10), cancel_at = -1}
		o := tl_opts(32)
		o.cancel = proc(user: rawptr) -> bool { return true }
		_, f := upload_reader_limits(&c, "example-bucket", "dir/k.bin", Upload_Reader{&r, mem_read}, o, TL)
		testing.expect(t, f.cancelled)
		testing.expect_value(t, f.err, Error.Invalid_Input)
		testing.expect_value(t, r.pos, 0)
		testing.expect_value(t, len(m.reqs), 0)
	}
	// After the session exists: one abort, no commit, primary cause kept.
	{
		m: Mock
		mock_init(&m)
		defer mock_destroy(&m)
		c := mp_client(t, &m, mp_config())
		defer client_destroy(&c)
		r := Mem_Reader{data = pattern(190), chunk = 16, cancel_at = 70}
		o := tl_opts(32)
		o.cancel = mem_cancel
		o.cancel_user = &r
		_, f := upload_reader_limits(&c, "example-bucket", "dir/k.bin", Upload_Reader{&r, mem_read}, o, TL)
		testing.expect(t, f.cancelled)
		testing.expect_value(t, reqs_where(&m, .DELETE, "uploadId="), 1)
		testing.expect_value(t, reqs_where(&m, .POST, "uploadId="), 0)
		testing.expect_value(t, f.abort, Upload_Abort.Succeeded)
	}
}

// ---------------------------------------------------------------- retries, ambiguity, commit evidence

@(private = "file")
run_small_multipart :: proc(t: ^testing.T, m: ^Mock, c: ^Client, n: int) -> (Put_Result, Upload_Failure) {
	r := new(Mem_Reader, context.temp_allocator)
	r^ = Mem_Reader{data = pattern(n)}
	return upload_reader_limits(c, "example-bucket", "dir/k.bin", Upload_Reader{r, mem_read}, tl_opts(0), TL)
}

@(test)
test_part_retry_reuses_bytes_with_fresh_signature :: proc(t: ^testing.T) {
	m: Mock
	mock_init(&m)
	defer mock_destroy(&m)
	m.part_mode = 2
	m.fail_part = 1
	cfg := mp_config()
	cfg.retries = 2
	c := mp_client(t, &m, cfg)
	defer client_destroy(&c)
	res, f := run_small_multipart(t, &m, &c, 100)
	defer put_result_destroy(&res, c.allocator)
	testing.expect_value(t, f.err, Error.None)
	var_puts := make([dynamic]Req, 0, 4, context.temp_allocator)
	for r in m.reqs { if r.method == .PUT && part_number_of(r.uri) == 1 { append(&var_puts, r) } }
	testing.expect_value(t, len(var_puts), 3)
	testing.expect_value(t, string(var_puts[0].body), string(var_puts[2].body))
	testing.expect(t, field_of(var_puts[0].fields, "x-amz-date") != field_of(var_puts[2].fields, "x-amz-date"))
	testing.expect(t, field_of(var_puts[0].fields, "authorization") != field_of(var_puts[2].fields, "authorization"))
	testing.expect_value(t, m.sleeps, 2)
}

// The status is known even when the service sends more error text than the client reads.
@(test)
test_part_retries_an_oversize_503 :: proc(t: ^testing.T) {
	m: Mock
	mock_init(&m)
	defer mock_destroy(&m)
	m.part_mode = 5
	m.fail_part = 1
	c := mp_client(t, &m, mp_config())
	defer client_destroy(&c)
	res, f := run_small_multipart(t, &m, &c, 100)
	defer put_result_destroy(&res, c.allocator)
	testing.expect_value(t, f.err, Error.None)
	testing.expect_value(t, reqs_where(&m, .PUT, "partNumber=1"), 2)
	testing.expect_value(t, m.sleeps, 1)
}

@(test)
test_part_failures_are_not_blindly_retried :: proc(t: ^testing.T) {
	for mode in ([?]int{3, 4}) {
		m: Mock
		mock_init(&m)
		defer mock_destroy(&m)
		m.part_mode = mode
		m.fail_part = 1
		c := mp_client(t, &m, mp_config())
		defer client_destroy(&c)
		_, f := run_small_multipart(t, &m, &c, 100)
		testing.expect(t, f.err != .None)
		testing.expect_value(t, f.stage, Upload_Stage.Part)
		testing.expect_value(t, f.part_number, u32(1))
		testing.expect_value(t, reqs_where(&m, .PUT, "partNumber=1"), 1)
		testing.expect_value(t, reqs_where(&m, .DELETE, "uploadId="), 1)
		testing.expect_value(t, reqs_where(&m, .POST, "uploadId="), 0)
		testing.expect_value(t, f.effect, Upload_Effect.None)
	}
}

@(test)
test_lost_create_reports_session_unknown :: proc(t: ^testing.T) {
	for mode in ([?]int{1, 2, 3}) {
		m: Mock
		mock_init(&m)
		defer mock_destroy(&m)
		m.create_mode = mode
		c := mp_client(t, &m, mp_config())
		defer client_destroy(&c)
		_, f := run_small_multipart(t, &m, &c, 100)
		testing.expect_value(t, f.stage, Upload_Stage.Create)
		testing.expect_value(t, f.effect, Upload_Effect.Session_Unknown)
		testing.expect_value(t, f.abort, Upload_Abort.Unneeded)
		testing.expect_value(t, len(m.reqs), 1) // no replay of an ambiguous create
		testing.expect_value(t, reqs_where(&m, .DELETE, "uploadId="), 0)
	}
}

@(test)
test_complete_evidence :: proc(t: ^testing.T) {
	// 200 Error then success: two Complete attempts, committed.
	{
		m: Mock
		mock_init(&m)
		defer mock_destroy(&m)
		m.complete_mode = 1
		c := mp_client(t, &m, mp_config())
		defer client_destroy(&c)
		res, f := run_small_multipart(t, &m, &c, 100)
		defer put_result_destroy(&res, c.allocator)
		testing.expect_value(t, f.err, Error.None)
		testing.expect_value(t, reqs_where(&m, .POST, "uploadId="), 2)
		testing.expect_value(t, res.etag, "final-2")
		testing.expect_value(t, reqs_where(&m, .DELETE, "uploadId="), 0)
	}
	// Retry budget exhausted (R=1): exactly two attempts, then one abort.
	{
		m: Mock
		mock_init(&m)
		defer mock_destroy(&m)
		m.complete_mode = 6
		c := mp_client(t, &m, mp_config())
		defer client_destroy(&c)
		_, f := run_small_multipart(t, &m, &c, 100)
		testing.expect_value(t, reqs_where(&m, .POST, "uploadId="), 2)
		testing.expect_value(t, reqs_where(&m, .DELETE, "uploadId="), 1)
		testing.expect_value(t, f.stage, Upload_Stage.Complete)
		testing.expect_value(t, f.effect, Upload_Effect.None)
	}
	// Permanent 200 Error, bare 503, weak tag and empty 204 never prove success.
	for mode in ([?]int{2, 3, 4, 5}) {
		m: Mock
		mock_init(&m)
		defer mock_destroy(&m)
		m.complete_mode = mode
		c := mp_client(t, &m, mp_config())
		defer client_destroy(&c)
		res, f := run_small_multipart(t, &m, &c, 100)
		testing.expect(t, f.err != .None)
		testing.expect_value(t, res.etag, "")
		testing.expect_value(t, reqs_where(&m, .POST, "uploadId="), 1)
		testing.expect_value(t, reqs_where(&m, .DELETE, "uploadId="), 1)
		if mode == 2 {
			testing.expect_value(t, f.effect, Upload_Effect.None)
		} else {
			testing.expect_value(t, f.effect, Upload_Effect.Commit_Unknown)
		}
	}
}

@(test)
test_abort_outcomes :: proc(t: ^testing.T) {
	m: Mock
	mock_init(&m)
	defer mock_destroy(&m)
	m.complete_mode = 2
	m.abort_status = 404
	c := mp_client(t, &m, mp_config())
	defer client_destroy(&c)
	_, f := run_small_multipart(t, &m, &c, 100)
	testing.expect_value(t, f.abort, Upload_Abort.Failed)
	testing.expect(t, f.cleanup_failed)
	testing.expect_value(t, f.abort_status, 404)
	testing.expect_value(t, f.stage, Upload_Stage.Complete) // abort never replaces the primary error
	m2: Mock
	mock_init(&m2)
	defer mock_destroy(&m2)
	m2.complete_mode = 2
	m2.abort_fail = true
	c2 := mp_client(t, &m2, mp_config())
	defer client_destroy(&c2)
	_, f2 := run_small_multipart(t, &m2, &c2, 100)
	testing.expect_value(t, f2.abort, Upload_Abort.Unknown)
	testing.expect(t, f2.cleanup_failed)
	testing.expect_value(t, reqs_where(&m2, .DELETE, "uploadId="), 1)
}

// ---------------------------------------------------------------- opaque ids and XML

@(test)
test_opaque_id_and_tag_escaping :: proc(t: ^testing.T) {
	m: Mock
	mock_init(&m)
	defer mock_destroy(&m)
	m.tag_prefix = "a&b<c>'d"
	c := mp_client(t, &m, mp_config())
	defer client_destroy(&c)
	res, f := run_small_multipart(t, &m, &c, 100)
	defer put_result_destroy(&res, c.allocator)
	testing.expect_value(t, f.err, Error.None)
	for r in m.reqs {
		if strings.contains(r.uri, "uploadId=") {
			testing.expect(t, strings.has_suffix(r.uri, strings.concatenate({"uploadId=", MP_ID_ENC}, context.temp_allocator)))
		}
	}
	complete: Req
	for r in m.reqs { if r.method == .POST && strings.contains(r.uri, "uploadId=") { complete = r } }
	body := string(complete.body)
	testing.expect(t, strings.contains(body, "a&amp;b&lt;c&gt;"))
	testing.expect(t, !strings.contains(body, "a&b"))
	i1 := strings.index(body, "<PartNumber>1</PartNumber>")
	i2 := strings.index(body, "<PartNumber>2</PartNumber>")
	testing.expect(t, i1 >= 0 && i2 > i1)
}

@(test)
test_valid_upload_id :: proc(t: ^testing.T) {
	testing.expect(t, valid_upload_id("a b"))
	testing.expect(t, valid_upload_id(MP_ID))
	testing.expect(t, !valid_upload_id(""))
	testing.expect(t, !valid_upload_id("   "))
	testing.expect(t, !valid_upload_id("a\nb"))
	testing.expect(t, !valid_upload_id("a\x7fb"))
	testing.expect(t, !valid_upload_id("\xff"))
	testing.expect(t, !valid_upload_id(strings.repeat("x", MAX_UPLOAD_ID_BYTES + 1, context.temp_allocator)))
}

// ---------------------------------------------------------------- files

@(private = "file")
write_tmp :: proc(name: string, data: []u8) -> string {
	dir := mp_dir()
	os.make_directory_all(dir)
	path := strings.concatenate({dir, "/", name}, context.temp_allocator)
	os.remove(path)
	_ = os.write_entire_file(path, data)
	return path
}

@(private = "file")
file_opts :: proc(t_: u64, conc: int) -> Upload_Options {
	o := tl_opts(t_)
	o.concurrency = conc
	return o
}

@(test)
test_file_single_and_empty :: proc(t: ^testing.T) {
	for n in ([?]int{0, 1, 31}) {
		m: Mock
		mock_init(&m)
		defer mock_destroy(&m)
		c := mp_client(t, &m, mp_config())
		defer client_destroy(&c)
		data := pattern(n)
		path := write_tmp("single.bin", data)
		o := file_opts(32, 1)
		o.content_type = "application/epub+zip"
		res, f := upload_file_limits(&c, "example-bucket", "dir/k.bin", path, o, TL)
		defer put_result_destroy(&res, c.allocator)
		testing.expect_value(t, f.err, Error.None)
		testing.expect_value(t, len(m.reqs), 1)
		testing.expect_value(t, res.size, u64(n))
		testing.expect_value(t, string(res.sha256[:]), sha_hex(data))
		testing.expect_value(t, field_of(m.reqs[0].fields, "content-type"), "application/epub+zip")
		testing.expect_value(t, field_of(m.reqs[0].fields, "x-amz-content-sha256"), sha_hex(data))
		testing.expect_value(t, res.etag, "single")
	}
}

@(test)
test_file_multipart_parallel_reverse_replies :: proc(t: ^testing.T) {
	for conc in ([?]int{1, 2, 4}) {
		m: Mock
		mock_init(&m)
		defer mock_destroy(&m)
		m.reverse = conc > 1
		lim := Plan_Limits{min_part = 16, max_part = 1 << 20, max_parts = 10, max_workers = 64}
		c := mp_client(t, &m, mp_config())
		defer client_destroy(&c)
		data := pattern(64 * 3 + 5)
		path := write_tmp("multi.bin", data)
		res, f := upload_file_limits(&c, "example-bucket", "dir/k.bin", path, file_opts(32, conc), lim)
		defer put_result_destroy(&res, c.allocator)
		testing.expect_value(t, f.err, Error.None)
		testing.expect_value(t, reqs_where(&m, .PUT, "partNumber="), 4)
		testing.expect_value(t, res.etag, "final-4")
		testing.expect_value(t, string(res.sha256[:]), sha_hex(data))
		testing.expect_value(t, res.size, u64(len(data)))
		testing.expect(t, string(concat_parts(&m)) == string(data))
		if conc > 1 { testing.expect(t, m.peak >= 2) }
		testing.expect(t, m.peak <= conc)
		testing.expect_value(t, m.inflight, 0) // no worker survives the call
	}
}

@(private = "file")
mutate_truncate :: proc(m: ^Mock, n: int) {
	if n == 1 {
		f, err := os.open(m.file_path, {.Write})
		if err == nil {
			defer os.close(f)
			os.truncate(f, 70)
		}
	}
}

@(private = "file")
mutate_append :: proc(m: ^Mock, n: int) {
	if n == 4 {
		f, err := os.open(m.file_path, {.Write, .Append})
		if err == nil {
			os.write(f, []u8{1})
			os.close(f)
		}
	}
}

@(test)
test_file_source_changes_never_commit :: proc(t: ^testing.T) {
	lim := Plan_Limits{min_part = 16, max_part = 1 << 20, max_parts = 10, max_workers = 64}
	for mode in 0 ..< 2 {
		m: Mock
		mock_init(&m)
		defer mock_destroy(&m)
		c := mp_client(t, &m, mp_config())
		defer client_destroy(&c)
		data := pattern(64 * 3 + 5)
		path := write_tmp("changed.bin", data)
		m.file_path = path
		if mode == 0 {
			m.on_part = mutate_truncate
		} else {
			m.on_part = mutate_append
		}
		res, f := upload_file_limits(&c, "example-bucket", "dir/k.bin", path, file_opts(32, 1), lim)
		testing.expect(t, f.source_changed)
		testing.expect_value(t, f.err, Error.Invalid_Input)
		testing.expect_value(t, res.etag, "")
		testing.expect_value(t, reqs_where(&m, .POST, "uploadId="), 0)
		testing.expect_value(t, reqs_where(&m, .DELETE, "uploadId="), 1)
	}
}

// ---------------------------------------------------------------- Bukko-sized scenario

@(test)
test_bukko_epub_like_upload :: proc(t: ^testing.T) {
	// P + 4097 bytes with T=1024, P=5 MiB and two slots: two parts, tag ending -2.
	for sc in 0 ..< 2 {
		m: Mock
		mock_init(&m)
		defer mock_destroy(&m)
		c := mp_client(t, &m, mp_config())
		defer client_destroy(&c)
		P := int(MIN_MULTIPART_PART_SIZE)
		n := P + 4097
		conc := 2
		parts := 2
		if sc == 1 {
			n = 2 * P + 77
			conc = 4
			parts = 3
		}
		data := pattern(n)
		path := write_tmp("source.epub", data)
		o := default_upload_options()
		o.part_size = MIN_MULTIPART_PART_SIZE
		o.multipart_threshold = 1024
		o.concurrency = conc
		o.content_type = "application/epub+zip"
		m.reverse = true
		res, f := upload_file(&c, "example-bucket", "dir/k.bin", path, o)
		defer put_result_destroy(&res, c.allocator)
		testing.expect_value(t, f.err, Error.None)
		testing.expect_value(t, reqs_where(&m, .PUT, "partNumber="), parts)
		want := strings.concatenate({"final-", itoa_tmp(parts)}, context.temp_allocator)
		testing.expect_value(t, res.etag, want)
		testing.expect_value(t, string(res.sha256[:]), sha_hex(data))
		testing.expect_value(t, field_of(m.reqs[0].fields, "content-type"), "application/epub+zip")
		testing.expect(t, m.peak >= 2)
	}
}

// ---------------------------------------------------------------- independent signing

@(private = "file")
hmac_sha256 :: proc(key, msg: []u8) -> [32]u8 {
	ctx: hmac.Context
	hmac.init(&ctx, .SHA256, key)
	hmac.update(&ctx, msg)
	out: [32]u8
	hmac.final(&ctx, out[:])
	return out
}

@(private = "file")
bytes_of_str :: proc(s: string) -> []u8 {
	return transmute([]u8)s
}

@(private = "file")
cat :: proc(parts: ..string) -> string {
	return strings.concatenate(parts, context.temp_allocator)
}

// verify_signature rebuilds the canonical request and signature from the
// captured wire request alone.
@(private = "file")
verify_signature :: proc(t: ^testing.T, r: Req, secret, region, access: string) {
	auth := field_of(r.fields, "authorization")
	testing.expect(t, strings.has_prefix(auth, "AWS4-HMAC-SHA256 Credential="))
	cred_end := strings.index(auth, ",")
	cred := auth[len("AWS4-HMAC-SHA256 Credential="):cred_end]
	amz := field_of(r.fields, "x-amz-date")
	date := amz[:8]
	scope := cat(date, "/", region, "/s3/aws4_request")
	testing.expect_value(t, cred, cat(access, "/", scope))
	si := strings.index(auth, "SignedHeaders=")
	se := strings.index(auth[si:], ",") + si
	signed := auth[si + len("SignedHeaders="):se]
	sig := auth[strings.index(auth, "Signature=") + len("Signature="):]
	rest := r.uri[strings.index(r.uri, "://") + 3:]
	slash := strings.index(rest, "/")
	pq := rest[slash:]
	path := pq
	query := ""
	if qi := strings.index(pq, "?"); qi >= 0 {
		path = pq[:qi]
		query = pq[qi + 1:]
	}
	// Canonical query: sort pairs, add an empty value where absent.
	pairs := strings.split(query, "&", context.temp_allocator)
	if query == "" { pairs = nil }
	for &p in pairs { if !strings.contains(p, "=") { p = cat(p, "=") } }
	for i in 1 ..< len(pairs) {
		j := i
		for j > 0 && pairs[j - 1] > pairs[j] {
			pairs[j - 1], pairs[j] = pairs[j], pairs[j - 1]
			j -= 1
		}
	}
	cq := strings.join(pairs, "&", context.temp_allocator)
	ch := strings.builder_make(context.temp_allocator)
	for name in strings.split(signed, ";", context.temp_allocator) {
		strings.write_string(&ch, name)
		strings.write_string(&ch, ":")
		strings.write_string(&ch, strings.trim_space(field_of(r.fields, name)))
		strings.write_string(&ch, "\n")
	}
	method := "GET"
	switch r.method {
	case .GET: method = "GET"
	case .HEAD: method = "HEAD"
	case .PUT: method = "PUT"
	case .POST: method = "POST"
	case .PATCH: method = "PATCH"
	case .DELETE: method = "DELETE"
	}
	payload := field_of(r.fields, "x-amz-content-sha256")
	testing.expect_value(t, payload, sha_hex(r.body)) // exact body digest, empty bodies included
	canonical := cat(method, "\n", path, "\n", cq, "\n", strings.to_string(ch), "\n", signed, "\n", payload)
	sts := cat("AWS4-HMAC-SHA256\n", amz, "\n", scope, "\n", sha_hex(bytes_of_str(canonical)))
	k := hmac_sha256(bytes_of_str(cat("AWS4", secret)), bytes_of_str(date))
	k = hmac_sha256(k[:], bytes_of_str(region))
	k = hmac_sha256(k[:], bytes_of_str(cat("s3")))
	k = hmac_sha256(k[:], bytes_of_str(cat("aws4_request")))
	s := hmac_sha256(k[:], bytes_of_str(sts))
	testing.expect_value(t, sig, hex_of(s[:]))
	testing.expect_value(t, field_of(r.fields, "host"), "127.0.0.1:9")
	testing.expect_value(t, field_of(r.fields, "x-amz-security-token"), "opaque/+==")
}

@(test)
test_independent_signing_of_every_stage :: proc(t: ^testing.T) {
	m: Mock
	mock_init(&m)
	defer mock_destroy(&m)
	m.clock = 1767225598 // first mock_clock call increments to 2025-12-31T23:59:59Z, crosses midnight on the next ticks
	c := mp_client(t, &m, mp_config())
	defer client_destroy(&c)
	// Multipart (Create, Parts, Complete) and an aborted one (Abort).
	res, f := run_small_multipart(t, &m, &c, 100)
	put_result_destroy(&res, c.allocator)
	testing.expect_value(t, f.err, Error.None)
	m.complete_mode = 2
	_, f = run_small_multipart(t, &m, &c, 100)
	testing.expect(t, f.err != .None)
	// Single, with an empty body.
	res, f = run_small_multipart(t, &m, &c, 0)
	put_result_destroy(&res, c.allocator)
	testing.expect_value(t, f.err, Error.None)
	testing.expect(t, len(m.reqs) > 8)
	dates := 0
	last := ""
	for r in m.reqs {
		verify_signature(t, r, "fixture-only", "ap-northeast-1", "EXAMPLE")
		d := field_of(r.fields, "x-amz-date")[:8]
		if d != last { dates += 1 }
		last = d
	}
	testing.expect(t, dates >= 2) // region/date scope changed across midnight
	// A second client with a distinct scope is verified against its own secret.
	m2: Mock
	mock_init(&m2)
	defer mock_destroy(&m2)
	cfg := mp_config()
	cfg.region = "us-east-1"
	cfg.credentials = Credentials{"OTHER", "other-secret", "opaque/+=="}
	c2 := mp_client(t, &m2, cfg)
	defer client_destroy(&c2)
	res2, f2 := run_small_multipart(t, &m2, &c2, 100)
	put_result_destroy(&res2, c2.allocator)
	testing.expect_value(t, f2.err, Error.None)
	for r in m2.reqs { verify_signature(t, r, "other-secret", "us-east-1", "OTHER") }
}

// ---------------------------------------------------------------- differential, boundary, allocation

// ref_plan is an independent reference for plan_core. It uses 128-bit
// arithmetic with the textbook (n+d-1)/d form that the production code must
// never evaluate in 64 bits, and multiplication where production divides.
@(private = "file")
ref_plan :: proc(size: Maybe(u64), o: Upload_Options, max_upload: u64) -> (Upload_Plan, Error) {
	M :: u128(10_000)
	min_p := u128(5) << 20
	max_p := u128(5) << 30
	p, t := u128(o.part_size), u128(o.multipart_threshold)
	if max_upload == 0 || p < min_p || p > max_p { return {}, .Invalid_Input }
	if o.concurrency < 1 || o.concurrency > 64 || o.max_buffer_bytes == 0 { return {}, .Invalid_Input }
	if t > max_p { return {}, .Invalid_Input }
	budget := u128(o.max_buffer_bytes)
	per_req := u128(max_upload)
	cap_one := min(budget, per_req)
	s64, known := size.?
	if !known {
		if t > p { return {}, .Invalid_Input }
		if p > cap_one { return {}, .Limit }
		return Upload_Plan{mode = .Probe, part_size = u64(p), workers = 1, buffer_bytes = u64(p)}, .None
	}
	s := u128(s64)
	if s <= t {
		if t > cap_one { return {}, .Limit }
		return Upload_Plan{mode = .Single, part_size = u64(p), workers = 1, buffer_bytes = u64(t)}, .None
	}
	d := max(p, (s + M - 1) / M)
	if d > max_p || d > per_req { return {}, .Limit }
	n := (s + d - 1) / d
	if n < 1 || n > M { return {}, .Limit }
	w := min(u128(o.concurrency), n)
	if d * w > budget { return {}, .Limit }
	return Upload_Plan{mode = .Multipart, part_size = u64(d), part_count = u32(n), workers = int(w), buffer_bytes = u64(d * w)}, .None
}

@(private = "file")
lcg_next :: proc(s: ^u64) -> u64 {
	s^ = s^ * 6364136223846793005 + 1442695040888963407
	return s^ >> 11
}

@(test)
test_plan_differential_against_wide_reference :: proc(t: ^testing.T) {
	mib := u64(1) << 20
	gib := u64(1) << 30
	ps := [?]u64{5 * mib - 1, 5 * mib, 5 * mib + 1, 8 * mib, 100 * mib, 5 * gib - 1, 5 * gib, 5 * gib + 1}
	ts := [?]u64{0, 1, 8 * mib, 5 * gib, 5 * gib + 1}
	bs := [?]u64{0, 1, 8 * mib, 64 * mib, gib, u64(1) << 40, max(u64)}
	us := [?]u64{0, 5 * mib, 16 * mib, 64 * mib, u64(1) << 40, max(u64)}
	seed := u64(0x9E3779B97F4A7C15)
	checked, accepted := 0, 0
	for _ in 0 ..< 40_000 {
		o: Upload_Options
		o.part_size = ps[lcg_next(&seed) % u64(len(ps))]
		o.multipart_threshold = ts[lcg_next(&seed) % u64(len(ts))]
		if lcg_next(&seed) % 4 == 0 { o.multipart_threshold = o.part_size }
		o.concurrency = int(lcg_next(&seed) % 67) // 0..66 covers both edges
		o.max_buffer_bytes = bs[lcg_next(&seed) % u64(len(bs))]
		mu := us[lcg_next(&seed) % u64(len(us))]
		anchors := [?]u128{
			0, 1, u128(o.multipart_threshold), u128(o.part_size),
			u128(o.part_size) * 10_000, u128(5 * gib) * 10_000, u128(max(u64)),
		}
		s: u128
		if lcg_next(&seed) % 3 == 0 {
			s = u128(lcg_next(&seed)) << (lcg_next(&seed) % 17) // arbitrary magnitude
		} else {
			s = anchors[lcg_next(&seed) % u64(len(anchors))]
			switch lcg_next(&seed) % 3 {
			case 0:
				if s > 0 { s -= 1 }
			case 1:
				s += 1
			}
		}
		if s > u128(max(u64)) { s = u128(max(u64)) }
		size: Maybe(u64)
		if lcg_next(&seed) % 8 != 0 { size = u64(s) }
		got, ge := plan_upload(size, o, mu)
		want, we := ref_plan(size, o, mu)
		checked += 1
		if we == .None { accepted += 1 }
		ok := ge == we && got == want
		testing.expectf(t, ok, "size=%v opts=%v max_upload=%d: got %v/%v want %v/%v", size, o, mu, got, ge, want, we)
		if !ok { return }
	}
	testing.expect(t, accepted > 1000 && accepted < checked) // both outcomes are exercised
}

@(test)
test_file_threshold_boundaries :: proc(t: ^testing.T) {
	lim := Plan_Limits{min_part = 16, max_part = 1 << 20, max_parts = 10, max_workers = 64}
	for n in ([?]int{31, 32, 33}) {
		m: Mock
		mock_init(&m)
		defer mock_destroy(&m)
		c := mp_client(t, &m, mp_config())
		defer client_destroy(&c)
		data := pattern(n)
		path := write_tmp("boundary.bin", data)
		res, f := upload_file_limits(&c, "example-bucket", "dir/k.bin", path, file_opts(32, 1), lim)
		defer put_result_destroy(&res, c.allocator)
		testing.expect_value(t, f.err, Error.None)
		testing.expect_value(t, res.size, u64(n))
		testing.expect_value(t, string(res.sha256[:]), sha_hex(data))
		if n <= 32 {
			testing.expect_value(t, len(m.reqs), 1) // S <= T is one PUT without a query
			testing.expect_value(t, res.etag, "single")
		} else {
			testing.expect_value(t, len(m.reqs), 3) // Create, one part, Complete
			testing.expect_value(t, res.etag, "final-1")
			testing.expect_value(t, string(concat_parts(&m)), string(data))
		}
	}
}

@(private = "file")
mutate_rename :: proc(m: ^Mock, n: int) {
	if n == 1 {
		alt := strings.concatenate({m.file_path, ".new"}, context.temp_allocator)
		_ = os.write_entire_file(alt, transmute([]u8)string("replacement-content"))
		_ = os.rename(alt, m.file_path)
	}
}

// A replacement of the pathname after the open must not switch the handle.
@(test)
test_file_rename_replacement_keeps_handle :: proc(t: ^testing.T) {
	lim := Plan_Limits{min_part = 16, max_part = 1 << 20, max_parts = 10, max_workers = 64}
	m: Mock
	mock_init(&m)
	defer mock_destroy(&m)
	c := mp_client(t, &m, mp_config())
	defer client_destroy(&c)
	data := pattern(64 * 3 + 5)
	path := write_tmp("renamed.bin", data)
	m.file_path = path
	m.on_part = mutate_rename
	res, f := upload_file_limits(&c, "example-bucket", "dir/k.bin", path, file_opts(32, 1), lim)
	defer put_result_destroy(&res, c.allocator)
	testing.expect_value(t, f.err, Error.None)
	testing.expect(t, !f.source_changed)
	testing.expect_value(t, res.etag, "final-4")
	testing.expect_value(t, string(res.sha256[:]), sha_hex(data))
	testing.expect_value(t, string(concat_parts(&m)), string(data))
}

@(private = "file")
Mp_Fault :: struct {
	count, fail_at: int,
	fired:          bool,
	inner:          mem.Allocator,
}

@(private = "file")
mp_fault_proc :: proc(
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
	f := (^Mp_Fault)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.count += 1
		if f.count == f.fail_at {
			f.fired = true
			return nil, .Out_Of_Memory
		}
	}
	return f.inner.procedure(f.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

// Fails the k-th allocation of one single-threaded reader upload for every k
// until the run completes unharmed. Each outcome must be a clean failure with
// bounded wire effects and no leaked or foreign-freed allocation.
@(test)
test_upload_allocation_fault_sweep :: proc(t: ^testing.T) {
	for size in ([?]int{20, 100}) { // Single, then a two-part multipart
		finished := false
		committed_seen := false // some fault hit after a proven commit
		for k in 1 ..= 2000 {
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			ta := mem.tracking_allocator(&track)
			m: Mock
			mock_init(&m)
			m.alloc = ta
			f := Mp_Fault{fail_at = k, inner = ta}
			fa := mem.Allocator{procedure = mp_fault_proc, data = &f}
			c: Client
			hooks := Hooks{user = &m, clock = mock_clock, sleep = mock_sleep, transport = mock_transport}
			if client_init(&c, mp_config(), hooks, fa) == .None {
				data := pattern(size)
				rd := Mem_Reader{data = data}
				res, fl := upload_reader_limits(&c, "example-bucket", "dir/k.bin", Upload_Reader{&rd, mem_read}, tl_opts(32), TL)
				if fl.err == .None {
					testing.expect_value(t, res.size, u64(size))
					testing.expect_value(t, string(res.sha256[:]), sha_hex(data))
					want := "single" if size == 20 else "final-2"
					testing.expect_value(t, res.etag, want)
					put_result_destroy(&res, c.allocator)
					if !f.fired { finished = true }
				} else {
					testing.expect(t, f.fired) // only the injected fault can fail this upload
					testing.expect_value(t, res.etag, "")
					deletes := reqs_where(&m, .DELETE, "uploadId=")
					completes := reqs_where(&m, .POST, "uploadId=")
					singles := count_single_puts(&m)
					testing.expect(t, deletes <= 1)
					// A commit request that reached the wire is never reported as
					// "no effect": the local failure cannot erase it.
					if fl.effect == .None {
						testing.expect_value(t, completes, 0)
						testing.expect_value(t, singles, 0)
					}
					#partial switch fl.effect {
					case .Committed:
						// A proven commit disarms cleanup: no abort, no rollback claim.
						testing.expectf(t, deletes == 0, "size=%d k=%d: abort after a confirmed commit", size, k)
						testing.expect_value(t, fl.err, Error.Allocation)
						testing.expect_value(t, fl.abort, Upload_Abort.Unneeded)
						testing.expect(t, !fl.cleanup_failed)
						testing.expect(t, completes > 0 || singles > 0)
						committed_seen = true
					case .Commit_Unknown:
						testing.expect(t, completes > 0 || singles > 0)
					}
				}
				client_destroy(&c)
			}
			mock_destroy(&m)
			testing.expectf(t, len(track.allocation_map) == 0, "size=%d k=%d: %d live allocations", size, k, len(track.allocation_map))
			testing.expect_value(t, len(track.bad_free_array), 0)
			mem.tracking_allocator_destroy(&track)
			if !f.fired { break }
		}
		testing.expectf(t, finished, "size=%d never completed without a fault", size)
		testing.expectf(t, committed_seen, "size=%d: no fault ever hit after a proven commit", size)
	}
}

// Cancellation requested while a Create is being retried stops before the
// retry is authorized: one Create, no sleep, no session, no abort.
@(test)
test_cancel_observed_before_create_retry :: proc(t: ^testing.T) {
	m: Mock
	mock_init(&m)
	defer mock_destroy(&m)
	m.create_mode = 4
	cfg := mp_config()
	cfg.retries = 3
	c := mp_client(t, &m, cfg)
	defer client_destroy(&c)
	rd := Mem_Reader{data = pattern(100)}
	o := tl_opts(0)
	o.cancel = proc(user: rawptr) -> bool { return reqs_where((^Mock)(user), .POST, "uploads=") > 0 }
	o.cancel_user = &m
	res, f := upload_reader_limits(&c, "example-bucket", "dir/k.bin", Upload_Reader{&rd, mem_read}, o, TL)
	testing.expect(t, f.cancelled)
	testing.expect_value(t, f.err, Error.Invalid_Input)
	testing.expect_value(t, f.effect, Upload_Effect.None)
	testing.expect_value(t, res.etag, "")
	testing.expect_value(t, reqs_where(&m, .POST, "uploads="), 1)
	testing.expect_value(t, reqs_where(&m, .DELETE, "uploadId="), 0)
	testing.expect_value(t, m.sleeps, 0)
}

// ================================================================ round 2 regressions
// One block per review finding (odin/s3/multipart/review.md, H1-H3, M1-M5, L1-L2).

@(private = "file")
count_single_puts :: proc(m: ^Mock) -> int {
	n := 0
	for r in m.reqs { if r.method == .PUT && !strings.contains(r.uri, "?") { n += 1 } }
	return n
}

@(private = "file")
count_locked :: proc(m: ^Mock, method: http.Method, needle: string) -> int {
	sync.mutex_lock(&m.mu)
	defer sync.mutex_unlock(&m.mu)
	return reqs_where(m, method, needle)
}

@(private = "file")
cancel_after_sleep :: proc(user: rawptr) -> bool {
	return (^Mock)(user).sleeps > 0
}

@(private = "file")
cancel_after_complete_post :: proc(user: rawptr) -> bool {
	return reqs_where((^Mock)(user), .POST, "uploadId=") > 0
}

@(private = "file")
cancel_after_eof :: proc(user: rawptr) -> bool {
	return (^Mem_Reader)(user).eof_sent
}

@(private = "file")
Cancel_Count :: struct {
	calls, at: int,
}

@(private = "file")
cancel_at_call :: proc(user: rawptr) -> bool {
	c := (^Cancel_Count)(user)
	c.calls += 1
	return c.calls >= c.at
}

// ---- H1: a confirmed commit survives a later local failure -----------------
// The fault sweep above injects the failure at every allocation of the file
// path, requires that one lands after a proven Complete / Single PUT for both
// shapes, and then requires effect Committed, zero DELETE and no cleanup claim.

@(private = "file")
file3_ctl :: proc(t: ^testing.T, c: ^Ctl) {
	// A known 3-byte file in parts of 2: parts of 2 and 1, parts verified by a handle check.
	cfg := Ctl_Config{
		mode = .Multipart, known = true, size = 3, part_size = 2, part_count = 2, max_parts = 3,
		workers = 2, retries = 1, needs_check = true,
	}
	testing.expect_value(t, ctl_init(c, cfg, context.allocator), Error.None)
	evs := [?]Ctl_Event{
		{op = .Authorize, flag = true},
		{op = .Begin_Create},
		{op = .Create_Result, res = .Ok},
		{op = .Dispatch, part = 1, n = 2},
		{op = .Dispatch, part = 2, n = 1, flag = true},
		{op = .Part_Ack, part = 1},
		{op = .Part_Ack, part = 2},
		{op = .Source_Check, flag = true},
		{op = .Begin_Complete},
	}
	for ev in evs { testing.expect(t, ctl_apply(c, ev)) }
	testing.expect_value(t, c.phase, Ctl_Phase.Completing)
}

@(test)
test_ctl_commit_local_keeps_the_commit_and_never_aborts :: proc(t: ^testing.T) {
	// Multipart: a proven Complete whose local result is lost.
	{
		c: Ctl
		file3_ctl(t, &c)
		defer ctl_destroy(&c, context.allocator)
		testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Commit_Local}))
		testing.expect_value(t, c.phase, Ctl_Phase.Failed)
		testing.expect_value(t, c.effect, Upload_Effect.Committed)
		testing.expect_value(t, c.cause, Ctl_Cause.Local)
		testing.expect_value(t, c.session, Ctl_Session.Disarmed)
		testing.expect_value(t, c.abort, Upload_Abort.Unneeded)
		testing.expect_value(t, c.aborts, 0)
		testing.expect(t, c.failed && ctl_safe(&c))
		// Terminal: no abort, no second completion, nothing else.
		for op in Ctl_Op {
			testing.expect(t, !ctl_apply(&c, Ctl_Event{op = op, flag = true, res = .Ok, part = 1, n = 1}))
		}
	}
	// Single: a proven PUT whose tag could not be copied.
	{
		c: Ctl
		cfg := Ctl_Config{mode = .Single, known = true, size = 1, part_size = 2, max_parts = 3, workers = 1, retries = 1}
		testing.expect_value(t, ctl_init(&c, cfg, context.allocator), Error.None)
		defer ctl_destroy(&c, context.allocator)
		testing.expect(t, !ctl_apply(&c, Ctl_Event{op = .Commit_Local})) // nothing to commit yet
		testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Authorize, flag = true}))
		testing.expect(t, !ctl_apply(&c, Ctl_Event{op = .Commit_Local}))
		testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Probe, flag = true}))
		testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Commit_Local}))
		testing.expect_value(t, c.effect, Upload_Effect.Committed)
		testing.expect_value(t, c.session, Ctl_Session.None)
		testing.expect(t, c.failed && ctl_safe(&c))
	}
	// Only a commit in flight can be proven: not before Complete, not after a failure.
	{
		c: Ctl
		file3_ctl(t, &c)
		defer ctl_destroy(&c, context.allocator)
		testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Complete_Result, res = .Rejected}))
		testing.expect_value(t, c.phase, Ctl_Phase.Aborting)
		testing.expect(t, !ctl_apply(&c, Ctl_Event{op = .Commit_Local}))
	}
}

@(test)
test_ctl_cancel_and_complete_retry :: proc(t: ^testing.T) {
	// Cancelled while Complete was pending, then a definitive retryable rejection: stop.
	{
		c: Ctl
		file3_ctl(t, &c)
		defer ctl_destroy(&c, context.allocator)
		testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Cancel}))
		testing.expect_value(t, c.phase, Ctl_Phase.Completing) // the exchange still resolves first
		testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Complete_Result, res = .Retryable}))
		testing.expect_value(t, c.phase, Ctl_Phase.Aborting)
		testing.expect_value(t, c.cause, Ctl_Cause.Cancelled)
		testing.expect_value(t, c.completes, 1) // no second Complete
		testing.expect(t, ctl_safe(&c))
	}
	// ... but a proven commit still wins.
	{
		c: Ctl
		file3_ctl(t, &c)
		defer ctl_destroy(&c, context.allocator)
		testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Cancel}))
		testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Complete_Result, res = .Ok}))
		testing.expect_value(t, c.phase, Ctl_Phase.Succeeded)
		testing.expect_value(t, c.effect, Upload_Effect.Committed)
		testing.expect(t, ctl_safe(&c))
	}
	// Idle cancellation (after the backoff of a definitive rejection) stops before the next attempt.
	{
		c: Ctl
		file3_ctl(t, &c)
		defer ctl_destroy(&c, context.allocator)
		testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Complete_Result, res = .Retryable}))
		testing.expect_value(t, c.completes, 2)
		testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Cancel, flag = true}))
		testing.expect_value(t, c.phase, Ctl_Phase.Aborting)
		testing.expect_value(t, c.cause, Ctl_Cause.Cancelled)
		testing.expect_value(t, c.effect, Upload_Effect.None)
		testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Abort_Result, res = .Ok}))
		testing.expect(t, ctl_safe(&c))
	}
	// Create and Single: idle cancellation fails the request; a busy one only records.
	for single in ([?]bool{false, true}) {
		c: Ctl
		cfg := Ctl_Config{mode = .Probe, part_size = 2, max_parts = 3, workers = 1, retries = 2}
		if single { cfg = Ctl_Config{mode = .Single, known = true, size = 1, part_size = 2, max_parts = 3, workers = 1, retries = 2} }
		testing.expect_value(t, ctl_init(&c, cfg, context.allocator), Error.None)
		defer ctl_destroy(&c, context.allocator)
		testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Authorize, flag = true}))
		testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Probe, flag = single}))
		retry := Ctl_Event{op = .Create_Result, res = .Retryable}
		if single { retry = Ctl_Event{op = .Single_Result, res = .Retryable} }
		testing.expect(t, ctl_apply(&c, retry))
		testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Cancel})) // busy: only recorded
		testing.expect(t, !c.failed && ctl_safe(&c))
		testing.expect(t, ctl_apply(&c, Ctl_Event{op = .Cancel, flag = true})) // idle: stop
		testing.expect_value(t, c.phase, Ctl_Phase.Failed)
		testing.expect_value(t, c.cause, Ctl_Cause.Cancelled)
		testing.expect_value(t, c.effect, Upload_Effect.None)
		testing.expect(t, ctl_safe(&c))
	}
}

// ---- H2: a session whose part targets do not fit is armed and cleaned up ---

@(test)
test_eval_create_arms_session_when_part_target_does_not_fit :: proc(t: ^testing.T) {
	c: Client
	c.allocator = context.allocator
	xml := cat(
		"<InitiateMultipartUploadResult><Bucket>example-bucket</Bucket><Key>dir/k.bin</Key><UploadId>",
		xml_escape(MP_ID), "</UploadId></InitiateMultipartUploadResult>",
	)
	resp := http.Response{head = http.Head{status = 200}, body = transmute([]u8)xml}
	// The abort URI fits exactly; the longest part URI does not.
	fits := MAX_TARGET_BYTES - len("?uploadId=") - len(MP_ID_ENC)
	ev, res, err := eval_create(&c, &resp, "example-bucket", "dir/k.bin", strings.repeat("x", fits, context.temp_allocator))
	testing.expect_value(t, res, Xfer_Result.Ok)
	testing.expect_value(t, err, Error.Limit)
	testing.expect_value(t, ev.id, MP_ID)
	testing.expect_value(t, len(ev.abort_uri), MAX_TARGET_BYTES)
	evidence_destroy(&ev, c.allocator)
	// One byte more and not even the cleanup URI exists: the id cannot be used.
	ev, res, err = eval_create(&c, &resp, "example-bucket", "dir/k.bin", strings.repeat("x", fits + 1, context.temp_allocator))
	testing.expect_value(t, res, Xfer_Result.Lost)
	testing.expect_value(t, err, Error.Limit)
	testing.expect_value(t, len(ev.id), 0)
	// A short base is the normal case.
	ev, res, err = eval_create(&c, &resp, "example-bucket", "dir/k.bin", "http://h/b/k")
	testing.expect_value(t, res, Xfer_Result.Ok)
	testing.expect_value(t, err, Error.None)
	evidence_destroy(&ev, c.allocator)
}

@(test)
test_create_with_oversized_part_target_cleans_up_the_session :: proc(t: ^testing.T) {
	m: Mock
	mock_init(&m)
	defer mock_destroy(&m)
	// Size the endpoint path so that the abort URI is exactly the limit.
	pad_of :: proc(n: int) -> string { return cat("http://127.0.0.1:9/", strings.repeat("p", n, context.temp_allocator)) }
	probe_parts, pe := parse_endpoint(pad_of(100))
	testing.expect_value(t, pe, Error.None)
	t0, te := build_target(probe_parts, .Path_Style, "example-bucket", "dir/k.bin", nil, context.allocator)
	testing.expect_value(t, te, Error.None)
	base0 := len(t0.uri)
	target_destroy(&t0, context.allocator)
	want := MAX_TARGET_BYTES - len("?uploadId=") - len(MP_ID_ENC)
	cfg := mp_config()
	cfg.endpoint = pad_of(100 + (want - base0))
	c := mp_client(t, &m, cfg)
	defer client_destroy(&c)
	res, f := run_small_multipart(t, &m, &c, 100)
	defer put_result_destroy(&res, c.allocator)
	testing.expect_value(t, f.err, Error.Limit)
	testing.expect_value(t, f.stage, Upload_Stage.Create)
	testing.expect_value(t, res.etag, "")
	testing.expect_value(t, f.effect, Upload_Effect.None) // no commit, no unknown session
	testing.expect_value(t, f.abort, Upload_Abort.Succeeded) // the live session is not leaked
	testing.expect_value(t, reqs_where(&m, .POST, "uploads="), 1)
	testing.expect_value(t, reqs_where(&m, .DELETE, "uploadId="), 1)
	testing.expect_value(t, reqs_where(&m, .PUT, "partNumber="), 0)
	testing.expect_value(t, reqs_where(&m, .POST, "uploadId="), 0)
	for r in m.reqs { if r.method == .DELETE { testing.expect_value(t, len(r.uri), MAX_TARGET_BYTES) } }
}

// ---- H3: every exchange rechecks signed mode and the write capability ------

@(test)
test_run_once_rechecks_signing_and_capability :: proc(t: ^testing.T) {
	m: Mock
	mock_init(&m)
	defer mock_destroy(&m)
	c := mp_client(t, &m, mp_config())
	defer client_destroy(&c)
	tg, te := build_target(c.parts, c.addressing, "example-bucket", "dir/k.bin", nil, context.allocator)
	testing.expect_value(t, te, Error.None)
	defer target_destroy(&tg, context.allocator)
	g := Gate{op = .Put_Object, max_memory = ERROR_BODY_CAP}
	spec := Request_Spec{op = .Put_Object, method = .DELETE, target = tg, digest = EMPTY_SHA256_HEX, gate = &g}
	clock0 := m.clock
	for caps in ([?]Capabilities{{}, {.Read}, {.Read, .Delete, .List}}) {
		c.caps = caps
		info: Attempt_Info
		_, e := run_once(&c, &spec, &info)
		testing.expect_value(t, e, Error.Policy_Denied)
		testing.expect(t, !info.dispatched)
		testing.expect_value(t, info.kind, Attempt_Failure.Local)
	}
	c.caps = ALL_CAPABILITIES
	saved := c.auth
	c.auth = .Anonymous
	{
		info: Attempt_Info
		_, e := run_once(&c, &spec, &info)
		testing.expect_value(t, e, Error.Invalid_Credentials)
		testing.expect(t, !info.dispatched)
	}
	c.auth = saved
	testing.expect_value(t, len(m.reqs), 0)
	testing.expect_value(t, m.clock, clock0) // denied before the clock or the signer
	// A write-only client may run the abort of its own session.
	c.caps = Capabilities{.Write}
	info: Attempt_Info
	resp, e := run_once(&c, &spec, &info)
	testing.expect_value(t, e, Error.None)
	http.response_destroy(&resp)
	testing.expect_value(t, len(m.reqs), 1)
}

@(private = "file")
revoke_write_on_first_part :: proc(m: ^Mock, n: int) {
	if n == 1 { m.client.caps = Capabilities{.Read} }
}

@(test)
test_write_revoked_mid_upload_blocks_every_later_mutation :: proc(t: ^testing.T) {
	m: Mock
	mock_init(&m)
	defer mock_destroy(&m)
	c := mp_client(t, &m, mp_config())
	defer client_destroy(&c)
	m.client = &c
	m.on_part = revoke_write_on_first_part
	res, f := run_small_multipart(t, &m, &c, 100)
	defer put_result_destroy(&res, c.allocator)
	testing.expect_value(t, f.err, Error.Policy_Denied)
	testing.expect_value(t, f.stage, Upload_Stage.Part)
	testing.expect_value(t, f.part_number, u32(2))
	testing.expect_value(t, reqs_where(&m, .PUT, "partNumber="), 1) // only the part sent before the revocation
	testing.expect_value(t, reqs_where(&m, .POST, "uploadId="), 0)
	testing.expect_value(t, reqs_where(&m, .DELETE, "uploadId="), 0) // cleanup is a mutation too
	testing.expect_value(t, f.abort, Upload_Abort.Failed) // honest: cleanup could not be attempted
	testing.expect(t, f.cleanup_failed)
	testing.expect_value(t, f.effect, Upload_Effect.None)
}

@(test)
test_write_only_client_cleans_up_its_session :: proc(t: ^testing.T) {
	m: Mock
	mock_init(&m)
	defer mock_destroy(&m)
	m.complete_mode = 2
	cfg := mp_config()
	cfg.capabilities = Capabilities{.Write}
	c := mp_client(t, &m, cfg)
	defer client_destroy(&c)
	_, f := run_small_multipart(t, &m, &c, 100)
	testing.expect_value(t, f.stage, Upload_Stage.Complete)
	testing.expect_value(t, f.abort, Upload_Abort.Succeeded)
	testing.expect_value(t, reqs_where(&m, .DELETE, "uploadId="), 1)
}

// ---- M1: part tags are XML 1.0 safe at the Part stage ----------------------

@(test)
test_part_tag_requires_xml_safe_text :: proc(t: ^testing.T) {
	one :: proc(v: string) -> bool {
		h := []Header_Pair{{"ETag", v}}
		_, ok := part_tag(h)
		return ok
	}
	testing.expect(t, one("\"abc\""))
	testing.expect(t, one("  \"a&b<c>'d\"  "))
	testing.expect(t, one("\"\xc3\xa9\"")) // U+00E9 is a valid XML character
	testing.expect(t, !one("\"a\xef\xbf\xbeb\"")) // U+FFFE: valid UTF-8, not an XML 1.0 character
	testing.expect(t, !one("\"a\xef\xbf\xbfb\"")) // U+FFFF
	testing.expect(t, !one("\"a\xffb\"")) // invalid UTF-8
	testing.expect(t, !one("W/\"abc\"")) // weak
	testing.expect(t, !one("\"\"")) // empty
	testing.expect(t, !one("abc")) // unquoted
	_, ok := part_tag([]Header_Pair{})
	testing.expect(t, !ok) // missing
	_, ok = part_tag([]Header_Pair{{"ETag", "\"a\""}, {"etag", "\"b\""}})
	testing.expect(t, !ok) // duplicate, case-insensitive
}

@(test)
test_unsafe_part_tag_fails_at_the_part_stage :: proc(t: ^testing.T) {
	m: Mock
	mock_init(&m)
	defer mock_destroy(&m)
	m.tag_prefix = "a\xef\xbf\xbe" // U+FFFE
	c := mp_client(t, &m, mp_config())
	defer client_destroy(&c)
	_, f := run_small_multipart(t, &m, &c, 100)
	testing.expect_value(t, f.stage, Upload_Stage.Part) // not a late Limit at Complete
	testing.expect_value(t, f.part_number, u32(1))
	testing.expect_value(t, reqs_where(&m, .POST, "uploadId="), 0)
	testing.expect_value(t, reqs_where(&m, .DELETE, "uploadId="), 1)
	testing.expect_value(t, f.abort, Upload_Abort.Succeeded)
}

// ---- M2: cancellation is polled at every gap -------------------------------

@(test)
test_cancel_is_polled_before_the_source_is_opened :: proc(t: ^testing.T) {
	m: Mock
	mock_init(&m)
	defer mock_destroy(&m)
	c := mp_client(t, &m, mp_config())
	defer client_destroy(&c)
	o := file_opts(32, 1)
	o.cancel = proc(user: rawptr) -> bool { return true }
	// The path does not exist: reaching sys_open would report File_Io.
	_, f := upload_file_limits(&c, "example-bucket", "dir/k.bin", "/definitely/not/here", o, TL)
	testing.expect(t, f.cancelled)
	testing.expect_value(t, f.err, Error.Invalid_Input)
	testing.expect_value(t, f.stage, Upload_Stage.Validate)
	testing.expect_value(t, len(m.reqs), 0)
	// A real file is not even opened (the call is cheap and leaves nothing behind).
	path := write_tmp("cancel-open.bin", pattern(10))
	_, f = upload_file_limits(&c, "example-bucket", "dir/k.bin", path, o, TL)
	testing.expect(t, f.cancelled)
	testing.expect_value(t, len(m.reqs), 0)
}

@(test)
test_cancel_is_polled_before_the_large_buffers_exist :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	ta := mem.tracking_allocator(&track)
	m: Mock
	mock_init(&m)
	m.alloc = ta
	defer mock_destroy(&m)
	c: Client
	hooks := Hooks{user = &m, clock = mock_clock, sleep = mock_sleep, transport = mock_transport}
	testing.expect_value(t, client_init(&c, mp_config(), hooks, ta), Error.None)
	cc := Cancel_Count{at = 2} // first poll before the open, second after authorization
	o := default_upload_options() // one 8 MiB slot would be allocated for a reader
	o.cancel = cancel_at_call
	o.cancel_user = &cc
	rd := Mem_Reader{data = pattern(100)}
	_, f := upload_reader(&c, "example-bucket", "dir/k.bin", Upload_Reader{&rd, mem_read}, o)
	testing.expect(t, f.cancelled)
	testing.expect_value(t, cc.calls, 2)
	testing.expect_value(t, rd.pos, 0)
	testing.expect_value(t, len(m.reqs), 0)
	testing.expect(t, track.peak_memory_allocated < 1 << 20) // the 8 MiB slot was never allocated
	client_destroy(&c)
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
test_cancel_is_polled_between_the_probe_and_the_first_request :: proc(t: ^testing.T) {
	// Create: cancelled once the T+1 probe byte has been consumed.
	{
		m: Mock
		mock_init(&m)
		defer mock_destroy(&m)
		c := mp_client(t, &m, mp_config())
		defer client_destroy(&c)
		rd := Mem_Reader{data = pattern(100), cancel_at = 33}
		o := tl_opts(32)
		o.cancel = mem_cancel
		o.cancel_user = &rd
		_, f := upload_reader_limits(&c, "example-bucket", "dir/k.bin", Upload_Reader{&rd, mem_read}, o, TL)
		testing.expect(t, f.cancelled)
		testing.expect_value(t, len(m.reqs), 0)
	}
	// Single: cancelled once the reader reported EOF, before the PUT.
	{
		m: Mock
		mock_init(&m)
		defer mock_destroy(&m)
		c := mp_client(t, &m, mp_config())
		defer client_destroy(&c)
		rd := Mem_Reader{data = pattern(20)}
		o := tl_opts(32)
		o.cancel = cancel_after_eof
		o.cancel_user = &rd
		_, f := upload_reader_limits(&c, "example-bucket", "dir/k.bin", Upload_Reader{&rd, mem_read}, o, TL)
		testing.expect(t, f.cancelled)
		testing.expect_value(t, len(m.reqs), 0)
	}
}

@(test)
test_cancel_during_backoff_never_sends_another_request :: proc(t: ^testing.T) {
	cfg := mp_config()
	cfg.retries = 3
	// Create.
	{
		m: Mock
		mock_init(&m)
		defer mock_destroy(&m)
		m.create_mode = 4
		c := mp_client(t, &m, cfg)
		defer client_destroy(&c)
		o := tl_opts(0)
		o.cancel, o.cancel_user = cancel_after_sleep, &m
		rd := Mem_Reader{data = pattern(100)}
		_, f := upload_reader_limits(&c, "example-bucket", "dir/k.bin", Upload_Reader{&rd, mem_read}, o, TL)
		testing.expect(t, f.cancelled)
		testing.expect_value(t, m.sleeps, 1)
		testing.expect_value(t, reqs_where(&m, .POST, "uploads="), 1)
		testing.expect_value(t, reqs_where(&m, .DELETE, "uploadId="), 0)
		testing.expect_value(t, f.effect, Upload_Effect.None)
	}
	// Single PUT.
	{
		m: Mock
		mock_init(&m)
		defer mock_destroy(&m)
		m.single_mode = 1
		c := mp_client(t, &m, cfg)
		defer client_destroy(&c)
		o := tl_opts(32)
		o.cancel, o.cancel_user = cancel_after_sleep, &m
		rd := Mem_Reader{data = pattern(20)}
		_, f := upload_reader_limits(&c, "example-bucket", "dir/k.bin", Upload_Reader{&rd, mem_read}, o, TL)
		testing.expect(t, f.cancelled)
		testing.expect_value(t, m.sleeps, 1)
		testing.expect_value(t, count_single_puts(&m), 1)
		testing.expect_value(t, f.effect, Upload_Effect.None) // a definitive rejection, not an unknown commit
	}
	// Complete: cancellation during the sleep after a definitive rejection.
	{
		m: Mock
		mock_init(&m)
		defer mock_destroy(&m)
		m.complete_mode = 1
		c := mp_client(t, &m, cfg)
		defer client_destroy(&c)
		o := tl_opts(0)
		o.cancel, o.cancel_user = cancel_after_sleep, &m
		rd := Mem_Reader{data = pattern(100)}
		_, f := upload_reader_limits(&c, "example-bucket", "dir/k.bin", Upload_Reader{&rd, mem_read}, o, TL)
		testing.expect(t, f.cancelled)
		testing.expect_value(t, f.stage, Upload_Stage.Complete)
		testing.expect_value(t, m.sleeps, 1)
		testing.expect_value(t, reqs_where(&m, .POST, "uploadId="), 1)
		testing.expect_value(t, reqs_where(&m, .DELETE, "uploadId="), 1)
		testing.expect_value(t, f.abort, Upload_Abort.Succeeded)
		testing.expect_value(t, f.effect, Upload_Effect.None)
	}
	// Part (inline worker): cancellation during the part's own backoff.
	{
		m: Mock
		mock_init(&m)
		defer mock_destroy(&m)
		m.part_mode = 1
		m.fail_part = 1
		c := mp_client(t, &m, cfg)
		defer client_destroy(&c)
		o := tl_opts(0)
		o.cancel, o.cancel_user = cancel_after_sleep, &m
		rd := Mem_Reader{data = pattern(100)}
		_, f := upload_reader_limits(&c, "example-bucket", "dir/k.bin", Upload_Reader{&rd, mem_read}, o, TL)
		testing.expect(t, f.cancelled)
		testing.expect_value(t, reqs_where(&m, .PUT, "partNumber=1"), 1) // no PUT after the cancellation
		testing.expect_value(t, reqs_where(&m, .POST, "uploadId="), 0)
		testing.expect_value(t, reqs_where(&m, .DELETE, "uploadId="), 1)
		testing.expect_value(t, f.abort, Upload_Abort.Succeeded)
	}
}

@(test)
test_cancel_with_a_pending_complete_stops_only_after_a_definitive_rejection :: proc(t: ^testing.T) {
	cfg := mp_config()
	cfg.retries = 3
	// A definitive retryable rejection while cancelled: no second Complete.
	{
		m: Mock
		mock_init(&m)
		defer mock_destroy(&m)
		m.complete_mode = 1
		c := mp_client(t, &m, cfg)
		defer client_destroy(&c)
		o := tl_opts(0)
		o.cancel, o.cancel_user = cancel_after_complete_post, &m
		rd := Mem_Reader{data = pattern(100)}
		_, f := upload_reader_limits(&c, "example-bucket", "dir/k.bin", Upload_Reader{&rd, mem_read}, o, TL)
		testing.expect(t, f.cancelled)
		testing.expect_value(t, reqs_where(&m, .POST, "uploadId="), 1)
		testing.expect_value(t, m.sleeps, 0)
		testing.expect_value(t, reqs_where(&m, .DELETE, "uploadId="), 1)
		testing.expect_value(t, f.effect, Upload_Effect.None)
	}
	// A proven commit wins over a cancellation that only becomes visible later.
	{
		m: Mock
		mock_init(&m)
		defer mock_destroy(&m)
		c := mp_client(t, &m, cfg)
		defer client_destroy(&c)
		o := tl_opts(0)
		o.cancel, o.cancel_user = cancel_after_complete_post, &m
		rd := Mem_Reader{data = pattern(100)}
		res, f := upload_reader_limits(&c, "example-bucket", "dir/k.bin", Upload_Reader{&rd, mem_read}, o, TL)
		defer put_result_destroy(&res, c.allocator)
		testing.expect_value(t, f.err, Error.None)
		testing.expect(t, !f.cancelled)
		testing.expect_value(t, res.etag, "final-2")
		testing.expect_value(t, reqs_where(&m, .DELETE, "uploadId="), 0)
	}
}

@(private = "file")
part2_seen :: proc(m: ^Mock) -> bool {
	for q in m.reqs { if q.method == .PUT && part_number_of(q.uri) == 2 { return true } }
	return false
}

@(private = "file")
retry_sleeping :: proc(m: ^Mock) -> bool {
	return m.sleeps > 0
}

@(private = "file")
wait_until :: proc(m: ^Mock, cond: proc(m: ^Mock) -> bool) {
	for _ in 0 ..< 3000 {
		sync.mutex_lock(&m.mu)
		ok := cond(m)
		sync.mutex_unlock(&m.mu)
		if ok { return }
		time.sleep(time.Millisecond)
	}
}

// Part 1 gets a 503 and enters its backoff; part 2 fails permanently while it
// sleeps. The sleeping worker must notice the failure and send no second PUT.
@(private = "file")
race_handler :: proc(m: ^Mock, r: Req, n: int) -> Reply {
	if r.method == .PUT && strings.contains(r.uri, "partNumber=1") {
		if count_locked(m, .PUT, "partNumber=1") == 1 {
			wait_until(m, part2_seen)
			return Reply{status = 503, body = err_xml("SlowDown")}
		}
	}
	if r.method == .PUT && strings.contains(r.uri, "partNumber=2") {
		wait_until(m, retry_sleeping)
		return Reply{status = 403, body = err_xml("AccessDenied")}
	}
	return default_handler(m, r, n)
}

@(test)
test_sleeping_worker_stops_after_a_sibling_failure :: proc(t: ^testing.T) {
	lim := Plan_Limits{min_part = 16, max_part = 1 << 20, max_parts = 10, max_workers = 64}
	m: Mock
	mock_init(&m)
	defer mock_destroy(&m)
	m.handler = race_handler
	m.sleep_hold_ms = 1000 // part 2 fails while part 1 is inside its backoff, also on a busy machine
	cfg := mp_config()
	cfg.retries = 3
	c := mp_client(t, &m, cfg)
	defer client_destroy(&c)
	data := pattern(64 * 2 + 5) // three parts, two workers
	path := write_tmp("sleeper.bin", data)
	res, f := upload_file_limits(&c, "example-bucket", "dir/k.bin", path, file_opts(32, 2), lim)
	defer put_result_destroy(&res, c.allocator)
	testing.expect(t, f.err != .None)
	testing.expect_value(t, f.stage, Upload_Stage.Part)
	testing.expect_value(t, f.part_number, u32(2)) // the primary cause is kept
	testing.expect_value(t, m.sleeps, 1)
	testing.expect_value(t, reqs_where(&m, .PUT, "partNumber=1"), 1) // no PUT after the sibling failed
	testing.expect_value(t, reqs_where(&m, .POST, "uploadId="), 0)
	testing.expect_value(t, reqs_where(&m, .DELETE, "uploadId="), 1)
	testing.expect_value(t, f.abort, Upload_Abort.Succeeded)
	testing.expect_value(t, m.inflight, 0)
	testing.expect(t, m.peak >= 2) // the two parts really overlapped
}

// ---- M3: the source probe runs after the workers drain ---------------------

@(private = "file")
mutate_append_last :: proc(m: ^Mock, n: int) {
	if n == 4 {
		f, err := os.open(m.file_path, {.Write, .Append})
		if err == nil {
			os.write(f, []u8{1})
			os.close(f)
		}
	}
}

@(private = "file")
mutate_truncate_last :: proc(m: ^Mock, n: int) {
	if n == 4 {
		f, err := os.open(m.file_path, {.Write})
		if err == nil {
			defer os.close(f)
			os.truncate(f, 100)
		}
	}
}

@(test)
test_source_change_during_the_final_parts_is_seen_with_parallel_workers :: proc(t: ^testing.T) {
	lim := Plan_Limits{min_part = 16, max_part = 1 << 20, max_parts = 10, max_workers = 64}
	for mode in 0 ..< 2 {
		m: Mock
		mock_init(&m)
		defer mock_destroy(&m)
		c := mp_client(t, &m, mp_config())
		defer client_destroy(&c)
		path := write_tmp("changed-late.bin", pattern(64 * 3 + 5))
		m.file_path = path
		m.on_part = mutate_append_last if mode == 0 else mutate_truncate_last
		res, f := upload_file_limits(&c, "example-bucket", "dir/k.bin", path, file_opts(32, 2), lim)
		testing.expectf(t, f.source_changed, "mode %d", mode)
		testing.expect_value(t, f.err, Error.Invalid_Input)
		testing.expect_value(t, res.etag, "")
		testing.expect_value(t, reqs_where(&m, .POST, "uploadId="), 0) // never commits
		testing.expect_value(t, reqs_where(&m, .DELETE, "uploadId="), 1)
		testing.expect_value(t, m.inflight, 0)
	}
}

// ---- M4: lost cleanup evidence is Unknown, never Failed --------------------

@(test)
test_abort_with_lost_evidence_is_unknown :: proc(t: ^testing.T) {
	for e in ([?]http.Error{.Invalid_Framing, .Length_Mismatch, .Limit, .Allocation, .Socket_Io, .Truncated}) {
		m: Mock
		mock_init(&m)
		defer mock_destroy(&m)
		m.complete_mode = 2
		m.abort_fail = true
		m.abort_err = e
		c := mp_client(t, &m, mp_config())
		defer client_destroy(&c)
		_, f := run_small_multipart(t, &m, &c, 100)
		testing.expectf(t, f.abort == .Unknown, "http error %v: abort %v", e, f.abort)
		testing.expect(t, f.cleanup_failed)
		testing.expect_value(t, f.stage, Upload_Stage.Complete) // the primary cause is kept
		testing.expect_value(t, reqs_where(&m, .DELETE, "uploadId="), 1) // no abort retry
	}
}

@(test)
test_classify_maps_every_attempt_kind :: proc(t: ^testing.T) {
	local := Attempt_Info{dispatched = true, kind = .Local}
	for k in Req_Kind {
		testing.expect_value(t, classify(.Invalid_Response, Attempt_Info{}, k), Xfer_Result.Local) // before dispatch
		testing.expect_value(t, classify(.Tls_Validation, Attempt_Info{dispatched = true, kind = .Trust}, k), Xfer_Result.Local)
	}
	testing.expect_value(t, classify(.Invalid_Response, local, .Abort), Xfer_Result.Lost)
	testing.expect_value(t, classify(.Invalid_Response, local, .Create), Xfer_Result.Lost)
	testing.expect_value(t, classify(.Invalid_Response, local, .Single), Xfer_Result.Lost)
	testing.expect_value(t, classify(.Invalid_Response, local, .Complete), Xfer_Result.Lost)
	testing.expect_value(t, classify(.Invalid_Response, local, .Part), Xfer_Result.Rejected)
	tr := Attempt_Info{dispatched = true, kind = .Transport}
	testing.expect_value(t, classify(.Unavailable, tr, .Part), Xfer_Result.Retryable)
	testing.expect_value(t, classify(.Unavailable, tr, .Abort), Xfer_Result.Lost)
	testing.expect_value(t, classify(.Unavailable, tr, .Complete), Xfer_Result.Lost)
}

// ---- L1: degenerate private limits cannot divide by zero -------------------

@(test)
test_plan_core_rejects_degenerate_limits :: proc(t: ^testing.T) {
	o := tl_opts(0)
	good := TL
	_, e := plan_core(Maybe(u64)(100), o, 1 << 20, good)
	testing.expect_value(t, e, Error.None)
	bad := good
	bad.min_part = 0
	_, e = plan_core(Maybe(u64)(100), o, 1 << 20, bad)
	testing.expect_value(t, e, Error.Invalid_Input)
	bad = good
	bad.max_parts = 0
	_, e = plan_core(Maybe(u64)(100), o, 1 << 20, bad)
	testing.expect_value(t, e, Error.Invalid_Input)
	bad = good
	bad.max_workers = 0
	_, e = plan_core(Maybe(u64)(100), o, 1 << 20, bad)
	testing.expect_value(t, e, Error.Invalid_Input)
	_, e = plan_core(Maybe(u64)(100), o, 1 << 20, Plan_Limits{})
	testing.expect_value(t, e, Error.Invalid_Input)
	bad = good
	bad.max_part = bad.min_part - 1
	_, e = plan_core(nil, o, 1 << 20, bad)
	testing.expect_value(t, e, Error.Invalid_Input)
}

// ---- Descriptors are never leaked ------------------------------------------

@(private = "file")
S_IFSOCK :: u16(0o140000)

// These uploads use a transport hook and open only files. Other tests run
// concurrently, so allow for a few extra file descriptors.
// test_cancel_leaves_nothing counts sockets used by real requests.
@(private = "file")
open_fds :: proc() -> int {
	n := 0
	st: Stat
	for fd in 3 ..< 1024 {
		if sys_fstat(libc.int(fd), &st) == 0 && st.mode & S_IFMT != S_IFSOCK { n += 1 }
	}
	return n
}

@(test)
test_file_uploads_do_not_leak_descriptors :: proc(t: ^testing.T) {
	lim := Plan_Limits{min_part = 16, max_part = 1 << 20, max_parts = 10, max_workers = 64}
	REPEAT :: 30
	TOLERANCE :: 12
	for sc in 0 ..< 6 {
		base := open_fds()
		for _ in 0 ..< REPEAT {
			m: Mock
			mock_init(&m)
			c := mp_client(t, &m, mp_config())
			path := write_tmp(cat("fd", itoa_tmp(sc), ".bin"), pattern(64 * 3 + 5))
			m.file_path = path
			o := file_opts(32, 2)
			cc := Cancel_Count{at = 2} // first poll before the open, second after it
			switch sc {
			case 0: // success, multipart
			case 1: // success, single
				o = file_opts(1 << 20, 1)
			case 2: // detected change
				m.on_part = mutate_append_last
			case 3: // a part fails
				m.part_mode = 3
				m.fail_part = 2
			case 4: // cancelled after the open
				o.cancel, o.cancel_user = cancel_at_call, &cc
			case 5: // plan rejected after the open
				o.max_buffer_bytes = 1
			}
			res, _ := upload_file_limits(&c, "example-bucket", "dir/k.bin", path, o, lim)
			put_result_destroy(&res, c.allocator)
			client_destroy(&c)
			mock_destroy(&m)
		}
		grown := open_fds() - base
		testing.expectf(t, grown < TOLERANCE, "scenario %d leaked descriptors: %d more open after %d uploads", sc, grown, REPEAT)
	}
}

// ---- Scoped credentials: concurrent clients never share a scope -------------

@(private = "file")
Scoped_Run :: struct {
	m:   Mock,
	c:   Client,
	res: Put_Result,
	f:   Upload_Failure,
}

@(private = "file")
slow_part :: proc(m: ^Mock, n: int) {
	time.sleep(time.Millisecond) // encourage interleaving of the two uploads
}

@(private = "file")
scoped_main :: proc(data: rawptr) {
	s := (^Scoped_Run)(data)
	r := Mem_Reader{data = pattern(100)}
	s.res, s.f = upload_reader_limits(&s.c, "example-bucket", "dir/k.bin", Upload_Reader{&r, mem_read}, tl_opts(0), TL)
}

@(test)
test_concurrent_clients_keep_their_own_scopes :: proc(t: ^testing.T) {
	a := new(Scoped_Run)
	b := new(Scoped_Run)
	defer free(a)
	defer free(b)
	mock_init(&a.m)
	mock_init(&b.m)
	defer mock_destroy(&a.m)
	defer mock_destroy(&b.m)
	a.m.on_part = slow_part
	b.m.on_part = slow_part
	cfg_a := mp_config()
	cfg_b := mp_config()
	cfg_b.region = "us-east-1"
	cfg_b.credentials = Credentials{"OTHER", "other-secret", "opaque/+=="}
	ha := Hooks{user = &a.m, clock = mock_clock, sleep = mock_sleep, transport = mock_transport}
	hb := Hooks{user = &b.m, clock = mock_clock, sleep = mock_sleep, transport = mock_transport}
	testing.expect_value(t, client_init(&a.c, cfg_a, ha, context.allocator), Error.None)
	testing.expect_value(t, client_init(&b.c, cfg_b, hb, context.allocator), Error.None)
	defer client_destroy(&a.c)
	defer client_destroy(&b.c)
	ta := thread.create_and_start_with_data(a, scoped_main)
	tb := thread.create_and_start_with_data(b, scoped_main)
	thread.join(ta)
	thread.join(tb)
	thread.destroy(ta)
	thread.destroy(tb)
	testing.expect_value(t, a.f.err, Error.None)
	testing.expect_value(t, b.f.err, Error.None)
	put_result_destroy(&a.res, a.c.allocator)
	put_result_destroy(&b.res, b.c.allocator)
	testing.expect(t, len(a.m.reqs) >= 4 && len(b.m.reqs) >= 4) // Create, two parts, Complete
	for r in a.m.reqs { verify_signature(t, r, "fixture-only", "ap-northeast-1", "EXAMPLE") }
	for r in b.m.reqs { verify_signature(t, r, "other-secret", "us-east-1", "OTHER") }
}
