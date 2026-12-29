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

@(private)
Range_Scenario :: enum {
	Normal, Reverse, Busy_Once, Cut_Once, Busy_Always, Changed, New_Tag, Ignores_Range,
	Gone, Unsatisfiable, Bad_Total, Cancel_Body, Cancel_Backoff, Small, Not_Modified,
	Busy_Over_Once,
}

@(private)
Range_Server :: struct {
	mode: Range_Scenario,
	lock: sync.Mutex,
	heads, gets, active, peak: int,
	starts: [10]int,
	invalid: bool,
	finished: [10]bool, // guarded by lock
	cancel_ready: bool, // atomic
	cancel_stop: ^bool, // lifetime: borrowed from the group during this worker's exchange and backoff
}

RANGE_BYTES :: 10

@(private = "file")
range_server_cancel :: proc(user: rawptr) -> bool {
	// lifetime: the test owns the server until the download returns.
	server := (^Range_Server)(user)
	return sync.atomic_load(&server.cancel_ready)
}

@(private)
range_server_sleep :: proc(user: rawptr, _: u64) {
	// lifetime: the test owns the server until the download returns.
	server := (^Range_Server)(user)
	if server.mode == .Cancel_Backoff {
		sync.atomic_store(&server.cancel_ready, true)
		// Wait for the coordinator's stop flag before the retry may proceed.
		sync.mutex_lock(&server.lock)
		stop := server.cancel_stop // lifetime: the stage owner joins this worker before releasing it.
		sync.mutex_unlock(&server.lock)
		start := time.tick_now()
		for stop != nil && !sync.atomic_load(stop) && time.tick_since(start) < 5 * time.Second {
			time.sleep(time.Millisecond)
		}
	}
}

@(private = "file")
range_test_bytes :: proc(first, last: int, buffer: []u8) -> []u8 {
	result := buffer[:last - first + 1]
	for &b, i in result { b = u8((first + i) * 19 + 3) }
	return result
}

@(private = "file")
range_reply :: proc(req: http.Request, status: int, headers: []http.Field, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	// The response owns the field array. Its strings are fixed fixture text.
	fields, ae := make([]http.Field, len(headers), allocator)
	if ae != nil { return {}, {err = .Allocation} }
	copy(fields, headers)
	head := http.Head{status = status, fields = fields}
	if decision := req.decide(req.user, &head); decision.action != .Memory {
		http.head_destroy(&head, allocator)
		return {}, {err = .Head_Rejected, status = status}
	}
	return {head = head, allocator = allocator}, {}
}

@(private)
range_server_transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	// lifetime: the test owns the server, and the exchange owns the gate.
	server := (^Range_Server)(user)
	if req.method == .HEAD {
		sync.mutex_lock(&server.lock)
		server.heads += 1
		sync.mutex_unlock(&server.lock)
		if server.mode == .Not_Modified {
			if field_of(req.headers, "if-none-match") != "\"v1\"" { return {}, {err = .Invalid_Input} }
			return range_reply(req, 304, nil, allocator)
		}
		return range_reply(req, 200, {{"content-length", "10"}, {"etag", "\"v1\""}}, allocator)
	}

	range := field_of(req.headers, "range")
	first, last := 0, RANGE_BYTES - 1
	if server.mode != .Small {
		dash := strings.index_byte(range, '-')
		if dash <= 6 || !strings.has_prefix(range, "bytes=") {
			return {}, {err = .Invalid_Input}
		}
		f, ok_f := parse_u64_dec(range[6:dash])
		l, ok_l := parse_u64_dec(range[dash + 1:])
		if !ok_f || !ok_l || f > l || l >= RANGE_BYTES { return {}, {err = .Invalid_Input} }
		first, last = int(f), int(l)
	}
	sync.mutex_lock(&server.lock)
	server.gets += 1
	server.active += 1
	server.peak = max(server.active, server.peak)
	server.starts[first] += 1
	start_count := server.starts[first]
	auth := field_of(req.headers, "authorization")
	if (auth != "" && range != "" && !strings.contains(auth, ";if-match;range;")) ||
	   field_of(req.headers, "if-match") != "\"v1\"" ||
	   req.method != .GET || (server.mode == .Small && range != "") {
		server.invalid = true
	}
	sync.mutex_unlock(&server.lock)
	defer {
		sync.mutex_lock(&server.lock)
		server.active -= 1
		server.finished[first] = true
		sync.mutex_unlock(&server.lock)
	}

	if server.mode == .Reverse && first == 4 {
		// Keep this request active until part zero has reached the peer.
		start := time.tick_now()
		for {
			sync.mutex_lock(&server.lock)
			first_started := server.starts[0] > 0
			sync.mutex_unlock(&server.lock)
			if first_started { break }
			if time.tick_since(start) > 5 * time.Second { return {}, {err = .Invalid_Input} }
			time.sleep(time.Millisecond)
		}
	}
	if first == 0 && (server.mode == .Reverse || server.mode == .Busy_Always) {
		// Later parts complete before part zero. For Busy_Always this
		// leaves a stage with full length despite missing part zero.
		// Bound the wait so a scheduler regression does not hang the fixture.
		start := time.tick_now()
		for {
			sync.mutex_lock(&server.lock)
			later := 8 if server.mode == .Busy_Always else 4
			released := server.finished[later]
			sync.mutex_unlock(&server.lock)
			if released { break }
			if time.tick_since(start) > 5 * time.Second { return {}, {err = .Invalid_Input} }
			time.sleep(time.Millisecond)
		}
	}

	status := 206
	tag := "\"v1\""
	total := RANGE_BYTES
	if server.mode == .Small { status = 200 }
	if first == 0 {
		#partial switch server.mode {
		case .Busy_Always: return range_reply(req, 503, nil, allocator)
		case .Cancel_Backoff:
			sync.mutex_lock(&server.lock)
			// lifetime: download_parts owns the flag until this worker joins.
			server.cancel_stop = &(^Gate)(req.user).part.group.stop
			sync.mutex_unlock(&server.lock)
			return range_reply(req, 503, nil, allocator)
		case .Busy_Once: if start_count == 1 { return range_reply(req, 503, nil, allocator) }
		case .Busy_Over_Once:
			// What the transport reports when a 503 has more error text than the cap.
			if start_count == 1 { return {}, {err = .Limit, phase = .Body, status = 503} }
		case .Changed: return range_reply(req, 412, {{"x-amz-request-id", "changed-1"}}, allocator)
		case .Gone: return range_reply(req, 404, nil, allocator)
		case .Unsatisfiable: return range_reply(req, 416, nil, allocator)
		case .New_Tag: tag, total = "\"v2\"", 11
		case .Bad_Total: total = 11
		case .Ignores_Range: status = 200
		}
	}

	cr_buf: [48]u8
	length_buf: [12]u8
	headers := [?]http.Field{
		{"content-range", fmt.bprintf(cr_buf[:], "bytes %d-%d/%d", first, last, total)},
		{"content-length", fmt.bprintf(length_buf[:], "%d", last - first + 1)},
		{"etag", tag},
	}
	head := http.Head{status = status, fields = headers[:]}
	decision := req.decide(req.user, &head)
	if decision.action == .Reject { return {}, {err = .Head_Rejected, status = status} }
	// No success allocation is needed. The gate has already borrowed and
	// finished reading the headers on this stack.
	packet: [RANGE_BYTES]u8
	payload := range_test_bytes(first, last, packet[:])
	if decision.expected != Maybe(u64)(u64(len(payload))) { return {}, {err = .Length_Mismatch, status = status} }
	if server.mode == .Small {
		if decision.action != .File || sys_write(decision.region.fd, raw_data(payload), uint(len(payload))) != len(payload) {
			return {}, {err = .File_Io, status = status}
		}
	} else {
		if decision.action != .Stream || decision.stream == nil || req.limits.max_response < u64(len(payload)) {
			return {}, {err = .Invalid_Input, status = status}
		}
		if server.mode == .Cut_Once && first == 0 && start_count == 1 {
			if decision.stream(req.user, payload[:1]) == .Stop { return {}, {err = .Cancelled, status = status} }
			return {}, {err = .Truncated, status = status, committed = 1}
		}
		if decision.stream(req.user, payload[:1]) == .Stop { return {}, {err = .Cancelled, status = status} }
		if server.mode == .Cancel_Body {
			sync.atomic_store(&server.cancel_ready, true)
			group := (^Gate)(req.user).part.group // lifetime: the download retains the group through the exchange.
			start := time.tick_now()
			for !sync.atomic_load(&group.stop) {
				if time.tick_since(start) > 5 * time.Second { return {}, {err = .Invalid_Input, status = status} }
				time.sleep(time.Millisecond)
			}
		}
		if decision.stream(req.user, payload[1:]) == .Stop { return {}, {err = .Cancelled, status = status} }
	}
	return {head = {status = status}, count = u64(len(payload)), allocator = allocator}, {}
}

@(private = "file")
run_range_fixture :: proc(
	t: ^testing.T, name: string, mode: Range_Scenario, want: Error, workers: int,
	anonymous := false, digest: Maybe(string) = nil, mismatch := false,
) {
	dir := fresh_dir(name)
	defer os.remove_all(dir)
	dest, ae := strings.concatenate({dir, "/out.bin"}, context.allocator)
	if ae != nil { testing.fail(t); return }
	defer delete(dest, context.allocator)
	if !testing.expect(t, os.write_entire_file(dest, "old") == nil) { return }

	server := Range_Server{mode = mode}
	cfg := test_config()
	cfg.retries = 2
	cfg.max_response_bytes = 1 // the range path must lift the memory cap
	if anonymous {
		cfg.auth = .Anonymous
		cfg.credentials = {}
	}
	// lifetime: this call owns the server through client destruction and all joins.
	hooks := Hooks{user = &server, transport = range_server_transport, sleep = range_server_sleep}
	client: Client
	// lifetime: this call keeps the synchronized allocator until all workers
	// have joined and all results, diagnostics and client data are destroyed.
	locked: mem.Mutex_Allocator
	mem.mutex_allocator_init(&locked, context.allocator)
	if !testing.expect_value(t, client_init(&client, cfg, hooks, mem.mutex_allocator(&locked)), Error.None) { return }
	defer client_destroy(&client)
	opts := Parallel_Options{
		part_size = 4, parallel_above = 8, workers = workers, expected_sha256 = digest,
		cancel = range_server_cancel, cancel_user = &server,
	}
	if mode == .Small { opts.parallel_above = 10 }
	if mode == .Not_Modified { opts.if_none_match = "\"v1\"" }
	failure: Failure
	defer failure_destroy(&failure)
	result, e := download_parallel_limits(&client, "example-bucket", "book", dest, opts, 1, &failure)
	defer parallel_result_destroy(&result, client.allocator)
	testing.expect_value(t, e, want)

	data, re := os.read_entire_file(dest, context.allocator)
	if !testing.expect(t, re == nil) { return }
	defer delete(data, context.allocator)
	testing.expect_value(t, dir_count(dir), 1)
	testing.expect_value(t, server.heads, 1)
	testing.expect(t, !server.invalid, "If-Match on every part and a valid request method")
	testing.expect(t, server.peak <= workers, "bounded simultaneous requests")
	if want == .None {
		// Oracle: bytes computed in object order independently of the Range plan.
		expected: [RANGE_BYTES]u8
		for &b, i in expected { b = u8(i * 19 + 3) }
		testing.expect_value(t, string(data), string(expected[:]))
		testing.expect_value(t, result.downloaded, u64(RANGE_BYTES))
		testing.expect_value(t, result.verified, digest != nil)
		if mode == .Small {
			testing.expect_value(t, server.gets, 1)
			testing.expect_value(t, result.parts, u64(0))
		} else {
			testing.expect_value(t, result.parts, u64(3))
			testing.expect_value(t, server.starts[4], 1)
			testing.expect_value(t, server.starts[8], 1)
			testing.expect_value(t, server.starts[0], 2 if mode == .Busy_Once || mode == .Cut_Once || mode == .Busy_Over_Once else 1)
			if mode == .Reverse { testing.expect_value(t, server.peak, 2) }
		}
	} else {
		testing.expect_value(t, string(data), "old")
		testing.expect_value(t, result.downloaded, u64(0))
		testing.expect_value(t, failure.cancelled, mode == .Cancel_Body || mode == .Cancel_Backoff)
		testing.expect_value(t, failure.digest_mismatch, mismatch)
		if mode == .Not_Modified { testing.expect_value(t, server.gets, 0) }
		if mode == .Changed {
			testing.expect_value(t, failure.request_id, "changed-1")
			testing.expect_value(t, failure.status, 412)
		}
		if !mismatch && mode != .Cancel_Body && mode != .Cancel_Backoff && mode != .Not_Modified {
			testing.expect_value(t, failure.part_number, u64(1))
			expected_attempts := 3 if mode == .Busy_Always else 1
			testing.expect_value(t, failure.attempts, expected_attempts)
			testing.expect_value(t, server.gets, expected_attempts + (2 if mode == .Busy_Always else 0))
		}
	}
}

@(test)
test_parallel_download_transfer :: proc(t: ^testing.T) {
	// SHA-256 of the fixture byte pattern in object order.
	digest :: "932555c0022351bc94a5b188688951a808d37b2118befdbccec904035e4b325b"
	run_range_fixture(t, "parts-reverse", .Reverse, .None, 2, digest = digest)
	run_range_fixture(t, "parts-anonymous", .Normal, .None, 3, anonymous = true)
	run_range_fixture(t, "parts-small", .Small, .None, 2, digest = digest)
	run_range_fixture(t, "parts-not-modified", .Not_Modified, .Not_Modified, 2)
}

@(test)
test_parallel_download_retry_and_rollback :: proc(t: ^testing.T) {
	run_range_fixture(t, "parts-busy-once", .Busy_Once, .None, 2)
	run_range_fixture(t, "parts-busy-over", .Busy_Over_Once, .None, 2)
	run_range_fixture(t, "parts-cut-once", .Cut_Once, .None, 2)
	run_range_fixture(t, "parts-exhausted", .Busy_Always, .Unavailable, 2)
	run_range_fixture(t, "parts-412", .Changed, .Precondition_Failed, 1)
	run_range_fixture(t, "parts-new-tag", .New_Tag, .Precondition_Failed, 1)
	run_range_fixture(t, "parts-ignored-range", .Ignores_Range, .Invalid_Response, 1)
	run_range_fixture(t, "parts-gone", .Gone, .Not_Found_Object, 1)
	run_range_fixture(t, "parts-416", .Unsatisfiable, .Invalid_Range, 1)
	run_range_fixture(t, "parts-bad-total", .Bad_Total, .Invalid_Response, 1)
	run_range_fixture(t, "parts-digest-mismatch", .Normal, .Invalid_Response, 2,
		digest = EMPTY_SHA256_HEX, mismatch = true)
	run_range_fixture(t, "parts-small-digest-mismatch", .Small, .Invalid_Response, 2,
		digest = EMPTY_SHA256_HEX, mismatch = true)
	run_range_fixture(t, "parts-cancel-body", .Cancel_Body, .Invalid_Input, 1)
	run_range_fixture(t, "parts-cancel-backoff", .Cancel_Backoff, .Invalid_Input, 1)
}

@(test)
test_parallel_download_validation :: proc(t: ^testing.T) {
	server := Range_Server{}
	client: Client
	cfg := test_config()
	// lifetime: the test owns the fixture through all client calls.
	hooks := Hooks{user = &server, transport = range_server_transport}
	if !testing.expect_value(t, client_init(&client, cfg, hooks), Error.None) { return }
	defer client_destroy(&client)

	dir := fresh_dir("parts-validation")
	defer os.remove_all(dir)
	dest, ae := strings.concatenate({dir, "/out.bin"}, context.allocator)
	if ae != nil { testing.fail(t); return }
	defer delete(dest, context.allocator)
	failure: Failure
	defer failure_destroy(&failure)
	bad_options := [?]struct{opts: Parallel_Options, err: Error}{
		{{part_size = MIN_PART_SIZE - 1}, .Invalid_Input},
		{{part_size = MAX_PART_SIZE + 1}, .Invalid_Input},
		{{workers = MAX_DOWNLOAD_WORKERS + 1}, .Invalid_Input},
		{{workers = -1}, .Invalid_Input},
		{{expected_sha256 = ""}, .Invalid_Input},
		{{expected_sha256 = "E3B0C44298FC1C149AFBF4C8996FB92427AE41E4649B934CA495991B7852B855"}, .Invalid_Input},
		{{if_none_match = "bad tag"}, .Invalid_Header},
	}
	for bad in bad_options {
		_, e := download_file_parallel(&client, "example-bucket", "book", dest, bad.opts, &failure)
		testing.expect_value(t, e, bad.err)
	}
	_, cancel_error := download_file_parallel(&client, "example-bucket", "book", dest, {
		cancel = proc(_: rawptr) -> bool { return true },
	}, &failure)
	testing.expect_value(t, cancel_error, Error.Invalid_Input)
	testing.expect(t, failure.cancelled)
	testing.expect_value(t, server.heads, 0)

	_, limit_error := download_file_parallel(&client, "example-bucket", "book", dest, {max_bytes = 9}, &failure)
	testing.expect_value(t, limit_error, Error.Limit)
	testing.expect_value(t, server.heads, 1)
	testing.expect_value(t, server.gets, 0)
	testing.expect_value(t, dir_count(dir), 0)
}

// The stage is read in many pieces: all of them count, and cancel is asked once for each 1 MiB.
@(test)
test_stage_digest_of_a_long_file :: proc(t: ^testing.T) {
	dir := fresh_dir("stage-digest")
	stage, se := stage_create(fmt.tprintf("%s/book", dir), context.allocator)
	if !testing.expect_value(t, se, Error.None) { return }
	defer stage_discard(&stage)
	data, ae := make([]u8, 2 << 20 + 17)
	if !testing.expect(t, ae == nil) { return }
	defer delete(data)
	for &b, i in data { b = u8(i ~ i >> 8 ~ i >> 16) }
	if !testing.expect(t, pwrite_all(stage.fd, 0, data)) { return }

	Asked :: struct { count, stop_at: int }
	asked: Asked
	opts := Parallel_Options{cancel_user = &asked, cancel = proc(user: rawptr) -> bool {
		a := (^Asked)(user)
		a.count += 1
		return a.count == a.stop_at
	}}
	for length in ([?]int{0, 1, SCRATCH_BYTES, SCRATCH_BYTES + 1, 1 << 20, len(data)}) {
		got, e := stage_sha256(&stage, u64(length), &opts)
		testing.expectf(t, e == .None && got == sigv4.digest_hex(sigv4.sha256(data[:length])), "%d bytes: %v", length, e)
	}
	asked = {}
	_, e := stage_sha256(&stage, u64(len(data)), &opts)
	testing.expect(t, e == .None && asked.count == 3)
	asked = {stop_at = 2}
	got, cancelled := stage_sha256(&stage, u64(len(data)), &opts)
	testing.expect(t, cancelled == .Invalid_Input && got == {} && asked.count == 2)
	asked = {}
	_, e = stage_sha256(&stage, u64(len(data)) + 1, &opts) // the file is too short
	testing.expect_value(t, e, Error.File_Io)
}
