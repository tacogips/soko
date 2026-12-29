#+test
#+build darwin
package s3

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "../../vendor/odin-http-client/odin/http"

// What the progress hook of a transfer hears. The servers hold requests back, so that the order of
// the answers, and in most cases every single call of the hook, is known.

@(private = "file")
Call :: struct {
	done:  u64,
	total: Maybe(u64),
}

@(private = "file")
Heard :: struct {
	calls:       [16]Call, // written by the calling thread only
	n:           int, // atomic
	last:        u64, // atomic
	thread:      int, // that made the transfer
	stray:       bool, // a call from another thread
	stop_after:  int, // cancel after so many calls; 0: never
	wait_for:    ^int, // atomic: the first call waits until this reaches wait_until
	wait_until:  int,
	wait_more:   time.Duration, // and then this long, for the client to read that answer
	waited_long: bool,
}

@(private = "file")
hear :: proc(user: rawptr, done: u64, total: Maybe(u64)) {
	h := (^Heard)(user) // lifetime: the test owns it until the transfer returns
	if sync.current_thread_id() != h.thread { h.stray = true }
	n := sync.atomic_load(&h.n)
	if n < len(h.calls) { h.calls[n] = {done, total} }
	sync.atomic_store(&h.last, done)
	sync.atomic_store(&h.n, n + 1)
	if n == 0 && h.wait_for != nil {
		h.waited_long = !reaches(h.wait_for, h.wait_until)
		time.sleep(h.wait_more)
	}
}

@(private = "file")
stop_after :: proc(user: rawptr) -> bool {
	h := (^Heard)(user) // lifetime: as in hear
	return h.stop_after > 0 && sync.atomic_load(&h.n) >= h.stop_after
}

@(private = "file")
reaches :: proc(value: ^$T, want: T) -> bool {
	start := time.tick_now()
	for sync.atomic_load(value) < want {
		if time.tick_since(start) > 10 * time.Second { return false }
		time.sleep(time.Millisecond)
	}
	return true
}

@(private = "file")
expect_heard :: proc(t: ^testing.T, name: string, h: ^Heard, want: []Call) {
	testing.expectf(t, !h.stray, "%s: a call from another thread", name)
	testing.expectf(t, h.n == len(want), "%s: %d calls, want %d: %v", name, h.n, len(want), h.calls)
	if h.n == len(want) { for c, i in want { testing.expectf(t, h.calls[i] == c, "%s: call %d is %v, want %v", name, i, h.calls[i], c) } }
}

@(private = "file")
expect_rises :: proc(t: ^testing.T, name: string, h: ^Heard, most: int) {
	testing.expectf(t, !h.stray && h.n <= most, "%s: %d calls, stray %v", name, h.n, h.stray)
	before := u64(0)
	for c in h.calls[:min(h.n, len(h.calls))] {
		testing.expectf(t, c.done > before && c.done <= (c.total.? or_else c.done), "%s: %v", name, h.calls)
		before = c.done
	}
}

// ---------------------------------------------------------------- uploads

@(private = "file")
Store :: struct {
	workers:   int, // more than one: answers come in reverse order
	size:      int,
	last_part: int,
	lose_once: int, // the first answer for this part is lost
	refuse:    int, // this part is refused
	put:       int, // status of a single PUT, 0: 200
	heard:     ^Heard, // set: an answer waits until the hook has heard all answers before it
	lose_after: ^int, // atomic: that answer is lost once this is 1; then no order is kept
	late:      ^Heard, // set: part 1 is answered when all are here, part 2 in the first call, part 3 after the second
	answered:  [8]int, // atomic
	tries:     [8]int, // atomic
}

// acked_before counts the bytes of the parts that are answered before this one.
@(private = "file")
acked_before :: proc(s: ^Store, part: int) -> u64 {
	first, rest := part, 0 // workers == 1: the parts below this one
	switch {
	case s.workers == 4:
		return u64(s.size - min(part * 64, s.size)) // the parts above it
	case s.workers == 2 && part % 2 == 0:
		first = part - 1 // the pairs below
	case s.workers == 2:
		rest = min((part + 1) * 64, s.size) - min(part * 64, s.size) // and the other one of the pair
	}
	return u64((first - 1) * 64 + rest)
}

@(private = "file")
store_transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	s := (^Store)(user) // lifetime: the test owns it until the upload returns
	status, tag, body := 200, "\"tag\"", ""
	switch {
	case req.method == .DELETE:
		status = 204
	case req.method == .POST && strings.contains(req.uri, "?uploads="):
		body = "<InitiateMultipartUploadResult><Bucket>example-bucket</Bucket><Key>k</Key><UploadId>id</UploadId></InitiateMultipartUploadResult>"
	case req.method == .POST:
		body = "<CompleteMultipartUploadResult><ETag>\"made\"</ETag></CompleteMultipartUploadResult>"
	case strings.contains(req.uri, "?partNumber="):
		at := strings.index(req.uri, "partNumber=") + len("partNumber=")
		part := int(req.uri[at] - '0') // below 8 here
		if part < 1 || part >= len(s.tries) { return {}, {err = .Invalid_Input} }
		tries := sync.atomic_add(&s.tries[part], 1) + 1
		// With two workers parts go in pairs, with four all are on their way at once.
		if s.lose_after == nil && part < s.last_part && (s.workers == 4 || s.workers == 2 && part % 2 == 1) {
			if !reaches(&s.answered[part + 1], 1) { return {}, {err = .Invalid_Input} }
		}
		if s.heard != nil && !reaches(&s.heard.last, acked_before(s, part)) { return {}, {err = .Invalid_Input} }
		// The hook waits for that part, so it must be on its way before the hook is called.
		if s.lose_after != nil && part != s.lose_once && !reaches(&s.tries[s.lose_once], 1) { return {}, {err = .Invalid_Input} }
		if part == s.lose_once && tries == 1 {
			if s.lose_after != nil && !reaches(s.lose_after, 1) { return {}, {err = .Invalid_Input} }
			return {}, {err = .Socket_Io, phase = .Head}
		}
		if s.late != nil {
			before := reaches(&s.tries[s.last_part], 1) if part == 1 else reaches(&s.late.n, part - 1)
			if !before { return {}, {err = .Invalid_Input} }
		}
		if part == s.refuse { status = 403 }
		sync.atomic_store(&s.answered[part], 1)
	case:
		if s.put != 0 { status = s.put }
	}
	fields, fe := make([]http.Field, 1, allocator)
	if fe != nil { return {}, {err = .Allocation} }
	fields[0] = {"ETag", tag}
	r := http.Response{head = {status = status, fields = fields}, count = u64(len(body)), allocator = allocator}
	if body != "" {
		r.body = make([]u8, len(body), allocator)
		copy(r.body, body)
	}
	return r, {}
}

@(private = "file")
no_sleep :: proc(_: rawptr, _: u64) {}

@(private = "file")
Bytes :: struct {
	left: []u8,
}

@(private = "file")
bytes_read :: proc(user: rawptr, dst: []u8) -> (n: int, eof: bool, err: Error) {
	b := (^Bytes)(user) // lifetime: the test owns it until the upload returns
	if len(b.left) == 0 { return 0, true, .None }
	n = copy(dst, b.left)
	b.left = b.left[n:]
	return n, false, .None
}

@(private = "file")
UPLOAD_LIMITS :: Plan_Limits{min_part = 16, max_part = 1 << 20, max_parts = 7, max_workers = 64}

// upload sends size bytes from the given source.
@(private = "file")
upload :: proc(t: ^testing.T, s: ^Store, h: ^Heard, size, workers: int, source: Upload_Source) -> Upload_Failure {
	c: Client
	cfg := test_config()
	cfg.retries = 1
	hooks := Hooks{user = s, sleep = no_sleep, transport = store_transport}
	if !testing.expect_value(t, client_init(&c, cfg, hooks), Error.None) { return {} }
	defer client_destroy(&c)
	o := default_upload_options()
	o.part_size, o.multipart_threshold, o.max_buffer_bytes, o.concurrency = 64, 32, 64 * u64(workers), workers
	o.progress, o.progress_user = hear, h
	if s.late == nil { o.cancel, o.cancel_user = stop_after, h } // the hook would wake the calling thread
	h.thread = sync.current_thread_id()
	s.workers, s.size, s.last_part = workers, size, (size + 63) / 64
	data := make([]u8, size, context.temp_allocator)
	r: Put_Result
	f: Upload_Failure
	switch source {
	case .Bytes:
		r, f = upload_bytes_limits(&c, "example-bucket", "k", data, o, UPLOAD_LIMITS)
	case .Reader:
		b := Bytes{data}
		r, f = upload_reader_limits(&c, "example-bucket", "k", {&b, bytes_read}, o, UPLOAD_LIMITS)
	case .File:
		dir := fresh_dir(fmt.tprintf("progress-up-%d-%d-%d", size, workers, h.thread))
		defer os.remove_all(dir)
		path := strings.concatenate({dir, "/source"}, context.temp_allocator)
		testing.expect(t, os.write_entire_file(path, data) == nil)
		r, f = upload_file_limits(&c, "example-bucket", "k", path, o, UPLOAD_LIMITS)
	}
	put_result_destroy(&r, c.allocator)
	return f
}

@(test)
test_upload_progress_of_a_known_size :: proc(t: ^testing.T) {
	all := u64(3 * 64 + 5)
	cases := [?]struct {
		workers: int,
		want:    []Call,
	} {
		{1, {{64, all}, {128, all}, {192, all}, {197, all}}},
		{2, {{64, all}, {128, all}, {133, all}, {197, all}}}, // parts 2, 1, 4, 3
		{4, {{5, all}, {69, all}, {133, all}, {197, all}}}, // parts 4, 3, 2, 1
	}
	for source in ([?]Upload_Source{.File, .Bytes}) {
		for cs in cases {
			h: Heard
			s := Store{heard = &h}
			testing.expect_value(t, upload(t, &s, &h, int(all), cs.workers, source), Upload_Failure{})
			expect_heard(t, fmt.tprintf("%v, %d workers", source, cs.workers), &h, cs.want)
		}
	}
}

@(test)
test_upload_progress_of_a_reader :: proc(t: ^testing.T) {
	s: Store
	h: Heard
	testing.expect_value(t, upload(t, &s, &h, 130, 1, .Reader), Upload_Failure{})
	expect_heard(t, "130 bytes", &h, {{64, nil}, {128, nil}, {130, u64(130)}})
	// The end is seen after the last full part, and then nothing is new.
	s, h = {}, {}
	testing.expect_value(t, upload(t, &s, &h, 128, 1, .Reader), Upload_Failure{})
	expect_heard(t, "128 bytes", &h, {{64, nil}, {128, nil}})
}

@(test)
test_upload_progress_of_one_put :: proc(t: ^testing.T) {
	for source in Upload_Source {
		s: Store
		h: Heard
		testing.expect_value(t, upload(t, &s, &h, 20, 1, source), Upload_Failure{})
		expect_heard(t, "one PUT", &h, {{20, u64(20)}})
		s, h = {}, {}
		testing.expect_value(t, upload(t, &s, &h, 0, 1, source), Upload_Failure{})
		expect_heard(t, "empty", &h, {})
		s, h = {put = 403}, {}
		testing.expect_value(t, upload(t, &s, &h, 20, 1, source).err, Error.Access_Denied)
		expect_heard(t, "refused", &h, {})
	}
}

@(test)
test_upload_progress_counts_a_repeated_part_once :: proc(t: ^testing.T) {
	s := Store{lose_once = 2}
	h: Heard
	testing.expect_value(t, upload(t, &s, &h, 197, 1, .File), Upload_Failure{})
	testing.expect_value(t, s.tries[2], 2)
	all := u64(197)
	expect_heard(t, "part 2 twice", &h, {{64, all}, {128, all}, {192, all}, {197, all}})
}

// The first call of the hook waits for a repeat of part 2, which needs the lock of the upload.
@(test)
test_upload_progress_holds_no_lock :: proc(t: ^testing.T) {
	for source in ([?]Upload_Source{.File, .Bytes}) {
		s := Store{lose_once = 2}
		h := Heard{wait_for = &s.tries[2], wait_until = 2}
		s.lose_after = &h.n
		testing.expect_value(t, upload(t, &s, &h, 128, 2, source), Upload_Failure{})
		testing.expect(t, !h.waited_long)
		expect_heard(t, "a waiting hook", &h, {{64, u64(128)}, {128, u64(128)}})
	}
}

// Part 2 is acknowledged while the hook hears of part 1. Nothing else wakes the calling thread, and
// part 3 is answered only after part 2 was told: the upload may not sleep on news.
@(test)
test_upload_progress_is_never_late :: proc(t: ^testing.T) {
	for source in ([?]Upload_Source{.File, .Bytes}) {
		h: Heard
		s := Store{late = &h}
		h.wait_for, h.wait_until, h.wait_more = &s.answered[2], 1, 50 * time.Millisecond
		testing.expect_value(t, upload(t, &s, &h, 133, 3, source), Upload_Failure{})
		testing.expect(t, !h.waited_long)
		expect_heard(t, fmt.tprint(source), &h, {{64, u64(133)}, {128, u64(133)}, {133, u64(133)}})
	}
}

@(test)
test_upload_progress_ends_with_the_upload :: proc(t: ^testing.T) {
	all := u64(197)
	for source in Upload_Source {
		first := Call{64, nil if source == .Reader else all}
		s := Store{refuse = 2}
		h: Heard
		f := upload(t, &s, &h, 197, 1, source)
		testing.expect(t, f.err == .Access_Denied && f.part_number == 2)
		expect_heard(t, "part 2 refused", &h, {first})
		s, h = {}, {stop_after = 1}
		f = upload(t, &s, &h, 197, 1, source)
		testing.expect(t, f.cancelled && f.abort == .Succeeded)
		expect_heard(t, "cancelled", &h, {first})
	}
	for source in ([?]Upload_Source{.File, .Bytes}) {
		for workers in ([?]int{2, 4}) {
			s := Store{refuse = 2}
			h: Heard
			testing.expect_value(t, upload(t, &s, &h, 197, workers, source).err, Error.Access_Denied)
			expect_rises(t, "refused with threads", &h, 3)
			for c in h.calls[:h.n] { testing.expect(t, c.done < 197) }
			s, h = {}, {stop_after = 1}
			testing.expect(t, upload(t, &s, &h, 197, workers, source).cancelled)
			testing.expect_value(t, h.n, 1)
		}
	}
}

// ---------------------------------------------------------------- downloads

// Blob is an object with versions: version v has sizes[v] bytes and the tag "v<v>". The GET that
// starts at moves[v] finds the next version. Each GET of a part waits until the hook has heard
// everything before it. If eager, all but the first wait only until the hook was called once.
@(private = "file")
Blob :: struct {
	sizes:   []int, // borrowed from the test
	moves:   []int, // the same; -1: never
	base:    int, // first wanted byte
	refuse:  int, // the GET that starts here ends for good; 0: none
	eager:   bool,
	heard:   ^Heard, // lifetime: the test owns it until the download returns
	version: int, // atomic
	gets:    int, // atomic
	length:  [16]u8, // text for the last HEAD, which has returned before the next
}

@(private = "file")
TAGS := [?]string{"\"v0\"", "\"v1\"", "\"v2\""}

@(private = "file")
blob_transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	b := (^Blob)(user) // lifetime: the test owns it until the download returns
	v := sync.atomic_load(&b.version)
	if req.method == .HEAD {
		fields, fe := make([]http.Field, 2, allocator)
		if fe != nil { return {}, {err = .Allocation} }
		fields[0] = {"content-length", fmt.bprintf(b.length[:], "%d", b.sizes[v])}
		fields[1] = {"etag", TAGS[v]}
		return {head = {status = 200, fields = fields}, allocator = allocator}, {}
	}
	status, first, last := 200, 0, b.sizes[v] - 1
	if text := field_of(req.headers, "range"); text != "" {
		dash := strings.index_byte(text, '-')
		if dash <= 6 { return {}, {err = .Invalid_Input} }
		f, ok_f := parse_u64_dec(text[6:dash])
		l, ok_l := parse_u64_dec(text[dash + 1:])
		if !ok_f || !ok_l || f > l || l >= 64 { return {}, {err = .Invalid_Input} }
		status, first, last = 206, int(f), int(l)
		before := u64(first - b.base)
		if b.eager { before = min(before, 1) }
		if !reaches(&b.heard.last, before) { return {}, {err = .Invalid_Input} }
	}
	sync.atomic_add(&b.gets, 1)
	if b.refuse != 0 && first == b.refuse { return {}, {err = .Tls_Validation, phase = .Handshake} }
	if first == b.moves[v] {
		v += 1
		sync.atomic_store(&b.version, v)
	}
	if field_of(req.headers, "if-match") != TAGS[v] { return {head = {status = 412}, allocator = allocator}, {} }
	buffers: [2][64]u8
	data: [64]u8
	body := data[:last - first + 1]
	fields := [?]http.Field {
		{"content-length", fmt.bprintf(buffers[0][:], "%d", len(body))}, {"etag", TAGS[v]},
		{"content-range", fmt.bprintf(buffers[1][:], "bytes %d-%d/%d", first, last, b.sizes[v])},
	}
	head := http.Head{status = status, fields = fields[:] if status == 206 else fields[:2]}
	decision := req.decide(req.user, &head)
	#partial switch decision.action {
	case .File:
		if !pwrite_all(decision.region.fd, decision.region.offset, body) { return {}, {err = .File_Io, status = status} }
	case .Stream:
		if decision.stream(req.user, body) == .Stop { return {}, {err = .Cancelled, status = status} }
	case:
		return {}, {err = .Head_Rejected, status = status}
	}
	return {head = {status = status}, count = u64(len(body)), allocator = allocator}, {}
}

@(private = "file")
download :: proc(t: ^testing.T, b: ^Blob, h: ^Heard, dir: string, opts: Parallel_Options) -> (Parallel_Result, Error) {
	c: Client
	hooks := Hooks{user = b, sleep = no_sleep, transport = blob_transport}
	if !testing.expect_value(t, client_init(&c, test_config(), hooks), Error.None) { return {}, .Invalid_Input }
	defer client_destroy(&c)
	b.heard = h
	h.thread = sync.current_thread_id()
	o := opts
	o.progress, o.progress_user, o.cancel, o.cancel_user = hear, h, stop_after, h
	f: Failure
	defer failure_destroy(&f)
	dest := strings.concatenate({dir, "/book"}, context.temp_allocator)
	r, e := download_parallel_limits(&c, "example-bucket", "book", dest, o, 1, &f)
	object_meta_destroy(&r.meta, c.allocator)
	return r, e
}

@(private = "file")
STILL := [?]int{-1, -1, -1}

@(test)
test_download_progress_by_shape :: proc(t: ^testing.T) {
	dir := fresh_dir("progress-shapes")
	defer os.remove_all(dir)
	all, seven := u64(10), u64(7)
	cases := []struct {
		name: string,
		size: int,
		base: int,
		opts: Parallel_Options,
		want: []Call,
	} {
		{"four parts", 10, 0, {part_size = 3, parallel_above = 3, workers = 1}, {{3, all}, {6, all}, {9, all}, {10, all}}},
		{"a range", 10, 2, {part_size = 3, parallel_above = 3, workers = 1, range = Range_Spec{kind = .Closed, first = 2, last = 8}},
			{{3, seven}, {6, seven}, {7, seven}}},
		{"one GET", 10, 0, {part_size = 3, workers = 1}, {{10, all}}},
		{"empty", 0, 0, {part_size = 3, workers = 1}, {}},
	}
	for cs in cases {
		b := Blob{sizes = {cs.size}, moves = STILL[:], base = cs.base}
		h: Heard
		_, e := download(t, &b, &h, dir, cs.opts)
		testing.expectf(t, e == .None, "%s: %v", cs.name, e)
		expect_heard(t, cs.name, &h, cs.want)
	}
}

// The first call of the hook waits until every part was asked for. That needs the lock of the group,
// because no part but the first is answered before that call.
@(test)
test_download_progress_holds_no_lock :: proc(t: ^testing.T) {
	dir := fresh_dir("progress-lock")
	defer os.remove_all(dir)
	for workers in ([?]int{1, 2, 4}) {
		b := Blob{sizes = {40}, moves = STILL[:], eager = true}
		h := Heard{wait_for = &b.gets, wait_until = 10}
		_, e := download(t, &b, &h, dir, {part_size = 4, parallel_above = 4, workers = workers})
		testing.expect_value(t, e, Error.None)
		testing.expect(t, !h.waited_long)
		expect_rises(t, "eager", &h, 10)
		testing.expect_value(t, h.last, u64(40))
	}
}

@(test)
test_download_progress_ends_with_the_download :: proc(t: ^testing.T) {
	dir := fresh_dir("progress-ends")
	defer os.remove_all(dir)
	opts := Parallel_Options{part_size = 3, parallel_above = 3, workers = 1}
	b := Blob{sizes = {10}, moves = STILL[:], refuse = 6}
	h: Heard
	_, e := download(t, &b, &h, dir, opts)
	testing.expect_value(t, e, Error.Tls_Validation)
	expect_heard(t, "refused at 6", &h, {{3, u64(10)}, {6, u64(10)}})
	b, h = {sizes = {10}, moves = STILL[:]}, {stop_after = 1}
	_, e = download(t, &b, &h, dir, opts)
	testing.expect_value(t, e, Error.Invalid_Input)
	expect_heard(t, "cancelled", &h, {{3, u64(10)}})
}

@(test)
test_download_progress_with_reused_parts :: proc(t: ^testing.T) {
	dir := fresh_dir("progress-resume")
	defer os.remove_all(dir)
	opts := Parallel_Options{part_size = 3, workers = 1, resume = true}
	b := Blob{sizes = {10}, moves = STILL[:], refuse = 6}
	h: Heard
	_, e := download(t, &b, &h, dir, opts)
	testing.expect_value(t, e, Error.Tls_Validation)
	b, h = {sizes = {10}, moves = STILL[:]}, {}
	r, e2 := download(t, &b, &h, dir, opts)
	testing.expect_value(t, e2, Error.None)
	testing.expect(t, r.reused == 6 && b.gets == 2)
	expect_rises(t, "resumed", &h, 4)
	testing.expect_value(t, h.calls[max(h.n, 1) - 1], Call{10, u64(10)})
}

// A longer object follows, then a shorter one. What was said is never taken back, so the last
// rounds are silent until they pass it.
@(test)
test_download_progress_over_restarts :: proc(t: ^testing.T) {
	dir := fresh_dir("progress-restarts")
	defer os.remove_all(dir)
	b := Blob{sizes = {10, 14, 6}, moves = {8, 12, -1}}
	h: Heard
	r, e := download(t, &b, &h, dir, {part_size = 4, parallel_above = 4, workers = 1, restarts = 2})
	testing.expect_value(t, e, Error.None)
	testing.expect(t, r.restarts == 2 && r.downloaded == 6)
	expect_heard(t, "three rounds", &h, {{4, u64(10)}, {8, u64(10)}, {12, u64(14)}})
}
