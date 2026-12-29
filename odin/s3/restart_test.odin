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
import "../sigv4"

@(private = "file")
Call :: enum { File, Parts }

@(private = "file")
Moment :: enum {
	After_Head,
	After_Get, // after a GET was served
	All_Waiting, // when BARRIER GETs wait; the one that starts at byte 4 is answered first
}

@(private = "file")
BARRIER :: 4

// Moving_Server holds the versions of one object. At each moment it goes on to the next version,
// until the last. Version v has sizes[v] bytes and the tag "v<v + 1>".
@(private = "file")
Moving_Server :: struct {
	sizes:       []int, // borrowed from the test, like dir
	moment:      Moment,
	second_head: int, // status of every HEAD after the first, zero: 200
	dir:         string, // for the cancel question
	lock:        sync.Mutex,
	// Guarded by lock until the call has returned.
	version, heads, gets: int,
	waiting:     int, // GETs of the first round at the barrier
	active:      int, // GETs that were not answered yet
	overlap:     bool, // a HEAD came while a GET was active
	length:      [16]u8, // text for the last HEAD
}

@(private = "file")
moving_byte :: proc(version, i: int) -> u8 { return u8(i * 19 + 3 + version * 101) }

@(private = "file")
TAGS := [?]string{"\"v1\"", "\"v2\"", "\"v3\"", "\"v4\""}

@(private = "file")
move_locked :: proc(s: ^Moving_Server) {
	if s.version + 1 < len(s.sizes) { s.version += 1 }
}

@(private = "file")
moving_sleep :: proc(_: rawptr, _: u64) {}

// moving_cancel says yes once a round has ended: a GET was sent and no stage is beside dest.
@(private = "file")
moving_cancel :: proc(user: rawptr) -> bool {
	s := (^Moving_Server)(user) // lifetime: the test owns the server until the call returns
	sync.mutex_lock(&s.lock)
	defer sync.mutex_unlock(&s.lock)
	return s.gets > 0 && dir_count(s.dir) == 1
}

@(private = "file")
moving_reply :: proc(status: int, fields: []http.Field, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	kept, ae := make([]http.Field, len(fields), allocator)
	if ae != nil { return {}, {err = .Allocation} }
	copy(kept, fields)
	return {head = {status = status, fields = kept}, allocator = allocator}, {}
}

@(private = "file")
moving_head :: proc(s: ^Moving_Server, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	sync.mutex_lock(&s.lock)
	defer sync.mutex_unlock(&s.lock)
	s.heads += 1
	s.overlap ||= s.active != 0
	status := 200
	if field_of(req.headers, "if-none-match") == TAGS[s.version] { status = 304 }
	if s.heads > 1 && s.second_head != 0 { status = s.second_head }
	// The text lives in the server and is read before the next HEAD.
	fields := [?]http.Field{{"content-length", fmt.bprintf(s.length[:], "%d", s.sizes[s.version])}, {"etag", TAGS[s.version]}}
	if s.moment == .After_Head { move_locked(s) }
	head := http.Head{status = status, fields = fields[:]}
	if req.decide(req.user, &head).action != .Memory { return {}, {err = .Head_Rejected, status = status} }
	return moving_reply(status, fields[:], allocator)
}

// moving_wait holds a GET at the barrier. Only the one that starts at byte 4 leaves it before the
// client has stopped the others.
@(private = "file")
moving_wait :: proc(s: ^Moving_Server, req: http.Request, first: int) -> bool {
	start := time.tick_now()
	for {
		sync.mutex_lock(&s.lock)
		full := s.waiting >= BARRIER
		sync.mutex_unlock(&s.lock)
		if full { break }
		if time.tick_since(start) > 5 * time.Second { return false }
		time.sleep(time.Millisecond)
	}
	if first == 4 { return true }
	group := (^Gate)(req.user).part.group // lifetime: the call retains the group through the exchange
	for !sync.atomic_load(&group.stop) {
		if time.tick_since(start) > 5 * time.Second { return false }
		time.sleep(time.Millisecond)
	}
	time.sleep(20 * time.Millisecond) // time for a wrong client to send the next HEAD
	return true
}

@(private = "file")
moving_get :: proc(s: ^Moving_Server, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	text, wanted := field_of(req.headers, "range"), field_of(req.headers, "if-match")
	first, last := 0, 0
	if text != "" {
		dash := strings.index_byte(text, '-')
		if dash <= 6 { return {}, {err = .Invalid_Input} }
		f, ok_f := parse_u64_dec(text[len("bytes="):dash])
		l, ok_l := parse_u64_dec(text[dash + 1:])
		if !ok_f || !ok_l || f > l || l > 100 { return {}, {err = .Invalid_Input} }
		first, last = int(f), int(l)
	}
	sync.mutex_lock(&s.lock)
	s.gets += 1
	s.active += 1
	held := s.moment == .All_Waiting && s.heads == 1
	if held {
		s.waiting += 1
		if s.waiting == BARRIER { move_locked(s) }
	}
	sync.mutex_unlock(&s.lock)
	defer {
		sync.mutex_lock(&s.lock)
		s.active -= 1
		sync.mutex_unlock(&s.lock)
	}
	if held && !moving_wait(s, req, first) { return {}, {err = .Invalid_Input} }
	sync.mutex_lock(&s.lock)
	version := s.version
	sync.mutex_unlock(&s.lock)

	if held && first != 4 { version = 0 } // the client must refuse a right answer after the stop
	if wanted != TAGS[version] { return moving_reply(412, {{"x-amz-request-id", "changed-1"}}, allocator) }
	size := s.sizes[version]
	status := 206
	if text == "" { status, last = 200, size - 1 }
	if last >= size { return {}, {err = .Invalid_Input} }
	buffers: [2][64]u8
	data: [128]u8
	body := data[:last - first + 1]
	for &b, i in body { b = moving_byte(version, first + i) }
	fields := [?]http.Field {
		{"content-length", fmt.bprintf(buffers[0][:], "%d", len(body))}, {"etag", TAGS[version]},
		{"content-range", fmt.bprintf(buffers[1][:], "bytes %d-%d/%d", first, last, size)},
	}
	head := http.Head{status = status, fields = fields[:] if status == 206 else fields[:2]}
	decision := req.decide(req.user, &head)
	#partial switch decision.action {
	case .Reject: return {}, {err = .Head_Rejected, status = status}
	case .File:
		if !pwrite_all(decision.region.fd, decision.region.offset, body) { return {}, {err = .File_Io, status = status} }
	case .Stream:
		if decision.stream(req.user, body) == .Stop { return {}, {err = .Cancelled, status = status} }
	case: return {}, {err = .Invalid_Input, status = status}
	}
	if s.moment == .After_Get {
		sync.mutex_lock(&s.lock)
		move_locked(s)
		sync.mutex_unlock(&s.lock)
	}
	return {head = {status = status}, count = u64(len(body)), allocator = allocator}, {}
}

@(private = "file")
moving_transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	s := (^Moving_Server)(user) // lifetime: the test owns the server until the call returns
	if req.method == .HEAD { return moving_head(s, req, allocator) }
	return moving_get(s, req, allocator)
}

// Outcome holds what both calls report. meta is owned by the client allocator.
@(private = "file")
Outcome :: struct {
	meta:              Object_Meta,
	downloaded, parts: u64,
	verified, durable: bool,
	restarts:          int,
}

@(private = "file")
download :: proc(c: ^Client, call: Call, dest: string, o: Parallel_Options, fail: ^Failure) -> (out: Outcome, err: Error) {
	if call == .Parts {
		r, e := download_parallel_limits(c, "example-bucket", "book", dest, o, 1, fail)
		return {r.meta, r.downloaded, r.parts, r.verified, r.durable, r.restarts}, e
	}
	r, e := download_file(c, "example-bucket", "book", dest, {o.range, o.if_none_match, o.max_bytes, o.durable, o.restarts, o.checksum}, fail)
	return {r.meta, r.downloaded, 0, false, r.durable, r.restarts}, e
}

// one_worker asks for parts of 4 bytes, one after the other.
@(private = "file")
one_worker :: proc(restarts: int) -> Parallel_Options {
	return {part_size = 4, parallel_above = 4, workers = 1, restarts = restarts}
}

@(private = "file")
version_digest :: proc(version, size: int) -> [64]u8 {
	data: [128]u8
	for &b, i in data[:size] { b = moving_byte(version, i) }
	return sigv4.digest_hex(sigv4.sha256(data[:size]))
}

@(private = "file")
content_is :: proc(data: []u8, version, first, count: int) -> bool {
	if len(data) != count { return false }
	for b, i in data { if b != moving_byte(version, first + i) { return false } }
	return true
}

// old_failure is what a caller may hand in again: it owns two strings.
@(private = "file")
old_failure :: proc() -> Failure {
	return {
		err = .Limit, operation = .Head_Bucket, allocator = context.allocator, cleanup_failed = true, restarts = 77,
		code = strings.clone("old-code"), request_id = strings.clone("old-id"),
	}
}

@(private = "file")
Move_Case :: struct {
	name:           string,
	calls:          bit_set[Call],
	sizes:          []int,
	moment:         Moment, // of the parallel call; download_file has one GET and always uses After_Head
	restarts:       int,
	range:          Maybe(Range_Spec),
	cap:            u64,
	digest:         int, // version whose digest is expected, from 1; zero: none
	if_none_match:  Maybe(string),
	second_head:    int,
	// expected
	err:            Error,
	heads:          int,
	gets:           [Call]int,
	used:           int, // restarts that are reported
	version, first, count: int, // the file
	parts:          u64, // of the parallel call
	operation:      Operation,
	status:         int,
	mismatch:       bool,
}

@(private = "file")
BOTH :: bit_set[Call]{.File, .Parts}

@(private = "file")
run_move :: proc(t: ^testing.T, item: Move_Case, call: Call, details: bool) {
	name := fmt.tprintf("move-%s-%v-%v", item.name, call, details)
	dir := fresh_dir(name)
	defer os.remove_all(dir)
	dest := strings.concatenate({dir, "/out.bin"}, context.temp_allocator)
	if !testing.expect(t, os.write_entire_file(dest, "old") == nil) { return }
	server := Moving_Server{sizes = item.sizes, moment = item.moment if call == .Parts else .After_Head, second_head = item.second_head}
	// lifetime: this call owns the server and the allocator until the client is destroyed.
	locked: mem.Mutex_Allocator
	mem.mutex_allocator_init(&locked, context.allocator)
	c: Client
	hooks := Hooks{user = &server, transport = moving_transport, sleep = moving_sleep}
	if !testing.expect_value(t, client_init(&c, test_config(), hooks, mem.mutex_allocator(&locked)), Error.None) { return }
	defer client_destroy(&c)
	opts := one_worker(item.restarts)
	opts.range, opts.max_bytes, opts.if_none_match = item.range, item.cap, item.if_none_match
	hex: [64]u8
	if item.digest > 0 {
		hex = version_digest(item.digest - 1, item.sizes[item.digest - 1])
		opts.expected_sha256 = string(hex[:])
	}
	f := old_failure()
	defer failure_destroy(&f)
	r, e := download(&c, call, dest, opts, &f if details else nil)
	defer object_meta_destroy(&r.meta, c.allocator)
	data, re := os.read_entire_file(dest, context.temp_allocator)
	testing.expectf(t, re == nil && dir_count(dir) == 1, "%s: a stage is left", name)
	testing.expectf(t, e == item.err, "%s: %v, want %v", name, e, item.err)
	testing.expectf(t, server.heads == item.heads && server.gets == item.gets[call], "%s: %d HEAD, %d GET", name, server.heads, server.gets)
	if e == .None {
		testing.expectf(t, content_is(data, item.version, item.first, item.count), "%s: %v", name, data)
		testing.expectf(t, r.downloaded == u64(item.count) && r.meta.length == u64(item.sizes[item.version]), "%s: %v", name, r)
		testing.expectf(t, r.meta.etag == strings.trim(TAGS[item.version], "\""), "%s: tag %s", name, r.meta.etag)
		testing.expectf(t, r.restarts == item.used && r.parts == (item.parts if call == .Parts else 0), "%s: %v", name, r)
		testing.expectf(t, r.verified == (item.digest > 0), "%s: verified %v", name, r.verified)
	} else {
		testing.expectf(t, string(data) == "old" && r == {}, "%s: %v %v", name, data, r)
	}
	if !details || e == .None { // the caller's failure was not touched
		testing.expectf(t, f.code == "old-code" && f.request_id == "old-id" && f.err == .Limit && f.restarts == 77, "%s: %v", name, f)
		return
	}
	testing.expectf(t, f.err == e && f.operation == item.operation && f.status == item.status, "%s: %v", name, f)
	testing.expectf(t, f.restarts == item.used && f.digest_mismatch == item.mismatch && !f.cleanup_failed && !f.cancelled, "%s: %v", name, f)
	testing.expectf(t, f.request_id == ("changed-1" if item.operation == .Get_Object && item.status == 412 else ""), "%s: id %q", name, f.request_id)
}

@(private = "file")
run_moves :: proc(t: ^testing.T, cases: []Move_Case) {
	for item in cases {
		for call in item.calls {
			for details in ([2]bool{true, false}) { run_move(t, item, call, details) }
		}
	}
}

@(test)
test_restart_off :: proc(t: ^testing.T) {
	run_moves(t, {
		{name = "off", calls = BOTH, sizes = {10, 6}, moment = .After_Get, err = .Precondition_Failed, heads = 1,
			gets = {.File = 1, .Parts = 2}, operation = .Get_Object, status = 412},
	})
}

@(test)
test_restart_option_range :: proc(t: ^testing.T) {
	dir := fresh_dir("move-options")
	defer os.remove_all(dir)
	dest := strings.concatenate({dir, "/out.bin"}, context.temp_allocator)
	for call in Call {
		for restarts in ([4]int{min(int), -1, MAX_DOWNLOAD_RESTARTS + 1, MAX_DOWNLOAD_RESTARTS}) {
			server := Moving_Server{sizes = {3}}
			c: Client
			hooks := Hooks{user = &server, transport = moving_transport, sleep = moving_sleep}
			if !testing.expect_value(t, client_init(&c, test_config(), hooks), Error.None) { return }
			defer client_destroy(&c)
			f: Failure
			defer failure_destroy(&f)
			r, e := download(&c, call, dest, one_worker(restarts), &f)
			defer object_meta_destroy(&r.meta, c.allocator)
			good := restarts == MAX_DOWNLOAD_RESTARTS
			testing.expect_value(t, e, Error.None if good else Error.Invalid_Input)
			testing.expect_value(t, server.heads, 1 if good else 0)
			testing.expect_value(t, dir_count(dir), 1 if good else 0)
			os.remove(dest)
		}
	}
}

@(test)
test_restart_takes_the_new_object :: proc(t: ^testing.T) {
	run_moves(t, {
		{name = "shorter", calls = BOTH, sizes = {10, 6}, moment = .After_Get, restarts = 1,
			heads = 2, gets = {.File = 2, .Parts = 4}, used = 1, version = 1, count = 6, parts = 2},
		{name = "one-get", calls = BOTH, sizes = {10, 3}, moment = .After_Get, restarts = 1,
			heads = 2, gets = {.File = 2, .Parts = 3}, used = 1, version = 1, count = 3},
		{name = "empty", calls = BOTH, sizes = {10, 0}, moment = .After_Get, restarts = 1,
			heads = 2, gets = {.File = 2, .Parts = 3}, used = 1, version = 1},
		{name = "longer", calls = BOTH, sizes = {3, 10}, restarts = 1,
			heads = 2, gets = {.File = 2, .Parts = 4}, used = 1, version = 1, count = 10, parts = 3},
		{name = "twice", calls = BOTH, sizes = {10, 6, 9}, restarts = 2,
			heads = 3, gets = {.File = 3, .Parts = 5}, used = 2, version = 2, count = 9, parts = 3},
		{name = "suffix", calls = BOTH, sizes = {10, 6}, restarts = 1, range = Range_Spec{kind = .Suffix, count = 4},
			heads = 2, gets = {.File = 2, .Parts = 2}, used = 1, version = 1, first = 2, count = 4},
		{name = "digest-new", calls = {.Parts}, sizes = {10, 6}, moment = .After_Get, restarts = 1, digest = 2,
			heads = 2, gets = {.File = 0, .Parts = 4}, used = 1, version = 1, count = 6, parts = 2},
	})
}

@(test)
test_restart_ends_with_the_last_round :: proc(t: ^testing.T) {
	run_moves(t, {
		{name = "spent", calls = BOTH, sizes = {10, 6, 9, 7}, restarts = 2, err = .Precondition_Failed,
			heads = 3, gets = {.File = 3, .Parts = 3}, used = 2, operation = .Get_Object, status = 412},
		{name = "cap", calls = BOTH, sizes = {7, 9}, restarts = 2, cap = 8, err = .Limit,
			heads = 2, gets = {.File = 1, .Parts = 1}, used = 1, operation = .Get_Object},
		{name = "no-range", calls = BOTH, sizes = {10, 6}, restarts = 2, range = Range_Spec{kind = .Open, first = 7}, err = .Invalid_Range,
			heads = 2, gets = {.File = 1, .Parts = 1}, used = 1, operation = .Get_Object},
		{name = "digest-old", calls = {.Parts}, sizes = {10, 6}, moment = .After_Get, restarts = 2, digest = 1, err = .Invalid_Response,
			heads = 2, gets = {.File = 0, .Parts = 4}, used = 1, operation = .Get_Object, status = 206, mismatch = true},
		{name = "head-304", calls = BOTH, sizes = {10, 6}, restarts = 2, if_none_match = "\"v2\"", err = .Not_Modified,
			heads = 2, gets = {.File = 1, .Parts = 1}, used = 1, operation = .Head_Object, status = 304},
		{name = "head-404", calls = BOTH, sizes = {10, 6}, restarts = 2, second_head = 404, err = .Not_Found_Object,
			heads = 2, gets = {.File = 1, .Parts = 1}, used = 1, operation = .Head_Object, status = 404},
		{name = "head-412", calls = BOTH, sizes = {10, 6}, restarts = 2, second_head = 412, err = .Precondition_Failed,
			heads = 2, gets = {.File = 1, .Parts = 1}, used = 1, operation = .Head_Object, status = 412},
	})
}

@(test)
test_restart_cancelled_between_rounds :: proc(t: ^testing.T) {
	for sizes in ([2][]int{{10, 6}, {3, 6}}) { // parts, then one GET, in the first round
		dir := fresh_dir("move-cancel")
		defer os.remove_all(dir)
		dest := strings.concatenate({dir, "/out.bin"}, context.temp_allocator)
		if !testing.expect(t, os.write_entire_file(dest, "old") == nil) { return }
		server := Moving_Server{sizes = sizes, dir = dir}
		locked: mem.Mutex_Allocator
		mem.mutex_allocator_init(&locked, context.allocator)
		c: Client
		hooks := Hooks{user = &server, transport = moving_transport, sleep = moving_sleep}
		if !testing.expect_value(t, client_init(&c, test_config(), hooks, mem.mutex_allocator(&locked)), Error.None) { return }
		defer client_destroy(&c)
		opts := one_worker(2)
		opts.cancel, opts.cancel_user = moving_cancel, &server
		f: Failure
		defer failure_destroy(&f)
		_, e := download(&c, .Parts, dest, opts, &f)
		data, _ := os.read_entire_file(dest, context.temp_allocator)
		testing.expect_value(t, e, Error.Invalid_Input)
		testing.expectf(t, f.cancelled && f.restarts == 1 && f.err == e, "%v", f)
		testing.expect_value(t, server.heads, 1)
		testing.expect_value(t, server.gets, 1)
		testing.expect_value(t, string(data), "old")
		testing.expect_value(t, dir_count(dir), 1)
	}
}

@(test)
test_restart_waits_for_every_worker :: proc(t: ^testing.T) {
	dir := fresh_dir("move-workers")
	defer os.remove_all(dir)
	dest := strings.concatenate({dir, "/out.bin"}, context.temp_allocator)
	server := Moving_Server{sizes = {16, 6}, moment = .All_Waiting}
	locked: mem.Mutex_Allocator
	mem.mutex_allocator_init(&locked, context.allocator)
	c: Client
	hooks := Hooks{user = &server, transport = moving_transport, sleep = moving_sleep}
	if !testing.expect_value(t, client_init(&c, test_config(), hooks, mem.mutex_allocator(&locked)), Error.None) { return }
	defer client_destroy(&c)
	opts := one_worker(1)
	opts.workers = BARRIER
	r, e := download(&c, .Parts, dest, opts, nil)
	defer object_meta_destroy(&r.meta, c.allocator)
	data, _ := os.read_entire_file(dest, context.temp_allocator)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, server.waiting, BARRIER)
	testing.expect(t, !server.overlap, "the second HEAD came while a GET of the first round was open")
	testing.expect_value(t, server.heads, 2)
	testing.expect_value(t, server.gets, BARRIER + 2)
	testing.expect(t, content_is(data, 1, 0, 6) && r.restarts == 1 && r.parts == 2)
	testing.expect_value(t, dir_count(dir), 1)
}

@(test)
test_restart_publishes_once :: proc(t: ^testing.T) {
	Case :: struct {
		name:         string,
		sizes:        []int,
		point:        Stage_Fault_Point,
		skip:         int,
		deny_cleanup: bool,
		err:          Error,
		heads, used:  int,
		stages:       int,
	}
	// The stage of the first round is closed too, so the close of the second one is the next.
	cases := [?]Case {
		{name = "plain", sizes = {6}, heads = 1, stages = 1},
		{name = "changed", sizes = {10, 6}, heads = 2, used = 1, stages = 2},
		{name = "close", sizes = {10, 6}, point = .Close, skip = 1, err = .File_Io, heads = 2, used = 1, stages = 2},
		{name = "rename", sizes = {10, 6}, point = .Rename, err = .File_Io, heads = 2, used = 1, stages = 2},
		{name = "jammed", sizes = {10, 6}, deny_cleanup = true, err = .Precondition_Failed, heads = 1, stages = 1},
	}
	for call in Call {
		plain_syncs := 0
		for item in cases {
			for details in ([2]bool{true, false}) {
				dir := fresh_dir(fmt.tprintf("move-publish-%s-%v", item.name, call))
				defer os.remove_all(dir)
				dest := strings.concatenate({dir, "/out.bin"}, context.temp_allocator)
				if !testing.expect(t, os.write_entire_file(dest, "old") == nil) { return }
				server := Moving_Server{sizes = item.sizes}
				locked: mem.Mutex_Allocator
				mem.mutex_allocator_init(&locked, context.allocator)
				c: Client
				hooks := Hooks{user = &server, transport = moving_transport, sleep = moving_sleep}
				if !testing.expect_value(t, client_init(&c, test_config(), hooks, mem.mutex_allocator(&locked)), Error.None) { return }
				defer client_destroy(&c)
				probe := Durable_Probe{dest = dest}
				fault := Stage_Fault{
					point = item.point, remaining = 1, skip = item.skip, deny_cleanup = item.deny_cleanup,
					sync = durable_probe_sync, on_stage = durable_probe_stage, user = &probe,
				}
				c.stage_fault = &fault
				opts := one_worker(2)
				opts.durable = true
				f: Failure
				defer failure_destroy(&f)
				r, e := download(&c, call, dest, opts, &f if details else nil)
				defer object_meta_destroy(&r.meta, c.allocator)
				data, _ := os.read_entire_file(dest, context.temp_allocator)
				testing.expectf(t, e == item.err, "%s: %v", item.name, e)
				testing.expectf(t, server.heads == item.heads && probe.stages == item.stages, "%s: %d HEAD, %d stages", item.name, server.heads, probe.stages)
				testing.expectf(t, dir_count(dir) == (2 if item.deny_cleanup else 1), "%s: %d files", item.name, dir_count(dir))
				if item.name == "plain" { plain_syncs = probe.calls }
				if e == .None {
					testing.expectf(t, r.durable && r.restarts == item.used && content_is(data, item.heads - 1, 0, 6), "%s: %v", item.name, r)
					testing.expectf(t, probe.calls == plain_syncs && plain_syncs > 0, "%s: %d syncs, want %d", item.name, probe.calls, plain_syncs)
				} else {
					testing.expectf(t, string(data) == "old", "%s: %v", item.name, data)
				}
				if e != .None && details {
					testing.expectf(t, f.restarts == item.used && f.cleanup_failed == item.deny_cleanup && !f.published, "%s: %v", item.name, f)
				}
			}
		}
	}
}

@(test)
test_restart_allocation_sweep :: proc(t: ^testing.T) {
	dir := fresh_dir("move-allocations")
	defer os.remove_all(dir)
	dest := strings.concatenate({dir, "/out.bin"}, context.temp_allocator)
	for call in Call {
		failed, done := 0, false
		for k in 1 ..= 2000 {
			if !testing.expect(t, os.write_entire_file(dest, "old") == nil) { return }
			server := Moving_Server{sizes = {10, 6}}
			// One worker: the calling thread and the worker never allocate at the same time.
			fault := Fault{inner = context.allocator}
			c: Client
			hooks := Hooks{user = &server, transport = moving_transport, sleep = moving_sleep}
			if !testing.expect_value(t, client_init(&c, test_config(), hooks, fault_allocator(&fault)), Error.None) { return }
			defer client_destroy(&c)
			fault.count, fault.fail_at = 0, k
			f: Failure
			defer failure_destroy(&f)
			r, e := download(&c, call, dest, one_worker(1), &f if k % 2 == 0 else nil)
			defer object_meta_destroy(&r.meta, c.allocator)
			data, _ := os.read_entire_file(dest, context.temp_allocator)
			testing.expectf(t, dir_count(dir) == 1, "%v, allocation %d: a stage is left", call, k)
			if e == .None {
				testing.expectf(t, content_is(data, 1, 0, 6) && r.restarts == 1, "%v, allocation %d: %v", call, k, data)
				if fault.count < k {
					done = true
					break
				}
				continue
			}
			failed += 1
			testing.expectf(t, e == .Allocation && string(data) == "old", "%v, allocation %d: %v %v", call, k, e, data)
			testing.expectf(t, k % 2 == 1 || f.err == e && f.restarts == server.heads - 1 || f.restarts == server.heads, "%v, allocation %d: %v", call, k, f)
		}
		testing.expectf(t, done && failed > 40, "%v: %d allocations failed", call, failed)
	}
}
