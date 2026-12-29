#+test
#+build darwin
package s3

import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "../../vendor/odin-http-client/odin/http"

// upload_bytes against a server that keeps the pieces it was sent: which bytes went where, how
// many requests were alive, and what the caller learns. What the hook of the progress hears is in
// transfer_progress_test.odin. That no worker can be started is not reachable from a test.

@(private = "file")
LIMITS :: Plan_Limits{min_part = 16, max_part = 1 << 26, max_parts = 7, max_workers = 64}

@(private = "file")
Net :: struct {
	data:                             []u8, // borrowed from the test
	part:                             int, // expected length of a part
	together:                         int, // a part is answered once so many requests were alive at one time
	refuse:                           int, // this part gets a 403
	busy, busy_times:                 int, // this part gets a 503 so many times
	commits:                          []int, // statuses of the committing requests, 200 after them; LOST: no answer
	hold:                             int, // this part is answered only after the cancel
	sleep_until_cancel:               bool,
	alone:                            bool, // one worker; others may have a part that they did not send yet
	cancel_at:                        int, // the cancel hook says yes from this call on; 0: never
	cancel_when:                      proc(n: ^Net) -> bool, // called under the lock
	fault:                            ^Fault, // of the client's allocator; the server does not use it
	lock:                             sync.Mutex,
	// Guarded by lock until the upload has returned.
	alive, peak:                      int,
	creates, posts, singles, deletes: int,
	tries:                            [16]int,
	good, last_ok:                    int, // parts answered with 200
	open, object:                     bool,
	polls, sleeps:                    int,
	cancelled:                        bool,
	begun_after_cancel:               int, // parts and commits
	wrong:                            string, // the first request that is not as it must be
}

@(private = "file")
LOST :: 0

@(private = "file")
wait_for :: proc(n: ^Net, ready: proc(n: ^Net) -> bool) -> bool {
	for start := time.tick_now(); time.tick_since(start) < 10 * time.Second; {
		sync.mutex_lock(&n.lock)
		ok := ready(n)
		sync.mutex_unlock(&n.lock)
		if ok { return true }
		time.sleep(time.Millisecond)
	}
	return false
}

@(private = "file")
net_cancel :: proc(user: rawptr) -> bool {
	n := (^Net)(user) // lifetime: the test owns it until the upload returns
	sync.mutex_lock(&n.lock)
	defer sync.mutex_unlock(&n.lock)
	n.polls += 1
	if n.cancel_at > 0 && n.polls >= n.cancel_at || n.cancel_when != nil && n.cancel_when(n) { n.cancelled = true }
	return n.cancelled
}

@(private = "file")
net_sleep :: proc(user: rawptr, _: u64) {
	n := (^Net)(user) // lifetime: as in net_cancel
	sync.mutex_lock(&n.lock)
	n.sleeps += 1
	sync.mutex_unlock(&n.lock)
	if n.sleep_until_cancel { wait_for(n, proc(n: ^Net) -> bool { return n.cancelled }) }
}

// net_answer decides under the lock. sent is the body of the request.
@(private = "file")
net_answer :: proc(n: ^Net, req: http.Request, part: int, sent: []u8) -> (status: int, body: string) {
	wrong :: proc(n: ^Net, what: string) -> (int, string) {
		if n.wrong == "" { n.wrong = what }
		return 400, ""
	}
	inside := len(sent) == 0 || raw_data(sent) >= raw_data(n.data) && uintptr(raw_data(sent)) + uintptr(len(sent)) <= uintptr(raw_data(n.data)) + uintptr(len(n.data))
	single := req.method == .PUT && part == 0
	switch {
	case req.method == .DELETE:
		n.deletes += 1
		if !n.open { return 404, "<Error><Code>NoSuchUpload</Code></Error>" }
		n.open = false
		return 204, ""
	case req.method == .POST && strings.has_suffix(req.uri, "?uploads="):
		n.creates += 1
		n.open = true
		return 200, "<InitiateMultipartUploadResult><Bucket>example-bucket</Bucket><Key>k</Key><UploadId>id</UploadId></InitiateMultipartUploadResult>"
	case part > 0:
		if n.cancelled && n.alone { n.begun_after_cancel += 1 }
		if part >= len(n.tries) { return wrong(n, "part number") }
		from := (part - 1) * n.part
		if from >= len(n.data) || len(sent) != min(n.part, len(n.data) - from) { return wrong(n, "length of a part") }
		if raw_data(sent) != raw_data(n.data[from:]) { return wrong(n, "bytes of a part") }
		n.tries[part] += 1
		if part == n.refuse { return 403, "<Error><Code>AccessDenied</Code></Error>" }
		if part == n.busy && n.tries[part] <= n.busy_times { return 503, "<Error><Code>SlowDown</Code></Error>" }
		return 200, ""
	}
	if n.cancelled { n.begun_after_cancel += 1 }
	if single {
		n.singles += 1
		if !inside || len(sent) != len(n.data) { return wrong(n, "bytes of the PUT") }
	} else {
		n.posts += 1
	}
	at := n.singles + n.posts - 1
	status = n.commits[at] if at < len(n.commits) else 200
	if status == 412 { return status, "<Error><Code>PreconditionFailed</Code></Error>" }
	if !single && !n.open { return 404, "<Error><Code>NoSuchUpload</Code></Error>" }
	switch status {
	case 500: // the work is done, and the server says that it failed
		n.open, n.object = false, true
		return status, "<Error><Code>InternalError</Code></Error>"
	case LOST:
		n.open, n.object = false, true
		return status, ""
	}
	n.open, n.object = false, true
	return 200, "" if single else "<CompleteMultipartUploadResult><ETag>\"made\"</ETag></CompleteMultipartUploadResult>"
}

@(private = "file")
net_transport :: proc(user: rawptr, req: http.Request, client_allocator: mem.Allocator) -> (http.Response, http.Failure) {
	n := (^Net)(user) // lifetime: as in net_cancel; every worker is joined before the upload returns
	allocator := client_allocator if n.fault == nil else n.fault.inner
	part := 0
	if at := strings.index(req.uri, "?partNumber="); at >= 0 {
		for c in req.uri[at + len("?partNumber="):] {
			if c < '0' || c > '9' { break }
			part = part * 10 + int(c - '0')
		}
	}
	sent, _ := req.source.([]u8)
	sync.mutex_lock(&n.lock)
	n.alive += 1
	n.peak = max(n.peak, n.alive)
	status, text := net_answer(n, req, part, sent)
	sync.mutex_unlock(&n.lock)
	in_time := true
	if part > 0 && n.together > 0 { in_time = wait_for(n, proc(n: ^Net) -> bool { return n.peak >= n.together }) }
	if part > 0 && part == n.hold { in_time = wait_for(n, proc(n: ^Net) -> bool { return n.cancelled }) }
	sync.mutex_lock(&n.lock)
	n.alive -= 1
	if part > 0 && status == 200 { n.good += 1 }
	if !in_time && n.wrong == "" { n.wrong = "nothing happened for 10 s" }
	sync.mutex_unlock(&n.lock)
	if !in_time { return {}, {err = .Tls_Validation, phase = .Handshake} }
	if status == LOST { return {}, {err = .Truncated, phase = .Head} }
	fields, fe := make([]http.Field, 1, allocator)
	if fe != nil { return {}, {err = .Allocation, phase = .Head} }
	fields[0] = {"ETag", "\"made\"" if part == 0 else fmt.tprintf("\"p%d\"", part)}
	r := http.Response{head = {status = status, fields = fields}, count = u64(len(text)), allocator = allocator}
	if text != "" {
		b, be := make([]u8, len(text), allocator)
		if be != nil {
			delete(fields, allocator)
			return {}, {err = .Allocation, phase = .Body}
		}
		copy(b, text)
		r.body = b
	}
	return r, {}
}

@(private = "file")
options :: proc(workers: int, threshold: u64 = 64) -> Upload_Options {
	return {part_size = 64, multipart_threshold = threshold, concurrency = workers}
}

@(private = "file")
filled :: proc(size: int) -> []u8 {
	b := make([]u8, size, context.temp_allocator)
	for &x, i in b { x = u8((u32(i) * 2654435761) >> 24) }
	return b
}

@(private = "file")
hash_of :: proc(data: []u8) -> string {
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, data)
	sum: [32]u8
	sha2.final(&h, sum[:])
	b := strings.builder_make(context.temp_allocator)
	for x in sum { fmt.sbprintf(&b, "%02x", x) }
	return strings.to_string(b)
}

@(private = "file")
client_of :: proc(t: ^testing.T, n: ^Net, cfg: Config, allocator := context.allocator) -> (c: Client, ok: bool) {
	hooks := Hooks{user = n, clock = proc(_: rawptr) -> (i64, bool) { return 1767225600, true }, sleep = net_sleep, transport = net_transport}
	e := client_init(&c, cfg, hooks, allocator)
	return c, e == .None
}

// send uploads data with one retry and the small limits, and checks what holds for every upload.
@(private = "file")
send :: proc(t: ^testing.T, name: string, n: ^Net, o: Upload_Options, lim := LIMITS) -> (Put_Result, Upload_Failure) {
	cfg := test_config()
	cfg.retries = 1
	cfg.max_upload_bytes = 64 << 20
	c, ok := client_of(t, n, cfg)
	if !testing.expect(t, ok) { return {}, {} }
	defer client_destroy(&c)
	opts := o
	if n.cancel_at > 0 || n.cancel_when != nil { opts.cancel, opts.cancel_user = net_cancel, n }
	if n.part == 0 { n.part = int(o.part_size) }
	n.alone = o.concurrency == 1
	r, f := upload_bytes_limits(&c, "example-bucket", "k", n.data, opts, lim)
	etag := strings.clone(r.etag, context.temp_allocator)
	delete(r.etag, c.allocator)
	r.etag = etag
	expect_end(t, name, n, r, f)
	return r, f
}

@(private = "file")
expect_end :: proc(t: ^testing.T, name: string, n: ^Net, result: Put_Result, f: Upload_Failure) {
	r := result
	// Nothing can be removed if the name of the upload was not learned.
	removable := n.creates == 1 && f.err != .None && f.effect != .Committed && f.effect != .Session_Unknown
	testing.expectf(t, n.wrong == "", "%s: wrong request: %s", name, n.wrong)
	testing.expectf(t, n.alive == 0, "%s: %d requests alive after the return", name, n.alive)
	testing.expectf(t, n.begun_after_cancel == 0, "%s: %d requests began after the cancel", name, n.begun_after_cancel)
	testing.expectf(t, !f.source_changed, "%s: source_changed", name)
	testing.expectf(t, n.deletes == (1 if removable else 0), "%s: %d DELETEs", name, n.deletes)
	testing.expectf(t, !n.open || f.effect == .Session_Unknown, "%s: the parts stay", name)
	if f.err == .None {
		testing.expectf(t, f == {} && n.object, "%s: %v", name, f)
		testing.expectf(t, r.has_etag && r.size == u64(len(n.data)) && string(r.sha256[:]) == hash_of(n.data), "%s: %v", name, r)
	} else {
		testing.expectf(t, r == {}, "%s: a result with an error: %v", name, r)
		testing.expectf(t, f.effect != .None || !n.object, "%s: an object that nobody told of", name)
	}
}

@(test)
test_upload_bytes_lengths :: proc(t: ^testing.T) {
	for size in ([?]int{0, 1, 63, 64, 65, 128, 129, 197}) {
		for workers in ([?]int{1, 2, 4}) {
			name := fmt.tprintf("%d bytes, %d workers", size, workers)
			n := Net{data = filled(size)}
			r, f := send(t, name, &n, options(workers))
			testing.expectf(t, f == {} && r.etag == "made", "%s: %v", name, f)
			parts := 0 if size <= 64 else (size + 63) / 64
			testing.expectf(t, n.singles == (1 if parts == 0 else 0) && n.good == parts && n.creates == min(parts, 1) && n.posts == min(parts, 1), "%s: %d %d", name, n.singles, n.good)
			// net_answer has checked that part i is the memory at 64 (i - 1).
			for tries, i in n.tries { testing.expectf(t, tries == (1 if i >= 1 && i <= parts else 0), "%s: part %d sent %d times", name, i, tries) }
		}
	}
	// Without a threshold even one byte goes in parts.
	n := Net{data = filled(1)}
	_, f := send(t, "one byte", &n, options(2, 0))
	testing.expect(t, f == {} && n.good == 1 && n.singles == 0)
}

@(test)
test_upload_bytes_parts_overlap :: proc(t: ^testing.T) {
	for workers in ([?]int{2, 4}) {
		n := Net{data = filled(197), together = workers}
		_, f := send(t, "overlap", &n, options(workers))
		testing.expect_value(t, f, Upload_Failure{})
		testing.expect_value(t, n.peak, workers)
	}
}

@(test)
test_upload_bytes_uses_no_part_buffers :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	n := Net{data = filled(10 << 20 + 5), part = 5 << 20}
	c, ok := client_of(t, &n, test_config(), mem.tracking_allocator(&track))
	if !testing.expect(t, ok) { return }
	r, f := upload_bytes(&c, "example-bucket", "k", n.data, {part_size = 5 << 20, multipart_threshold = 5 << 20, concurrency = 2})
	expect_end(t, "production limits", &n, r, f)
	testing.expect(t, f == {} && n.good == 3)
	put_result_destroy(&r, c.allocator)
	client_destroy(&c)
	testing.expectf(t, track.peak_memory_allocated < 1 << 20, "peak %d", track.peak_memory_allocated)
	testing.expect(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0)
}

// upload_file with the same options, on an existing file of the same bytes.
@(private = "file")
file_failure :: proc(t: ^testing.T, name: string, c: ^Client, bucket, key: string, data: []u8, o: Upload_Options, lim: Plan_Limits) -> Upload_Failure {
	dir := fresh_dir(strings.concatenate({"bytes-", name}, context.temp_allocator))
	defer os.remove_all(dir)
	path := strings.concatenate({dir, "/source"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(path, data) == nil)
	r, f := upload_file_limits(c, bucket, key, path, o, lim)
	if c != nil { put_result_destroy(&r, c.allocator) }
	return f
}

@(test)
test_upload_bytes_ignores_the_buffer_limit :: proc(t: ^testing.T) {
	for limit in ([?]u64{0, 1}) {
		o := options(2)
		o.max_buffer_bytes = limit
		n := Net{data = filled(197)}
		_, f := send(t, "buffer limit", &n, o)
		testing.expect_value(t, f, Upload_Failure{})
		c, ok := client_of(t, &n, test_config())
		if !testing.expect(t, ok) { return }
		defer client_destroy(&c)
		testing.expect_value(t, file_failure(t, "buffer", &c, "example-bucket", "k", n.data, o, LIMITS).err, Error.Invalid_Input if limit == 0 else .Limit)
	}
}

@(test)
test_upload_bytes_takes_longer_parts_when_needed :: proc(t: ^testing.T) {
	lim := LIMITS
	lim.max_parts = 3
	n := Net{data = filled(193), part = 65} // 65, 65 and 63 bytes
	_, f := send(t, "193 bytes in three parts", &n, options(2), lim)
	testing.expect(t, f == {} && n.good == 3)
	lim.max_part = 64
	n = {data = filled(193)}
	_, f = send(t, "no room", &n, options(2), lim)
	testing.expect_value(t, f, Upload_Failure{err = .Limit})
	testing.expect_value(t, n.creates, 0)
}

// The errors before the first request are those of upload_file.
@(test)
test_upload_bytes_refuses_like_a_file :: proc(t: ^testing.T) {
	cases := []struct {
		name:        string,
		change:      proc(cfg: ^Config, o: ^Upload_Options),
		bucket, key: string,
		want:        Error,
	} {
		{"anonymous", proc(cfg: ^Config, _: ^Upload_Options) { cfg.auth = .Anonymous; cfg.credentials = {} }, "example-bucket", "k", .Invalid_Credentials},
		{"no-write", proc(cfg: ^Config, _: ^Upload_Options) { cfg.capabilities = Capabilities{.Read} }, "example-bucket", "k", .Policy_Denied},
		{"no-worker", proc(_: ^Config, o: ^Upload_Options) { o.concurrency = 0 }, "example-bucket", "k", .Invalid_Input},
		{"many-workers", proc(_: ^Config, o: ^Upload_Options) { o.concurrency = 65 }, "example-bucket", "k", .Invalid_Input},
		{"small-part", proc(_: ^Config, o: ^Upload_Options) { o.part_size = 15 }, "example-bucket", "k", .Invalid_Input},
		{"threshold", proc(_: ^Config, o: ^Upload_Options) { o.multipart_threshold = 1 << 26 + 1 }, "example-bucket", "k", .Invalid_Input},
		{"type", proc(_: ^Config, o: ^Upload_Options) { o.content_type = "a\r\nb: c" }, "example-bucket", "k", .Invalid_Header},
		{"empty-key", proc(_: ^Config, _: ^Upload_Options) {}, "example-bucket", "", .Invalid_Key},
		{"bucket", proc(_: ^Config, _: ^Upload_Options) {}, "Bad_Bucket", "k", .Invalid_Bucket},
		{"long-part", proc(cfg: ^Config, _: ^Upload_Options) { cfg.max_upload_bytes = 63 }, "example-bucket", "k", .Limit},
	}
	for cs in cases {
		cfg, o := test_config(), options(2)
		o.max_buffer_bytes = 1 << 20
		cs.change(&cfg, &o)
		n := Net{data = filled(197)}
		c, ok := client_of(t, &n, cfg)
		if !testing.expect(t, ok, cs.name) { continue }
		defer client_destroy(&c)
		r, f := upload_bytes_limits(&c, cs.bucket, cs.key, n.data, o, LIMITS)
		testing.expectf(t, r == {} && f == Upload_Failure{err = cs.want}, "%s: %v", cs.name, f)
		file := file_failure(t, cs.name, &c, cs.bucket, cs.key, n.data, o, LIMITS)
		testing.expectf(t, file == f, "%s: a file gives %v", cs.name, file)
		testing.expectf(t, n.creates + n.singles == 0, "%s: a request was sent", cs.name)
	}
	r, f := upload_bytes(nil, "example-bucket", "k", nil, default_upload_options())
	testing.expect(t, r == {} && f == Upload_Failure{err = .Invalid_Input})
}

@(test)
test_upload_bytes_failed_parts :: proc(t: ^testing.T) {
	n := Net{data = filled(197), refuse = 2, together = 2}
	_, f := send(t, "part 2 refused", &n, options(2))
	testing.expect(t, f.err == .Access_Denied && f.stage == .Part && f.part_number == 2 && f.status == 403 && f.attempts == 1)
	testing.expect(t, f.effect == .None && f.abort == .Succeeded && !f.cancelled && n.posts == 0)

	n = {data = filled(197), busy = 1, busy_times = 2}
	_, f = send(t, "part 1 busy twice", &n, options(2))
	testing.expect(t, f.err == .Unavailable && f.part_number == 1 && f.attempts == 2 && f.retries == 1 && n.tries[1] == 2)
	testing.expect(t, f.abort == .Succeeded && n.posts == 0)

	n = {data = filled(197), busy = 1, busy_times = 1}
	_, f = send(t, "part 1 busy once", &n, options(2))
	testing.expect(t, f == {} && n.tries[1] == 2 && n.sleeps == 1)
}

// One worker, so the calls of the hook are always the same. Part 2 is repeated once.
@(test)
test_upload_bytes_cancelled_at_every_poll :: proc(t: ^testing.T) {
	for size in ([?]int{20, 197}) {
		ended := false
		for at in 1 ..= 100 {
			n := Net{data = filled(size), busy = 2, busy_times = 1, cancel_at = at}
			name := fmt.tprintf("%d bytes, poll %d", size, at)
			_, f := send(t, name, &n, options(1))
			if f.err == .None {
				testing.expectf(t, !n.cancelled, "%s: the cancel was not heard", name)
				testing.expectf(t, at > (3 if size == 20 else 12), "%s: too few polls", name)
				ended = true
				break
			}
			testing.expectf(t, f.cancelled && f.err == .Invalid_Input && f.effect == .None && n.posts == 0 && n.singles == 0, "%s: %v", name, f)
			testing.expectf(t, f.abort == (.Succeeded if n.creates == 1 else .Unneeded), "%s: abort %v", name, f.abort)
			testing.expectf(t, n.polls == at, "%s: asked %d times", name, n.polls)
		}
		testing.expect(t, ended)
	}
}

@(test)
test_upload_bytes_cancelled_with_workers :: proc(t: ^testing.T) {
	n := Net{data = filled(197), busy = 1, busy_times = 1, sleep_until_cancel = true}
	n.cancel_when = proc(n: ^Net) -> bool { return n.sleeps > 0 }
	_, f := send(t, "in the wait before a repeat", &n, options(2))
	testing.expect(t, f.cancelled && n.tries[1] == 1 && n.sleeps == 1 && n.posts == 0)

	n = {data = filled(197), cancel_when = proc(n: ^Net) -> bool { return n.good == 4 }}
	_, f = send(t, "after the last part", &n, options(2))
	testing.expect(t, f.cancelled && n.good == 4 && n.posts == 0 && f.abort == .Succeeded)

	n = {data = filled(197), hold = 1, cancel_when = proc(n: ^Net) -> bool { return n.tries[1] == 1 }}
	_, f = send(t, "while a part is on its way", &n, options(2))
	testing.expect(t, f.cancelled && n.posts == 0 && f.part_number == 0)
}

// The hook is asked before every 1 MiB that is hashed: three times before the first request, once
// before each part and before the completion, and 5, 5 and 1 times for the pieces.
@(test)
test_upload_bytes_asks_while_it_hashes :: proc(t: ^testing.T) {
	o := Upload_Options{part_size = 5 << 20, multipart_threshold = 5 << 20, concurrency = 2}
	n := Net{data = filled(10 << 20 + 5), cancel_at = 1000}
	_, f := send(t, "counted", &n, {part_size = o.part_size, multipart_threshold = o.multipart_threshold, concurrency = 1}, PROD_LIMITS)
	testing.expect_value(t, f, Upload_Failure{})
	testing.expect_value(t, n.polls, 3 + (1 + 5) + (1 + 5) + (1 + 1) + 1)

	n = {data = n.data, cancel_at = 6, hold = 1} // the second piece of part 1
	_, f = send(t, "in the hash of part 1", &n, o, PROD_LIMITS)
	testing.expect(t, f.cancelled && f.stage == .Part && n.polls == 6)
	testing.expect(t, n.tries[2] == 0 && n.tries[3] == 0 && n.posts == 0)
}

@(test)
test_upload_bytes_create_only :: proc(t: ^testing.T) {
	cases := []struct {
		name:    string,
		commits: []int,
		want:    Upload_Failure, // for parts; one PUT has another stage and no abort
	} {
		{"made", {}, {}},
		{"taken", {412}, {err = .Precondition_Failed, status = 412, attempts = 1, refusal = .Exists, abort = .Succeeded, abort_status = 204}},
		{"taken by ourselves", {500, 412}, {
			err = .Precondition_Failed, status = 412, attempts = 2, retries = 1, refusal = .Exists, effect = .Commit_Unknown,
			cleanup_failed = true, abort = .Failed, abort_err = .Not_Found_Object, abort_status = 404,
		}},
		{"lost", {LOST}, {
			err = .Unavailable, attempts = 1, effect = .Commit_Unknown,
			cleanup_failed = true, abort = .Failed, abort_err = .Not_Found_Object, abort_status = 404,
		}},
	}
	for cs in cases {
		for size in ([?]int{20, 197}) {
			n := Net{data = filled(size), commits = cs.commits}
			o := options(2)
			o.create_only = true
			_, f := send(t, cs.name, &n, o)
			want := cs.want
			if want.err != .None { want.stage = .Complete }
			if size == 20 && want.err != .None {
				want.stage, want.cleanup_failed, want.abort, want.abort_err, want.abort_status = .Put, false, .Unneeded, .None, 0
			}
			testing.expectf(t, f == want, "%s, %d bytes: got %v, want %v", cs.name, size, f, want)
		}
	}
}

// Every allocation of the client fails once. After the server has accepted the completion the
// failure says so, and before it no object exists.
@(test)
test_upload_bytes_allocation_sweep :: proc(t: ^testing.T) {
	for size in ([?]int{20, 150}) {
		ended, committed := false, false
		for k in 1 ..= 2000 {
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			fault := Fault{fail_at = k, inner = mem.tracking_allocator(&track)}
			n := Net{data = filled(size), part = 64, fault = &fault}
			c, ok := client_of(t, &n, test_config(), fault_allocator(&fault))
			if ok {
				r, f := upload_bytes_limits(&c, "example-bucket", "k", n.data, options(1), LIMITS)
				expect_end(t, fmt.tprintf("%d bytes, allocation %d", size, k), &n, r, f)
				if f.effect == .Committed {
					testing.expect(t, f.err == .Allocation && n.object)
					committed = true
				}
				ended = f.err == .None && fault.count < k
				put_result_destroy(&r, c.allocator)
				client_destroy(&c)
			}
			testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "%d bytes, allocation %d: memory", size, k)
			mem.tracking_allocator_destroy(&track)
			free_all(context.temp_allocator)
			if ended { break }
		}
		testing.expectf(t, ended && committed, "%d bytes: ended %v, committed %v", size, ended, committed)
	}
}
