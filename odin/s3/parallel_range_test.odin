#+test
package s3

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "../../vendor/odin-http-client/odin/http"
import "../sigv4"

@(private = "file")
Fault_Kind :: enum {
	None, Busy_Once, Cut_Once, Changed, Bad_Total, Cancel_Body,
}

@(private = "file")
MAX_GETS :: 8

// Span_Server serves an object of `size` bytes. A fault hits the GET that starts at `at`.
@(private = "file")
Span_Server :: struct {
	size, at:  int,
	fault:     Fault_Kind,
	lock:      sync.Mutex,
	heads:     int, // guarded by lock, like the next three
	gets:      int,
	hits:      int, // GETs that start at `at`
	ranges:    [MAX_GETS][32]u8,
	cancelled: bool, // atomic
}

@(private = "file")
object_byte :: proc(i: int) -> u8 { return u8(i * 19 + 3) }

@(private = "file")
span_cancel :: proc(user: rawptr) -> bool {
	// lifetime: the test owns the server until the download returns.
	return sync.atomic_load(&(^Span_Server)(user).cancelled)
}

@(private = "file")
span_sleep :: proc(_: rawptr, _: u64) {}

@(private = "file")
range_text :: proc(s: ^Span_Server, i: int) -> string {
	return string(cstring(&s.ranges[i][0]))
}

@(private = "file")
span_transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	// lifetime: the test owns the server, and the exchange owns the gate.
	s := (^Span_Server)(user)
	buffers: [3][64]u8
	if req.method == .HEAD {
		sync.mutex_lock(&s.lock)
		s.heads += 1
		sync.mutex_unlock(&s.lock)
		text := fmt.bprintf(buffers[0][:], "%d", s.size)
		fields := [?]http.Field{{"content-length", text}, {"etag", "\"v1\""}}
		head := http.Head{status = 200, fields = fields[:]}
		if req.decide(req.user, &head).action != .Memory { return {}, {err = .Head_Rejected, status = 200} }
		kept, ae := make([]http.Field, len(fields), allocator)
		if ae != nil { return {}, {err = .Allocation} }
		// The text of the length must outlive this frame. Every size here has a literal.
		kept[0], kept[1] = {"content-length", "10" if s.size == 10 else "0"}, fields[1]
		return {head = {status = 200, fields = kept}, allocator = allocator}, {}
	}

	text := field_of(req.headers, "range")
	dash := strings.index_byte(text, '-')
	if req.method != .GET || field_of(req.headers, "if-match") != "\"v1\"" || dash <= 6 { return {}, {err = .Invalid_Input} }
	f, ok_f := parse_u64_dec(text[len("bytes="):dash])
	l, ok_l := parse_u64_dec(text[dash + 1:])
	if !ok_f || !ok_l || f > l || l >= u64(s.size) { return {}, {err = .Invalid_Input} }
	first, last := int(f), int(l)
	sync.mutex_lock(&s.lock)
	if s.gets < MAX_GETS { copy(s.ranges[s.gets][:31], text) }
	s.gets += 1
	if first == s.at { s.hits += 1 }
	hit := s.hits if first == s.at else 0
	sync.mutex_unlock(&s.lock)

	status, total := 206, s.size
	#partial switch s.fault if hit > 0 else .None {
	case .Busy_Once: if hit == 1 { status = 503 }
	case .Changed: status = 412
	case .Bad_Total: total += 1
	}
	fields := [?]http.Field {
		{"content-range", fmt.bprintf(buffers[0][:], "bytes %d-%d/%d", first, last, total)},
		{"content-length", fmt.bprintf(buffers[1][:], "%d", last - first + 1)},
		{"etag", "\"v1\""},
	}
	head := http.Head{status = status, fields = fields[:]}
	decision := req.decide(req.user, &head)
	if status != 206 { return {head = {status = status}, allocator = allocator}, {} }
	if decision.action == .Reject { return {}, {err = .Head_Rejected, status = status} }
	data := buffers[2][:last - first + 1]
	for &b, i in data { b = object_byte(first + i) }
	if decision.expected != Maybe(u64)(u64(len(data))) { return {}, {err = .Length_Mismatch, status = status} }
	if decision.action == .File {
		if !pwrite_all(decision.region.fd, decision.region.offset, data) { return {}, {err = .File_Io, status = status} }
		return {head = {status = status}, count = u64(len(data)), allocator = allocator}, {}
	}
	if decision.action != .Stream { return {}, {err = .Invalid_Input, status = status} }
	if decision.stream(req.user, data[:1]) == .Stop { return {}, {err = .Cancelled, status = status} }
	#partial switch s.fault if hit > 0 else .None {
	case .Cut_Once: if hit == 1 { return {}, {err = .Truncated, status = status, committed = 1} }
	case .Cancel_Body:
		sync.atomic_store(&s.cancelled, true)
		group := (^Gate)(req.user).part.group // lifetime: the download retains the group through the exchange.
		start := time.tick_now()
		for !sync.atomic_load(&group.stop) {
			if time.tick_since(start) > 5 * time.Second { return {}, {err = .Invalid_Input, status = status} }
			time.sleep(time.Millisecond)
		}
	}
	if len(data) > 1 && decision.stream(req.user, data[1:]) == .Stop { return {}, {err = .Cancelled, status = status} }
	return {head = {status = status}, count = u64(len(data)), allocator = allocator}, {}
}

// Span_Case is one download. first and last are the bytes that the file must hold.
@(private = "file")
Span_Case :: struct {
	name:                       string,
	range:                      Range_Spec,
	size:                       int, // zero: 10
	above, cap:                 u64, // zero above: 4
	digest_first, digest_last:  int, // expected digest of these bytes, none if both are zero
	at:                         int,
	fault:                      Fault_Kind,
	first, last:                int,
	parts:                      u64,
	err:                        Error,
	part_number:                u64,
	attempts, heads, gets:      int,
	cancelled, mismatch:        bool,
	ranges:                     []string, // with one worker, nil: not compared
}

@(private = "file")
bytes_of :: proc(first, last: int, buffer: []u8) -> []u8 {
	out := buffer[:last - first + 1]
	for &b, i in out { b = object_byte(first + i) }
	return out
}

@(private = "file")
run_span :: proc(t: ^testing.T, item: Span_Case, workers: int) {
	dir := fresh_dir(fmt.tprintf("span-%s-%d", item.name, workers))
	defer os.remove_all(dir)
	dest := strings.concatenate({dir, "/out.bin"}, context.temp_allocator)
	if !testing.expect(t, os.write_entire_file(dest, "old") == nil) { return }
	server := Span_Server{size = 0 if item.size < 0 else 10, at = item.at, fault = item.fault}
	// lifetime: this call owns the server and the allocator until the client is destroyed.
	locked: mem.Mutex_Allocator
	mem.mutex_allocator_init(&locked, context.allocator)
	hooks := Hooks{user = &server, transport = span_transport, sleep = span_sleep}
	cfg := test_config()
	cfg.retries = 1
	c: Client
	if !testing.expect_value(t, client_init(&c, cfg, hooks, mem.mutex_allocator(&locked)), Error.None) { return }
	defer client_destroy(&c)
	opts := Parallel_Options{
		part_size = 4, parallel_above = item.above if item.above != 0 else 4, workers = workers, max_bytes = item.cap,
		cancel = span_cancel, cancel_user = &server, range = item.range,
	}
	buffer: [10]u8
	hex: [64]u8
	if item.digest_last > 0 {
		hex = sigv4.digest_hex(sigv4.sha256(bytes_of(item.digest_first, item.digest_last, buffer[:])))
		opts.expected_sha256 = string(hex[:])
	}
	f: Failure
	defer failure_destroy(&f)
	r, e := download_parallel_limits(&c, "example-bucket", "book", dest, opts, 1, &f)
	defer parallel_result_destroy(&r, c.allocator)
	data, re := os.read_entire_file(dest, context.temp_allocator)
	testing.expect(t, re == nil && dir_count(dir) == 1, item.name)
	testing.expectf(t, e == item.err, "%s: %v", item.name, e)
	testing.expectf(t, server.heads == item.heads && (workers > 1 && item.err != .None || server.gets == item.gets),
		"%s: %d HEAD, %d GET", item.name, server.heads, server.gets)
	if e == .None {
		want := bytes_of(item.first, item.last, buffer[:])
		testing.expectf(t, string(data) == string(want), "%s: %v, want %v", item.name, data, want)
		testing.expectf(t, r.downloaded == u64(len(want)) && r.meta.length == 10 && r.parts == item.parts, "%s: %v", item.name, r)
		testing.expect_value(t, r.verified, item.digest_last > 0)
	} else {
		testing.expectf(t, string(data) == "old" && r.downloaded == 0, "%s: %v", item.name, data)
		testing.expectf(t, f.part_number == item.part_number && f.attempts == item.attempts, "%s: part %d after %d attempts", item.name, f.part_number, f.attempts)
		testing.expectf(t, f.cancelled == item.cancelled && f.digest_mismatch == item.mismatch, "%s: %v", item.name, f)
	}
	if workers == 1 {
		for want, i in item.ranges { testing.expectf(t, range_text(&server, i) == want, "%s: GET %d of %s", item.name, i, range_text(&server, i)) }
	}
}

@(test)
test_parallel_range_transfer :: proc(t: ^testing.T) {
	three := []string{"bytes=1-4", "bytes=5-8", "bytes=9-9"}
	cases := []Span_Case {
		{name = "closed", range = {kind = .Closed, first = 1, last = 9}, first = 1, last = 9, parts = 3, heads = 1, gets = 3, ranges = three},
		{name = "open", range = {kind = .Open, first = 1}, first = 1, last = 9, parts = 3, heads = 1, gets = 3, ranges = three},
		{name = "suffix", range = {kind = .Suffix, count = 9}, first = 1, last = 9, parts = 3, heads = 1, gets = 3, ranges = three},
		{name = "clamped", range = {kind = .Closed, first = 2, last = 20}, first = 2, last = 9, parts = 2, heads = 1, gets = 2,
			ranges = {"bytes=2-5", "bytes=6-9"}},
		{name = "everything", range = {kind = .Open}, first = 0, last = 9, parts = 3, heads = 1, gets = 3,
			ranges = {"bytes=0-3", "bytes=4-7", "bytes=8-9"}},
		{name = "digest", range = {kind = .Closed, first = 1, last = 9}, digest_first = 1, digest_last = 9, first = 1, last = 9,
			parts = 3, heads = 1, gets = 3, ranges = three},
		{name = "small", range = {kind = .Closed, first = 3, last = 5}, first = 3, last = 5, heads = 1, gets = 1, ranges = {"bytes=3-5"}},
		{name = "small-digest", range = {kind = .Closed, first = 3, last = 5}, digest_first = 3, digest_last = 5, first = 3, last = 5,
			heads = 1, gets = 1, ranges = {"bytes=3-5"}},
		{name = "not-above", range = {kind = .Closed, first = 1, last = 9}, above = 9, first = 1, last = 9, heads = 1, gets = 1,
			ranges = {"bytes=1-9"}},
		{name = "at-cap", range = {kind = .Closed, first = 1, last = 9}, cap = 9, first = 1, last = 9, parts = 3, heads = 1, gets = 3},
		{name = "busy", range = {kind = .Closed, first = 1, last = 9}, at = 5, fault = .Busy_Once, first = 1, last = 9,
			parts = 3, heads = 1, gets = 4, ranges = {"bytes=1-4", "bytes=5-8", "bytes=5-8", "bytes=9-9"}},
		{name = "cut", range = {kind = .Closed, first = 1, last = 9}, at = 5, fault = .Cut_Once, first = 1, last = 9,
			parts = 3, heads = 1, gets = 4, ranges = {"bytes=1-4", "bytes=5-8", "bytes=5-8", "bytes=9-9"}},
	}
	for item in cases {
		run_span(t, item, 1)
		run_span(t, item, 3)
	}
}

@(test)
test_parallel_range_refused :: proc(t: ^testing.T) {
	// Nothing of these reaches a GET or creates a stage; a malformed range does not reach the HEAD.
	cases := []Span_Case {
		{name = "backwards", range = {kind = .Closed, first = 5, last = 2}, err = .Invalid_Input},
		{name = "empty-suffix", range = {kind = .Suffix}, err = .Invalid_Input},
		{name = "after-end", range = {kind = .Open, first = 10}, err = .Invalid_Range, heads = 1},
		{name = "empty-open", range = {kind = .Open}, size = -1, err = .Invalid_Range, heads = 1},
		{name = "empty-last", range = {kind = .Suffix, count = 3}, size = -1, err = .Invalid_Range, heads = 1},
		{name = "over-cap", range = {kind = .Closed, first = 1, last = 9}, cap = 8, err = .Limit, heads = 1},
	}
	for item in cases { run_span(t, item, 2) }
}

@(test)
test_parallel_range_failures :: proc(t: ^testing.T) {
	nine := Range_Spec{kind = .Closed, first = 1, last = 9}
	cases := []Span_Case {
		{name = "whole-digest", range = nine, digest_first = 0, digest_last = 9, err = .Invalid_Response, mismatch = true, heads = 1, gets = 3},
		{name = "changed", range = nine, at = 5, fault = .Changed, err = .Precondition_Failed, part_number = 2, attempts = 1, heads = 1, gets = 2},
		{name = "total", range = nine, at = 5, fault = .Bad_Total, err = .Invalid_Response, part_number = 2, attempts = 1, heads = 1, gets = 2},
		{name = "cancel", range = nine, at = 5, fault = .Cancel_Body, err = .Invalid_Input, cancelled = true, heads = 1, gets = 2},
	}
	for item in cases {
		run_span(t, item, 1)
		run_span(t, item, 3)
	}
}

@(test)
test_parallel_range_allocation_sweep :: proc(t: ^testing.T) {
	dir := fresh_dir("span-allocations")
	defer os.remove_all(dir)
	dest := strings.concatenate({dir, "/out.bin"}, context.temp_allocator)
	want: [10]u8
	failed := 0
	for k in 1 ..= 2000 {
		if !testing.expect(t, os.write_entire_file(dest, "old") == nil) { return }
		server := Span_Server{size = 10, at = -1}
		// One worker: the calling thread and the worker never allocate at the same time.
		fault := Fault{inner = context.allocator}
		c: Client
		hooks := Hooks{user = &server, transport = span_transport, sleep = span_sleep}
		if !testing.expect_value(t, client_init(&c, test_config(), hooks, fault_allocator(&fault)), Error.None) { return }
		defer client_destroy(&c)
		fault.count, fault.fail_at = 0, k
		opts := Parallel_Options{part_size = 4, parallel_above = 4, workers = 1, range = Range_Spec{kind = .Open, first = 1}}
		r, e := download_parallel_limits(&c, "example-bucket", "book", dest, opts, 1, nil)
		defer parallel_result_destroy(&r, c.allocator)
		data, re := os.read_entire_file(dest, context.temp_allocator)
		testing.expectf(t, re == nil && dir_count(dir) == 1, "allocation %d: a stage is left", k)
		if e == .None {
			testing.expectf(t, string(data) == string(bytes_of(1, 9, want[:])), "allocation %d: %v", k, data)
			if fault.count < k {
				testing.expectf(t, failed > 20, "only %d allocations failed", failed)
				return
			}
			continue
		}
		failed += 1
		testing.expectf(t, e == .Allocation && string(data) == "old", "allocation %d: %v %v", k, e, data)
	}
	testing.expect(t, false, "the download never succeeded")
}

@(private = "file")
Question :: struct {
	asked, yes: int, // the question that is answered with yes; zero never
}

@(private = "file")
question_cancel :: proc(user: rawptr) -> bool {
	q := (^Question)(user) // lifetime: the test owns it until the download returns, on this thread
	q.asked += 1
	return q.asked == q.yes
}

// One GET asks the caller a fixed number of times, the last time when only the publication is
// left. Both ways of downloading share that last question.
@(test)
test_parallel_cancel_at_every_question :: proc(t: ^testing.T) {
	dir := fresh_dir("span-questions")
	defer os.remove_all(dir)
	dest := strings.concatenate({dir, "/out.bin"}, context.temp_allocator)
	buffer: [10]u8
	hex := sigv4.digest_hex(sigv4.sha256(bytes_of(3, 5, buffer[:])))
	// Before and after the HEAD, before the GET, for each MiB of the digest, before the publication.
	for questions in 4 ..= 5 {
		for yes in 0 ..= questions {
			if !testing.expect(t, os.write_entire_file(dest, "old") == nil) { return }
			server := Span_Server{size = 10, at = -1}
			hooks := Hooks{user = &server, transport = span_transport, sleep = span_sleep}
			c: Client
			if !testing.expect_value(t, client_init(&c, test_config(), hooks), Error.None) { return }
			defer client_destroy(&c)
			q := Question{yes = yes}
			opts := Parallel_Options{
				part_size = 4, parallel_above = 4, cancel = question_cancel, cancel_user = &q,
				range = Range_Spec{kind = .Closed, first = 3, last = 5},
			}
			if questions == 5 { opts.expected_sha256 = string(hex[:]) }
			f: Failure
			defer failure_destroy(&f)
			r, e := download_parallel_limits(&c, "example-bucket", "book", dest, opts, 1, &f)
			defer parallel_result_destroy(&r, c.allocator)
			data, re := os.read_entire_file(dest, context.temp_allocator)
			testing.expect(t, re == nil && dir_count(dir) == 1)
			testing.expectf(t, q.asked == (yes if yes > 0 else questions), "yes to %d of %d: asked %d times", yes, questions, q.asked)
			testing.expectf(t, e == (.Invalid_Input if yes > 0 else .None) && f.cancelled == (yes > 0), "yes to %d of %d: %v", yes, questions, e)
			testing.expectf(t, string(data) == ("old" if yes > 0 else string(bytes_of(3, 5, buffer[:]))), "yes to %d of %d: %v", yes, questions, data)
		}
	}
}
