#+test
package s3

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "../../vendor/odin-http-client/odin/http"

@(private = "file")
Trouble :: enum {
	None,
	Busy, // 503
	Cut, // one byte, then the connection is lost
	Gone, // 404
	Unsatisfiable, // 416
	Changed, // 412
	New_Tag, // 206 of another version
	Whole, // 200
	Bad_Total,
	Bad_Range, // 206 of other bytes
	Too_Many, // one byte more than the head says
	Short, // one byte less, then success
	Wait_Stop, // one byte, then the rest once the group has stopped
	Wait_Other, // 404 once another request has begun
}

@(private = "file")
Plan :: struct {
	first:   u64, // of the request
	trouble: Trouble,
	times:   int, // zero: always
}

@(private = "file")
Get :: struct {
	first, last: u64,
	thread:      int,
}

// Shelf is a server with one object. A field without a remark is guarded by lock.
@(private = "file")
Shelf :: struct {
	size:           u64, // set before the calls, as the next five
	head:           []http.Field, // nil: a right one
	missing:        bool, // the HEAD gets 404
	head_text:      [2][32]u8, // of the right head, which the client reads after the transport has returned
	plans:          []Plan,
	together:       int, // a GET waits until so many have begun
	lock:           sync.Mutex,
	version:        int,
	heads, active, peak, begun: int,
	gets:           [dynamic]Get,
	invalid:        bool,
	cancel:         bool, // atomic: what the cancel hook answers
	cancel_in_wait: bool, // set before the calls: the sleep hook asks for the cancel
	stop:           ^bool, // lifetime: of the running group, read by its workers only
	slept:          u64,
	went_on:        bool, // a worker took bytes after its group had stopped
}

@(private = "file")
byte_at :: proc(version: int, i: u64) -> u8 { return u8(i * 19 + 3) + u8(version * 101) }

@(private = "file")
wait_for :: proc(user: rawptr, ready: proc(user: rawptr) -> bool) -> bool {
	start := time.tick_now()
	for !ready(user) {
		if time.tick_since(start) > 20 * time.Second { return false }
		time.sleep(time.Millisecond)
	}
	return true
}

@(private = "file")
stopped :: proc(user: rawptr) -> bool { return sync.atomic_load((^bool)(user)) }

@(private = "file")
shelf_cancel :: proc(user: rawptr) -> bool {
	s := (^Shelf)(user) // lifetime: the test owns the server until the reader is closed
	return sync.atomic_load(&s.cancel)
}

@(private = "file")
shelf_sleep :: proc(user: rawptr, ms: u64) {
	s := (^Shelf)(user) // lifetime: as above
	sync.mutex_lock(&s.lock)
	s.slept += ms
	stop := s.stop
	sync.mutex_unlock(&s.lock)
	if !s.cancel_in_wait { return }
	sync.atomic_store(&s.cancel, true)
	wait_for(stop, stopped)
}

@(private = "file")
shelf_reply :: proc(req: http.Request, status: int, fields: []http.Field, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	owned, ae := make([]http.Field, len(fields), allocator)
	if ae != nil { return {}, {err = .Allocation} }
	copy(owned, fields)
	head := http.Head{status = status, fields = owned}
	if req.decide(req.user, &head).action != .Memory {
		http.head_destroy(&head, allocator)
		return {}, {err = .Head_Rejected, status = status}
	}
	return {head = head, allocator = allocator}, {}
}

@(private = "file")
shelf_transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	s := (^Shelf)(user) // lifetime: as above
	texts: [3][64]u8
	if req.method == .HEAD {
		sync.mutex_lock(&s.lock)
		s.heads += 1
		version := s.version
		sync.mutex_unlock(&s.lock)
		if s.missing { return shelf_reply(req, 404, nil, allocator) }
		if s.head != nil { return shelf_reply(req, 200, s.head, allocator) }
		return shelf_reply(req, 200, {
			{"Content-Length", fmt.bprintf(s.head_text[0][:], "%d", s.size)},
			{"ETag", fmt.bprintf(s.head_text[1][:], "\"v%d\"", version)},
		}, allocator)
	}

	range := field_of(req.headers, "range")
	dash := strings.index_byte(range, '-')
	if dash < 6 { return {}, {err = .Invalid_Input} }
	first, ok_f := parse_u64_dec(range[6:dash])
	last, ok_l := parse_u64_dec(range[dash + 1:])
	if !ok_f || !ok_l { return {}, {err = .Invalid_Input} }

	sync.mutex_lock(&s.lock)
	before := 0
	for g in s.gets { if g.first == first { before += 1 } }
	append(&s.gets, Get{first, last, sync.current_thread_id()})
	s.active += 1
	s.begun += 1
	s.peak = max(s.peak, s.active)
	version := s.version
	s.stop = &(^Gate)(req.user).part.group.stop // lifetime: the call keeps the group until this worker is joined
	stop := s.stop
	match := field_of(req.headers, "if-match")
	s.invalid ||= req.method != .GET || first > last || last >= s.size || len(match) < 4 ||
		!strings.contains(field_of(req.headers, "authorization"), ";if-match;range;")
	sync.mutex_unlock(&s.lock)
	defer {
		sync.mutex_lock(&s.lock)
		s.active -= 1
		sync.mutex_unlock(&s.lock)
	}
	if s.together > 0 && !wait_for(s, proc(user: rawptr) -> bool {
		s := (^Shelf)(user) // lifetime: as above
		sync.mutex_lock(&s.lock)
		defer sync.mutex_unlock(&s.lock)
		return s.begun >= s.together
	}) { return {}, {err = .Invalid_Input} }

	trouble := Trouble.None
	for p in s.plans { if p.first == first && (p.times == 0 || before < p.times) { trouble = p.trouble } }
	if match != fmt.bprintf(texts[0][:], "\"v%d\"", version) { trouble = .Changed }
	status, total := 206, s.size
	from := first
	#partial switch trouble {
	case .Busy: return shelf_reply(req, 503, nil, allocator)
	case .Wait_Other:
		wait_for(s, proc(user: rawptr) -> bool {
			s := (^Shelf)(user) // lifetime: as above
			sync.mutex_lock(&s.lock)
			defer sync.mutex_unlock(&s.lock)
			return s.begun >= 2
		})
		return shelf_reply(req, 404, nil, allocator)
	case .Gone: return shelf_reply(req, 404, nil, allocator)
	case .Unsatisfiable: return shelf_reply(req, 416, nil, allocator)
	case .Changed: return shelf_reply(req, 412, {{"x-amz-request-id", "changed-1"}}, allocator)
	case .New_Tag: version += 1
	case .Whole: status = 200
	case .Bad_Total: total += 1
	case .Bad_Range: from += 1
	}
	fields := [?]http.Field{
		{"Content-Range", fmt.bprintf(texts[0][:], "bytes %d-%d/%d", from, last, total)},
		{"Content-Length", fmt.bprintf(texts[1][:], "%d", last - from + 1)},
		{"ETag", fmt.bprintf(texts[2][:], "\"v%d\"", version)},
	}
	head := http.Head{status = status, fields = fields[:]}
	decision := req.decide(req.user, &head)
	if decision.action != .Stream { return {}, {err = .Head_Rejected, status = status} }
	length := last - first + 1
	if decision.expected != Maybe(u64)(length) || req.limits.max_response < length { return {}, {err = .Length_Mismatch, status = status} }
	count := length
	if trouble == .Too_Many { count += 1 }
	if trouble == .Short { count -= 1 }
	for i in 0 ..< count { // one byte at a time, in memory that is used again
		piece := [1]u8{byte_at(version, first + i)}
		if decision.stream(req.user, piece[:]) != .Continue { return {}, {err = .Cancelled, status = status} }
		if trouble == .Wait_Stop && i > 0 {
			sync.mutex_lock(&s.lock)
			s.went_on = true
			sync.mutex_unlock(&s.lock)
		}
		if trouble == .Cut { return {}, {err = .Truncated, status = status, committed = 1} }
		if trouble == .Wait_Stop && i == 0 {
			if s.cancel_in_wait { return {}, {err = .Invalid_Input} }
			sync.atomic_store(&s.cancel, true)
			if !wait_for(stop, stopped) { return {}, {err = .Invalid_Input} }
		}
	}
	return {head = {status = status}, count = length, allocator = allocator}, {}
}

@(private = "file")
Desk :: struct {
	shelf:  Shelf,
	client: Client,
	locked: mem.Mutex_Allocator,
	reader: Reader,
}

// desk_open sets up a client with two repeats and opens a reader. The desk must not move.
@(private = "file")
desk_open :: proc(t: ^testing.T, d: ^Desk, opts: Reader_Options, loc := #caller_location) -> bool {
	desk_client(t, d)
	e := reader_open(&d.reader, &d.client, "example-bucket", "book", opts)
	return testing.expect_value(t, e, Error.None, loc = loc)
}

@(private = "file")
desk_client :: proc(t: ^testing.T, d: ^Desk) {
	mem.mutex_allocator_init(&d.locked, context.allocator)
	d.shelf.gets.allocator = mem.mutex_allocator(&d.locked)
	d.shelf.version = max(d.shelf.version, 1)
	cfg := test_config()
	cfg.retries = 2
	cfg.max_response_bytes = 1 // a joined request must lift the cap for answers in memory
	e := client_init(&d.client, cfg, {user = &d.shelf, transport = shelf_transport, sleep = shelf_sleep}, mem.mutex_allocator(&d.locked))
	testing.expect_value(t, e, Error.None)
}

@(private = "file")
desk_close :: proc(t: ^testing.T, d: ^Desk) {
	testing.expect(t, !d.shelf.invalid, "every GET is signed, conditional and inside the object")
	testing.expect_value(t, d.shelf.active, 0)
	testing.expect(t, !d.shelf.went_on, "a stopped worker takes no more bytes")
	reader_close(&d.reader)
	reader_close(&d.reader)
	client_destroy(&d.client)
	delete(d.shelf.gets)
}

@(private = "file")
right_bytes :: proc(data: []u8, version: int, offset, length: u64) -> bool {
	if u64(len(data)) != length { return false }
	for b, i in data { if b != byte_at(version, offset + u64(i)) { return false } }
	return true
}

@(private = "file")
exact_limits :: proc(gap, span, extra: u64) -> Reader_Options {
	return {gap = gap, max_span = span, max_extra = extra}
}

@(test)
test_pinned_joins_ranges :: proc(t: ^testing.T) {
	cases := [?]struct {
		size:             u64,
		gap, span, extra: u64,
		wants:            []Read_Range,
		gets:             [][2]u64, // in the order of the object
	} {
		{10, 3, 8, 3, {{5, 3}, {0, 2}, {5, 3}, {2, 0}}, {{0, 7}}},
		{8, 0, 4, 0, {{0, 4}, {1, 2}}, {{0, 3}}},
		{8, 0, 4, 0, {{0, 5}, {1, 2}}, {{0, 4}}},
		{4, 1, 4, 1, {{2, 2}, {0, 2}, {2, 2}}, {{0, 3}}},
		{10, 0, 8, 0, {{0, 6}, {4, 6}}, {{0, 5}, {4, 9}}}, // they overlap
		{10, 0, 0, 0, {{4, 1}, {0, 3}, {3, 1}}, {{0, 2}, {3, 3}, {4, 4}}}, // nothing is joined
		{10, 9, 9, 9, {{10, 0}, {0, 0}, {5, 0}}, {}},
		{10, 9, 9, 9, {}, {}},
		{0, 9, 9, 9, {{0, 0}}, {}},
	}
	for c, i in cases {
		d := Desk{shelf = {size = c.size}}
		opts := exact_limits(c.gap, c.span, c.extra)
		opts.workers = 1
		if !desk_open(t, &d, opts) { return }
		f: Failure
		r, e := read_ranges(&d.reader, c.wants, &f)
		testing.expectf(t, e == .None && len(r.data) == len(c.wants), "case %d: %v", i, e)
		for w, k in c.wants { testing.expectf(t, right_bytes(r.data[k], 1, w.offset, w.length), "case %d range %d", i, k) }
		testing.expectf(t, len(d.shelf.gets) == len(c.gets), "case %d: %v", i, d.shelf.gets)
		for g, k in d.shelf.gets { testing.expectf(t, c.gets[k] == {g.first, g.last}, "case %d: %v", i, d.shelf.gets) }
		ranges_destroy(&r)
		testing.expect(t, r.data == nil && r.answers == nil)
		ranges_destroy(&r)
		desk_close(t, &d)
	}
}

@(test)
test_pinned_default_limits :: proc(t: ^testing.T) {
	d := Desk{shelf = {size = 1 << 20}}
	defer desk_close(t, &d)
	if !desk_open(t, &d, {workers = 1}) { return }
	testing.expect(t, d.reader.size == 1 << 20 && d.reader.meta.etag == "v1" && d.reader.meta.length == 1 << 20)
	K :: 1 << 10
	r, e := read_ranges(&d.reader, {{0, 1}, {1 + 64 * K, 1}, {131 * K, 1}})
	defer ranges_destroy(&r)
	testing.expect_value(t, e, Error.None)
	// 64 KiB between the first two is joined, one byte more is not.
	testing.expect(t, len(d.shelf.gets) == 2 && d.shelf.gets[0].last == 1 + 64 * K && d.shelf.gets[1].first == 131 * K)
	testing.expect(t, d.reader.limits.span == 8 << 20 && d.reader.limits.extra == 256 * K && d.reader.max_bytes == 64 << 20)
}

@(private = "file")
APART := [?]Read_Range{{8, 2}, {0, 1}, {4, 2}} // three requests with the limits 0

@(test)
test_pinned_workers :: proc(t: ^testing.T) {
	for workers in ([?]int{1, 2, 8}) {
		d := Desk{shelf = {size = 10, together = min(workers, 3)}}
		opts := exact_limits(0, 10, 0)
		opts.workers = workers
		if !desk_open(t, &d, opts) { return }
		r, e := read_ranges(&d.reader, APART[:])
		testing.expect_value(t, e, Error.None)
		for w, i in APART { testing.expect(t, right_bytes(r.data[i], 1, w.offset, w.length)) }
		testing.expect_value(t, len(d.shelf.gets), 3)
		testing.expect(t, d.shelf.peak <= workers && d.shelf.peak >= min(workers, 3))
		mine := sync.current_thread_id()
		for g in d.shelf.gets { testing.expect(t, (g.thread == mine) == (workers == 1)) }
		ranges_destroy(&r)

		// One request needs no thread.
		d.shelf.together = 0
		clear(&d.shelf.gets)
		one, oe := read_range(&d.reader, 3, 4)
		testing.expect(t, oe == .None && right_bytes(one, 1, 3, 4))
		testing.expect(t, len(d.shelf.gets) == 1 && d.shelf.gets[0].thread == mine)
		delete(one, d.client.allocator)
		desk_close(t, &d)
	}
}

@(test)
test_pinned_max_bytes :: proc(t: ^testing.T) {
	for limit in ([?]u64{4, 5}) {
		d := Desk{shelf = {size = 10}}
		opts := exact_limits(0, 10, 0)
		opts.max_bytes = limit
		if !desk_open(t, &d, opts) { return }
		f: Failure
		r, e := read_ranges(&d.reader, APART[:], &f)
		testing.expect_value(t, e, Error.None if limit == 5 else Error.Limit)
		testing.expect_value(t, len(d.shelf.gets), 3 if limit == 5 else 0)
		if limit == 4 { testing.expect(t, r.data == nil && r.answers == nil && f.err == .Limit && f.attempts == 0) }
		ranges_destroy(&r)
		clear(&d.shelf.gets)
		one, oe := read_range(&d.reader, 0, limit + 1, &f)
		testing.expect(t, oe == .Limit && one == nil)
		tail, te := prefetch_tail(&d.reader, 100, &f) // the whole object is too much
		testing.expect(t, te == .Limit && tail == nil && len(d.shelf.gets) == 0)
		tail, te = prefetch_tail(&d.reader, limit)
		testing.expect(t, te == .None && right_bytes(tail, 1, 10 - limit, limit))
		failure_destroy(&f)
		desk_close(t, &d)
	}
}

@(test)
test_pinned_failures :: proc(t: ^testing.T) {
	cases := [?]struct {
		trouble:          Trouble,
		times:            int,
		want:             Error,
		status, attempts: int,
	} {
		{.Busy, 1, .None, 0, 2},
		{.Cut, 1, .None, 0, 2},
		{.Cut, 2, .None, 0, 3},
		{.Busy, 0, .Unavailable, 503, 3},
		{.Cut, 0, .Unavailable, 206, 3},
		{.Gone, 0, .Not_Found_Object, 404, 1},
		{.Unsatisfiable, 0, .Invalid_Range, 416, 1},
		{.Changed, 0, .Precondition_Failed, 412, 1},
		{.New_Tag, 0, .Precondition_Failed, 206, 1},
		{.Whole, 0, .Invalid_Response, 200, 1},
		{.Bad_Total, 0, .Invalid_Response, 206, 1},
		{.Bad_Range, 0, .Invalid_Response, 206, 1},
		{.Too_Many, 0, .Invalid_Response, 206, 1},
		{.Short, 0, .Invalid_Response, 206, 1},
	}
	for c in cases {
		plans := [1]Plan{{first = 4, trouble = c.trouble, times = c.times}}
		d := Desk{shelf = {size = 10, plans = plans[:]}}
		opts := exact_limits(0, 10, 0)
		opts.workers = 1
		if !desk_open(t, &d, opts) { return }
		f: Failure
		r, e := read_ranges(&d.reader, APART[:], &f)
		testing.expectf(t, e == c.want, "%v: %v", c.trouble, e)
		tries := 0
		for g in d.shelf.gets { if g.first == 4 { tries += 1 } }
		testing.expectf(t, tries == c.attempts, "%v: %d requests", c.trouble, tries)
		if e == .None {
			for w, i in APART { testing.expectf(t, right_bytes(r.data[i], 1, w.offset, w.length), "%v: range %d", c.trouble, i) }
		} else {
			testing.expectf(t, r.data == nil && r.answers == nil, "%v: a result with an error", c.trouble)
			testing.expectf(t, f.err == e && f.operation == .Get_Object && f.status == c.status, "%v: %v", c.trouble, f)
			testing.expectf(t, f.part_number == 2 && f.attempts == c.attempts && f.retries == c.attempts - 1, "%v: %v", c.trouble, f)
			testing.expectf(t, !f.cancelled && f.effect == .None, "%v: %v", c.trouble, f)
			testing.expectf(t, len(d.shelf.gets) == 1 + tries, "%v: the third request was sent", c.trouble)
			if c.trouble == .Changed { testing.expect_value(t, f.request_id, "changed-1") }
		}
		ranges_destroy(&r)
		failure_destroy(&f)
		desk_close(t, &d)
	}
}

// The first request fails while the second one is in its body: that cause is reported, the other one
// is stopped, and nobody asks for the third.
@(test)
test_pinned_first_failure_wins :: proc(t: ^testing.T) {
	plans := [?]Plan{{first = 0, trouble = .Wait_Other}, {first = 4, trouble = .Wait_Stop}}
	d := Desk{shelf = {size = 10, plans = plans[:]}}
	defer desk_close(t, &d)
	opts := exact_limits(0, 10, 0)
	opts.workers = 2
	if !desk_open(t, &d, opts) { return }
	f: Failure
	defer failure_destroy(&f)
	r, e := read_ranges(&d.reader, APART[:], &f)
	testing.expect(t, e == .Not_Found_Object && r.data == nil)
	testing.expect(t, f.part_number == 1 && f.status == 404 && f.attempts == 1 && !f.cancelled)
	testing.expect_value(t, len(d.shelf.gets), 2)
}

@(test)
test_pinned_cancel :: proc(t: ^testing.T) {
	Place :: enum {Open, Before, Body, Wait}
	for place in Place {
		plans := [1]Plan{{first = 0, trouble = .Busy if place == .Wait else .Wait_Stop}}
		d := Desk{shelf = {size = 10, plans = plans[:], cancel_in_wait = place == .Wait}}
		opts := exact_limits(0, 10, 0)
		opts.workers = 1
		opts.cancel, opts.cancel_user = shelf_cancel, &d.shelf
		f: Failure
		if place == .Open {
			desk_client(t, &d)
			d.shelf.cancel = true
			e := reader_open(&d.reader, &d.client, "example-bucket", "book", opts, &f)
			testing.expect(t, e == .Invalid_Input && f.cancelled && d.shelf.heads == 0 && d.reader.client == nil)
		} else if desk_open(t, &d, opts) {
			if place == .Before { sync.atomic_store(&d.shelf.cancel, true) }
			r: Ranges
			e: Error
			handles := Fault{inner = context.allocator} // counts the thread handles
			{
				context.allocator = fault_allocator(&handles)
				r, e = read_ranges(&d.reader, APART[:], &f)
			}
			testing.expectf(t, (handles.count == 0) == (place == .Before), "%v: %d threads", place, handles.count)
			testing.expectf(t, e == .Invalid_Input && f.cancelled && f.part_number == 0, "%v: %v", place, f)
			testing.expectf(t, r.data == nil && r.answers == nil, "%v: a result", place)
			testing.expectf(t, len(d.shelf.gets) == (0 if place == .Before else 1), "%v: %d GETs", place, len(d.shelf.gets))
			// The reader goes on once nobody cancels.
			sync.atomic_store(&d.shelf.cancel, false)
			d.shelf.plans, d.shelf.cancel_in_wait = nil, false
			one, oe := read_range(&d.reader, 0, 3)
			testing.expect(t, oe == .None && right_bytes(one, 1, 0, 3))
			delete(one, d.client.allocator)
		}
		failure_destroy(&f)
		desk_close(t, &d)
	}
}

@(test)
test_pinned_open_refuses :: proc(t: ^testing.T) {
	heads := [?]struct {
		fields: []http.Field,
		want:   Error,
	} {
		{{{"Content-Length", "10"}, {"ETag", "W/\"v1\""}}, .Invalid_Response},
		{{{"Content-Length", "10"}}, .Invalid_Response},
		{{{"Content-Length", "10"}, {"ETag", "\"v1\""}, {"etag", "\"v1\""}}, .Invalid_Response},
		{{{"ETag", "\"v1\""}}, .Invalid_Response},
		{{}, .Not_Found_Object}, // 404
	}
	for c, i in heads {
		d := Desk{shelf = {size = 10, head = c.fields, missing = c.want == .Not_Found_Object}}
		desk_client(t, &d)
		f: Failure
		e := reader_open(&d.reader, &d.client, "example-bucket", "book", {}, &f)
		testing.expectf(t, e == c.want && f.err == e && f.operation == .Head_Object && f.attempts == 1, "head %d: %v", i, f)
		testing.expectf(t, f.status == (404 if c.want == .Not_Found_Object else 200), "head %d: %v", i, f)
		testing.expect(t, d.reader.client == nil && d.reader.tail == nil && d.shelf.heads == 1)
		// It is closed: nothing may be sent through it.
		_, re := read_ranges(&d.reader, {{0, 1}}, &f)
		testing.expect(t, re == .Invalid_Input && f.err == .Invalid_Input && f.status == 0 && len(d.shelf.gets) == 0)
		failure_destroy(&f)
		desk_close(t, &d)
	}

	d := Desk{shelf = {size = 10}}
	defer desk_close(t, &d)
	desk_client(t, &d)
	f: Failure
	defer failure_destroy(&f)
	for opts in ([?]Reader_Options{{workers = MAX_DOWNLOAD_WORKERS + 1}, {workers = -1}, {max_bytes = u64(max(int)) + 1}}) {
		testing.expect_value(t, reader_open(&d.reader, &d.client, "example-bucket", "book", opts, &f), Error.Invalid_Input)
		testing.expect(t, f.err == .Invalid_Input && !f.cancelled)
	}
	testing.expect_value(t, reader_open(&d.reader, &d.client, "example-bucket", "", {}, &f), Error.Invalid_Key)
	d.client.caps = {.List}
	// Before the options, as in the other calls.
	testing.expect_value(t, reader_open(&d.reader, &d.client, "example-bucket", "book", {workers = -1}, &f), Error.Policy_Denied)
	testing.expect_value(t, d.shelf.heads, 0)
	d.client.caps = {.Read}
	testing.expect_value(t, reader_open(&d.reader, &d.client, "example-bucket", "book", {workers = MAX_DOWNLOAD_WORKERS}, &f), Error.None)

	bad := [?]Read_Range{{11, 0}, {10, 1}, {0, 11}, {max(u64), 2}, {2, max(u64)}}
	for w in bad {
		_, re := read_ranges(&d.reader, {{0, 1}, w}, &f)
		testing.expectf(t, re == .Invalid_Range && f.err == .Invalid_Range, "%v: %v", w, re)
		one, oe := read_range(&d.reader, w.offset, w.length, &f)
		testing.expectf(t, oe == .Invalid_Range && one == nil, "%v: %v", w, oe)
	}

	// A client that lost the capability sends nothing, and does not give the kept tail either.
	_, te := prefetch_tail(&d.reader, 4)
	testing.expect(t, te == .None && len(d.shelf.gets) == 1)
	d.client.caps = {}
	_, e1 := read_ranges(&d.reader, {{0, 0}}, &f)
	_, e2 := read_range(&d.reader, 9, 1, &f)
	_, e3 := prefetch_tail(&d.reader, 1, &f)
	testing.expect(t, e1 == .Policy_Denied && e2 == .Policy_Denied && e3 == .Policy_Denied && len(d.shelf.gets) == 1)
	reader_close(&d.reader)
	_, e2 = read_range(&d.reader, 0, 0, &f)
	_, e3 = prefetch_tail(&d.reader, 0) // without a Failure
	testing.expect(t, e2 == .Invalid_Input && e3 == .Invalid_Input && f.err == .Invalid_Input)
}

@(test)
test_pinned_tail :: proc(t: ^testing.T) {
	d := Desk{shelf = {size = 10}}
	defer desk_close(t, &d)
	if !desk_open(t, &d, exact_limits(0, 10, 0)) { return }
	gets := &d.shelf.gets
	f: Failure
	defer failure_destroy(&f)

	none, e := prefetch_tail(&d.reader, 0)
	testing.expect(t, e == .None && len(none) == 0 && len(gets) == 0)
	four, e4 := prefetch_tail(&d.reader, 4)
	testing.expect(t, e4 == .None && right_bytes(four, 1, 6, 4) && len(gets) == 1)
	none, e = prefetch_tail(&d.reader, 0)
	testing.expect(t, e == .None && len(none) == 0 && len(d.reader.tail) == 4)
	two, e2 := prefetch_tail(&d.reader, 2) // a shorter one is a view of the same bytes
	testing.expect(t, e2 == .None && len(two) == 2 && raw_data(two) == &four[2] && len(gets) == 1)

	for w in ([?]Read_Range{{6, 4}, {6, 1}, {7, 2}, {9, 1}, {10, 0}}) { // inside the tail
		got, re := read_range(&d.reader, w.offset, w.length)
		testing.expectf(t, re == .None && right_bytes(got, 1, w.offset, w.length) && len(gets) == 1, "%v", w)
		testing.expect(t, len(got) == 0 || raw_data(got) != &four[w.offset - 6]) // the caller's own copy
		delete(got, d.client.allocator)
	}
	before, be := read_range(&d.reader, 5, 3) // begins before it
	testing.expect(t, be == .None && right_bytes(before, 1, 5, 3) && len(gets) == 2)
	delete(before, d.client.allocator)
	batch, re := read_ranges(&d.reader, {{8, 1}}) // does not look there
	testing.expect(t, re == .None && right_bytes(batch.data[0], 1, 8, 1) && len(gets) == 3)
	ranges_destroy(&batch)

	// The object is replaced: a longer tail fails, and the old one stays, with its views.
	d.shelf.version = 2
	more, me := prefetch_tail(&d.reader, 5, &f)
	testing.expect(t, me == .Precondition_Failed && more == nil && f.part_number == 1 && f.status == 412)
	testing.expect(t, right_bytes(four, 1, 6, 4) && raw_data(d.reader.tail) == raw_data(four) && len(d.reader.tail) == 4)
	kept, ke := read_range(&d.reader, 7, 3)
	testing.expect(t, ke == .None && right_bytes(kept, 1, 7, 3) && len(gets) == 4)
	delete(kept, d.client.allocator)
	lost, le := read_range(&d.reader, 0, 1, &f)
	testing.expect(t, le == .Precondition_Failed && lost == nil)

	d.shelf.version = 1
	whole, we := prefetch_tail(&d.reader, 100)
	testing.expect(t, we == .None && right_bytes(whole, 1, 0, 10) && gets[len(gets) - 1].first == 0)
	count := len(gets)
	whole, we = prefetch_tail(&d.reader, max(u64))
	testing.expect(t, we == .None && len(whole) == 10 && len(gets) == count)
}

@(test)
test_pinned_empty_object :: proc(t: ^testing.T) {
	d := Desk{}
	defer desk_close(t, &d)
	if !desk_open(t, &d, {}) { return }
	tail, e := prefetch_tail(&d.reader, 10)
	testing.expect(t, e == .None && len(tail) == 0)
	one, oe := read_range(&d.reader, 0, 0)
	testing.expect(t, oe == .None && len(one) == 0)
	_, oe = read_range(&d.reader, 0, 1)
	testing.expect(t, oe == .Invalid_Range && len(d.shelf.gets) == 0)
}

@(private = "file")
Visitor :: struct {
	reader: ^Reader, // lifetime: the test joins the threads before it closes the reader
	good:   ^bool, // atomic; lifetime: as above
}

// Several threads read while the tail is kept. Under the thread sanitizer this shows that the calls
// only read the reader.
@(test)
test_pinned_in_several_threads :: proc(t: ^testing.T) {
	d := Desk{shelf = {size = 100}}
	defer desk_close(t, &d)
	opts := exact_limits(0, 10, 0)
	opts.workers = 3
	if !desk_open(t, &d, opts) { return }
	_, te := prefetch_tail(&d.reader, 20)
	testing.expect_value(t, te, Error.None)
	good := true
	threads: [3]^thread.Thread
	for &h in threads {
		// lifetime: this test owns reader and good, and joins every thread below before they end.
		h = thread.create_and_start_with_poly_data(Visitor{&d.reader, &good}, proc(v: Visitor) {
			a := v.reader.client.allocator
			for i in u64(0) ..< 10 {
				one, oe := read_range(v.reader, 80 + i, 10)
				ok := oe == .None && right_bytes(one, 1, 80 + i, 10)
				delete(one, a)
				other, xe := read_range(v.reader, i, 10)
				ok &&= xe == .None && right_bytes(other, 1, i, 10)
				delete(other, a)
				r, re := read_ranges(v.reader, {{60, 5}, {i, 3}, {40, 5}})
				ok &&= re == .None && right_bytes(r.data[0], 1, 60, 5) && right_bytes(r.data[1], 1, i, 3) && right_bytes(r.data[2], 1, 40, 5)
				ranges_destroy(&r)
				if !ok { sync.atomic_store(v.good, false) }
			}
		})
		testing.expect(t, h != nil)
	}
	for h in threads { if h != nil { thread.destroy(h) } }
	testing.expect(t, good)
	testing.expect_value(t, len(d.shelf.gets), 1 + 3 * 10 * 4)
}

// A thread that cannot be started is no failure as long as one other runs.
@(test)
test_pinned_without_threads :: proc(t: ^testing.T) {
	for k in 1 ..= 3 {
		d := Desk{shelf = {size = 10}}
		opts := exact_limits(0, 10, 0)
		opts.workers = 3
		if !desk_open(t, &d, opts) { return }
		f: Failure
		r: Ranges
		e: Error
		{
			fault := Fault{fail_at = k, inner = context.allocator}
			context.allocator = fault_allocator(&fault) // of the thread handles
			r, e = read_ranges(&d.reader, APART[:], &f)
		}
		if k == 1 {
			testing.expect(t, e == .Allocation && f.err == .Allocation && !f.cancelled && len(d.shelf.gets) == 0)
		} else {
			testing.expect(t, e == .None && len(d.shelf.gets) == 3)
			for w, i in APART { testing.expect(t, e != .None || right_bytes(r.data[i], 1, w.offset, w.length)) }
		}
		ranges_destroy(&r)
		failure_destroy(&f)
		desk_close(t, &d)
	}
}

@(test)
test_pinned_allocations :: proc(t: ^testing.T) {
	failed := 0
	for k in 1 ..= 400 {
		d := Desk{shelf = {size = 10}}
		desk_client(t, &d)
		plain := d.client.allocator
		fault := Fault{fail_at = k, inner = plain}
		d.client.allocator = fault_allocator(&fault) // one worker and no cancel: all on this thread
		opts := exact_limits(0, 10, 0)
		opts.workers = 1
		errors: [5]Error
		errors[0] = reader_open(&d.reader, &d.client, "example-bucket", "book", opts)
		if errors[0] == .None {
			r, e1 := read_ranges(&d.reader, APART[:])
			errors[1] = e1
			for w, i in APART { testing.expect(t, e1 != .None || right_bytes(r.data[i], 1, w.offset, w.length)) }
			ranges_destroy(&r)
			short, e2 := prefetch_tail(&d.reader, 3)
			errors[2] = e2
			testing.expect(t, e2 != .None || right_bytes(short, 1, 7, 3))
			long, e3 := prefetch_tail(&d.reader, 6)
			errors[3] = e3
			if e3 == .None {
				testing.expect(t, right_bytes(long, 1, 4, 6))
			} else {
				testing.expectf(t, e2 != .None || right_bytes(short, 1, 7, 3) && len(d.reader.tail) == 3, "k %d: the old tail", k)
			}
			one, e4 := read_range(&d.reader, 5, 2)
			errors[4] = e4
			testing.expect(t, e4 != .None || right_bytes(one, 1, 5, 2))
			delete(one, d.client.allocator)
		}
		bad := 0
		for e in errors { if e != .None { bad += 1; testing.expectf(t, e == .Allocation, "k %d: %v", k, errors) } }
		failed += bad
		testing.expectf(t, bad <= 1, "k %d: %v", k, errors)
		done := fault.count < k
		desk_close(t, &d)
		if done { break }
		testing.expect(t, k < 400, "the sweep reaches the end")
	}
	testing.expect(t, failed > 40)
}
