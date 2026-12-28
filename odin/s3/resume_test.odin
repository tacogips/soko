#+test
#+build darwin
package s3

import "core:c"
import "core:encoding/hex"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import posix "core:sys/posix"
import "core:testing"
import "core:time"
import "../../vendor/odin-http-client/odin/http"
import "../publish/disk"
import "../sigv4"

// Part_Server holds one object. Version v has the tag "v<v + 1>" and bytes of its own.
@(private = "file")
Part_Server :: struct {
	size:       int,
	refuse_at:  int, // the GET that starts here ends with an error that is never repeated; -1: none
	cut_at:     int, // the first GET that starts here breaks off after one byte; -1: none
	hold_at:    int, // the GET that starts here waits until the download stops; -1: none
	move_at:    int, // the version changes when this GET comes; -1: none
	next_size:  int, // size of the version that follows
	lock:       sync.Mutex,
	// Guarded by lock until the call has returned.
	version, heads, gets: int,
	starts:     [32]int,
	invalid:    bool,
	length:     [16]u8, // text for the last HEAD
	pressed:    bool, // atomic: the caller cancels
	asked:      int, // cancel questions after the download was cancelled; calling thread only
}

@(private = "file")
TAGS := [?]string{"\"v1\"", "\"v2\"", "\"v3\""}

@(private = "file")
part_server :: proc(size := 10) -> Part_Server {
	return {size = size, refuse_at = -1, cut_at = -1, hold_at = -1, move_at = -1}
}

@(private = "file")
part_byte :: proc(version, i: int) -> u8 { return u8(i * 19 + 3 + version * 101) }

@(private = "file")
part_cancel :: proc(user: rawptr) -> bool {
	s := (^Part_Server)(user) // lifetime: the test owns the server until the call returns
	if !sync.atomic_load(&s.pressed) { return false }
	s.asked += 1
	return true
}

@(private = "file")
part_sleep :: proc(_: rawptr, _: u64) {}

@(private = "file")
part_transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	s := (^Part_Server)(user) // lifetime: the test owns the server until the call returns
	if req.method == .HEAD {
		sync.mutex_lock(&s.lock)
		defer sync.mutex_unlock(&s.lock)
		s.heads += 1
		fields, ae := make([]http.Field, 2, allocator)
		if ae != nil { return {}, {err = .Allocation} }
		fields[0] = {"content-length", fmt.bprintf(s.length[:], "%d", s.size)}
		fields[1] = {"etag", TAGS[s.version]}
		head := http.Head{status = 200, fields = fields}
		if req.decide(req.user, &head).action != .Memory { sync.atomic_store(&s.invalid, true) }
		return {head = head, allocator = allocator}, {}
	}
	text := field_of(req.headers, "range")
	first, last := 0, 0
	if text != "" {
		dash := strings.index_byte(text, '-')
		if dash <= 6 { return {}, {err = .Invalid_Input} }
		f, ok_f := parse_u64_dec(text[len("bytes="):dash])
		l, ok_l := parse_u64_dec(text[dash + 1:])
		if !ok_f || !ok_l || f > l || l >= 32 { return {}, {err = .Invalid_Input} }
		first, last = int(f), int(l)
	}
	sync.mutex_lock(&s.lock)
	s.gets += 1
	s.starts[first] += 1
	tries := s.starts[first]
	if first == s.move_at {
		s.version += 1
		s.size, s.move_at = s.next_size, -1
	}
	version, size := s.version, s.size
	sync.mutex_unlock(&s.lock)
	if field_of(req.headers, "if-match") != TAGS[version] { return {head = {status = 412}, allocator = allocator}, {} }
	if first == s.refuse_at { return {}, {err = .Tls_Validation, phase = .Handshake} }
	status := 206
	if text == "" { status, last = 200, size - 1 }
	buffers: [2][64]u8
	data: [32]u8
	body := data[:last - first + 1]
	for &b, i in body { b = part_byte(version, first + i) }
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
		if decision.stream(req.user, body[:1]) == .Stop { return {}, {err = .Cancelled, status = status} }
		if first == s.cut_at && tries == 1 { return {}, {err = .Truncated, phase = .Body, status = status, committed = 1} }
		if first == s.hold_at {
			sync.atomic_store(&s.pressed, true)
			group := (^Gate)(req.user).part.group // lifetime: the call retains the group through the exchange
			wait_for(&group.stop)
		}
		if len(body) > 1 && decision.stream(req.user, body[1:]) == .Stop { return {}, {err = .Cancelled, status = status} }
	case: return {}, {err = .Invalid_Input, status = status}
	}
	return {head = {status = status}, count = u64(len(body)), allocator = allocator}, {}
}

@(private = "file")
wait_for :: proc(flag: ^bool) {
	start := time.tick_now()
	for !sync.atomic_load(flag) && time.tick_since(start) < 20 * time.Second { time.sleep(time.Millisecond) }
}

// Bench is a directory with an old file, and a client on a Part_Server. It must not move after setup.
@(private = "file")
Bench :: struct {
	dir, dest:   string,
	data, table: string,
	server:      Part_Server,
	fault:       Stage_Fault,
	locked:      mem.Mutex_Allocator,
	client:      Client,
}

@(private = "file")
bench_open :: proc(t: ^testing.T, b: ^Bench, name: string, size := 10) -> bool {
	b.dir = fresh_dir(fmt.tprintf("resume-%s", name))
	b.dest = strings.concatenate({b.dir, "/book"}, context.temp_allocator)
	b.data = strings.concatenate({b.dir, "/.soko-s3-part-92719fe0cf8cd51592af31ee8a5736d7"}, context.temp_allocator)
	b.table = strings.concatenate({b.data, ".table"}, context.temp_allocator)
	b.server = part_server(size)
	mem.mutex_allocator_init(&b.locked, context.allocator)
	hooks := Hooks{user = &b.server, transport = part_transport, sleep = part_sleep}
	if !testing.expect_value(t, client_init(&b.client, test_config(), hooks, mem.mutex_allocator(&b.locked)), Error.None) { return false }
	b.client.stage_fault = &b.fault
	return testing.expect(t, os.write_entire_file(b.dest, "old") == nil)
}

@(private = "file")
bench_close :: proc(b: ^Bench) {
	client_destroy(&b.client)
	os.remove_all(b.dir)
}

@(private = "file")
by_parts :: proc(workers := 1) -> Parallel_Options {
	return {part_size = 4, workers = workers, resume = true} // parallel_above stays at its default
}

// go makes one call and forgets what the server counted before. The result keeps no memory.
@(private = "file")
go :: proc(b: ^Bench, opts: Parallel_Options, f: ^Failure) -> (Parallel_Result, Error) {
	b.server.heads, b.server.gets, b.server.starts = 0, 0, {}
	r, e := download_parallel_limits(&b.client, "example-bucket", "book", b.dest, opts, 1, f)
	object_meta_destroy(&r.meta, b.client.allocator)
	return r, e
}

@(private = "file")
file_is :: proc(b: ^Bench, version, first, count: int) -> bool {
	data, e := os.read_entire_file(b.dest, context.temp_allocator)
	if e != nil || len(data) != count { return false }
	for v, i in data { if v != part_byte(version, first + i) { return false } }
	return true
}

@(private = "file")
file_is_old :: proc(b: ^Bench) -> bool {
	data, e := os.read_entire_file(b.dest, context.temp_allocator)
	return e == nil && string(data) == "old"
}

// leave_parts makes a call that fails at the GET for `at`, with the parts before it on the disk.
@(private = "file")
leave_parts :: proc(t: ^testing.T, b: ^Bench, at := 8, opts: Maybe(Parallel_Options) = nil) -> bool {
	f: Failure
	defer failure_destroy(&f)
	b.server.refuse_at = at
	r, e := go(b, opts.? or_else by_parts(), &f)
	b.server.refuse_at = -1
	ok := testing.expect_value(t, e, Error.Tls_Validation)
	ok &= testing.expectf(t, f.resumable && !f.cleanup_failed && r == {} && f.part_number == u64(at / 4 + 1), "%v", f)
	return testing.expect(t, file_is_old(b) && os.exists(b.data) && os.exists(b.table) && dir_count(b.dir) == 3) && ok
}

// put writes a file for a hook that has no testing.T. The checks after the call would notice a failure.
@(private = "file")
put :: proc(path: string, data: []u8) { _ = os.write_entire_file(path, data) }

// open_files counts the descriptors of this process that lead to dir or to a file in it.
@(private = "file")
open_files :: proc(dir: string) -> int {
	F_GETPATH :: 50
	leaf := fmt.tprintf("%s/", dir[strings.last_index_byte(dir, '/'):])
	n := 0
	for fd in 0 ..< 1024 {
		path: [4096]u8
		if posix.fcntl(posix.FD(fd), posix.FCNTL_Cmd(F_GETPATH), &path[0]) == -1 { continue }
		if strings.contains(fmt.tprintf("%s/", cstring(&path[0])), leaf) { n += 1 }
	}
	return n
}

@(test)
test_resume_identity_vectors :: proc(t: ^testing.T) {
	name := Download_Name{"http://127.0.0.1:9", .Path_Style, "example-bucket", "本/a b", "v1", 10, 1, 9, 4}
	text :: proc(d: Digest) -> string {
		d := d
		out, _ := hex.encode(d[:], context.temp_allocator)
		return string(out)
	}
	id := download_identity(name)
	testing.expect_value(t, text(id), "b698980bdfc5d562c85c73de4c61afd0a05a4d2004e098c6bddb28088b774559")
	entry :: proc(id: Digest, index: u64, pieces: ..[]u8) -> Digest {
		h: Entry_Hash
		entry_init(&h, id, index)
		for p in pieces { entry_update(&h, p) }
		return entry_final(&h)
	}
	first := entry(id, 0, {1, 2, 3, 4})
	testing.expect_value(t, text(first), "6e1a0c4699bc3e4106648eb478be606ec6fda2ac1d50a2a5d1033318591412ec")
	testing.expect_value(t, text(entry(id, 258, {1, 2, 3, 4})), "fba97eca46198aff9952c6b8246e18fb4e21c59b373a6f404d2ba5d6909698ed")
	testing.expect_value(t, entry(id, 0, {1}, {}, {2, 3, 4}), first)

	seen: [11]Digest
	seen[0] = id
	change := [10]proc(d: ^Download_Name){
		proc(d: ^Download_Name) { d.endpoint = "http://127.0.0.1:8" },
		proc(d: ^Download_Name) { d.addressing = .Virtual_Host },
		proc(d: ^Download_Name) { d.bucket = "example-bucketa" },
		proc(d: ^Download_Name) { d.key = "a b" },
		proc(d: ^Download_Name) { d.etag = "v2" },
		proc(d: ^Download_Name) { d.total = 11 },
		proc(d: ^Download_Name) { d.first = 0 },
		proc(d: ^Download_Name) { d.length = 8 },
		proc(d: ^Download_Name) { d.size = 5 },
		proc(d: ^Download_Name) { d.first, d.total = 10, 1 }, // two fields that changed places
	}
	for edit, i in change {
		other := name
		edit(&other)
		seen[i + 1] = download_identity(other)
		for earlier, j in seen[:i + 1] { testing.expectf(t, earlier != seen[i + 1], "changes %d and %d", j, i + 1) }
	}
	a, b := name, name
	a.bucket, a.key = "example-bucketa", "b"
	b.bucket, b.key = "example-bucket", "ab"
	testing.expect(t, download_identity(a) != download_identity(b), "a border between two fields")
}

@(test)
test_resume_off :: proc(t: ^testing.T) {
	b: Bench
	if !bench_open(t, &b, "off") { return }
	defer bench_close(&b)
	opts := Parallel_Options{part_size = 4, parallel_above = 4, workers = 1}
	b.server.refuse_at = 8
	f: Failure
	defer failure_destroy(&f)
	r, e := go(&b, opts, &f)
	testing.expect(t, e == .Tls_Validation && !f.resumable && f.part_number == 3 && r == {} && file_is_old(&b))
	testing.expect_value(t, dir_count(b.dir), 1)
	b.server.refuse_at = -1
	r, e = go(&b, opts, &f)
	testing.expect(t, e == .None && r.parts == 3 && r.reused == 0 && !r.leftover && file_is(&b, 0, 0, 10))
	testing.expect_value(t, b.server.gets, 3)
	opts.parallel_above = 0 // the default: one GET
	r, e = go(&b, opts, &f)
	testing.expect(t, e == .None && r.parts == 0 && b.server.gets == 1)
	testing.expect_value(t, dir_count(b.dir), 1)
}

@(test)
test_resume_fetches_only_what_is_missing :: proc(t: ^testing.T) {
	for details in ([2]bool{true, false}) {
		b: Bench
		if !bench_open(t, &b, "missing") { return }
		defer bench_close(&b)
		b.server.refuse_at = 4
		f: Failure
		defer failure_destroy(&f)
		_, e := go(&b, by_parts(4), &f if details else nil)
		testing.expect(t, e == .Tls_Validation && f.resumable == details && file_is_old(&b))
		b.server.refuse_at = -1
		// Which of the other parts were whole depends on the threads; the disk says it.
		kept := parts_on_disk(&b, 0)
		testing.expect(t, !kept[1])
		r, again := go(&b, by_parts(4), &f if details else nil)
		testing.expect(t, again == .None && r.parts == 3 && file_is(&b, 0, 0, 10) && !r.leftover)
		reused := u64(0)
		for had, i in kept {
			testing.expect_value(t, b.server.starts[i * 4], 0 if had else 1)
			if had { reused += 4 if i < 2 else 2 }
		}
		testing.expect_value(t, r.reused, reused)
		testing.expect_value(t, dir_count(b.dir), 1)
		testing.expect_value(t, open_files(b.dir), 0)
	}
	// One worker: always the first two parts.
	b: Bench
	if !bench_open(t, &b, "one-worker") { return }
	defer bench_close(&b)
	if !leave_parts(t, &b) { return }
	b.server.cut_at = 8 // the hash of the part must begin again
	r, e := go(&b, by_parts(), nil)
	testing.expect(t, e == .None && r.reused == 8 && b.server.starts[8] == 2 && b.server.gets == 2 && b.server.heads == 1)
	testing.expect(t, file_is(&b, 0, 0, 10) && dir_count(b.dir) == 1)

	b.server.cut_at = 0
	testing.expect(t, os.write_entire_file(b.dest, "old") == nil)
	if !leave_parts(t, &b) { return }
	b.server.cut_at = -1
	r, e = go(&b, by_parts(), nil)
	testing.expect(t, e == .None && r.reused == 8 && b.server.gets == 1, "a part that was cut once has its entry")
}

// parts_on_disk computes the entries again from the files.
@(private = "file")
parts_on_disk :: proc(b: ^Bench, version: int) -> (out: [3]bool) {
	data, de := os.read_entire_file(b.data, context.temp_allocator)
	table, te := os.read_entire_file(b.table, context.temp_allocator)
	if de != nil || te != nil || len(data) != 10 { return }
	id := download_identity({b.client.endpoint, .Path_Style, "example-bucket", "book", strings.trim(TAGS[version], "\""), 10, 0, 10, 4})
	for &ok, i in out {
		if len(table) < (i + 1) * 32 { continue }
		h: Entry_Hash
		entry_init(&h, id, u64(i))
		entry_update(&h, data[i * 4:min(i * 4 + 4, 10)])
		want := entry_final(&h)
		ok = string(want[:]) == string(table[i * 32:][:32])
	}
	return
}

@(test)
test_resume_after_a_failed_publication :: proc(t: ^testing.T) {
	Case :: struct {
		name:      string,
		durable:   bool,
		point:     Stage_Fault_Point,
		sync_at:   int,
		visible:   bool,
	}
	cases := [?]Case {
		{name = "rename", point = .Rename},
		{name = "sync", point = .Sync},
		{name = "close", point = .Close},
		{name = "durable-rename", durable = true, point = .Rename},
		{name = "durable-close", durable = true, point = .Close},
		{name = "durable-sync", durable = true, sync_at = 1},
		{name = "durable-ancestor", durable = true, sync_at = 2},
		{name = "after-rename", durable = true, visible = true},
	}
	for item in cases {
		b: Bench
		if !bench_open(t, &b, fmt.tprintf("publish-%s", item.name)) { return }
		defer bench_close(&b)
		probe := Durable_Probe{dest = b.dest, fail_at = item.sync_at, fail_visible = item.visible}
		b.fault = {point = item.point, remaining = 1, user = &probe, sync = durable_probe_sync}
		opts := by_parts()
		opts.durable = item.durable
		f: Failure
		defer failure_destroy(&f)
		r, e := go(&b, opts, &f)
		testing.expectf(t, e == .File_Io && r == {} && !f.cleanup_failed, "%s: %v %v", item.name, e, f)
		testing.expectf(t, f.published == item.visible && f.resumable != item.visible, "%s: %v", item.name, f)
		testing.expectf(t, file_is(&b, 0, 0, 10) if item.visible else file_is_old(&b), "%s: file", item.name)
		testing.expectf(t, dir_count(b.dir) == (1 if item.visible else 3) && open_files(b.dir) == 0, "%s: files", item.name)
		b.fault = {}
		r, e = go(&b, opts, &f)
		testing.expectf(t, e == .None && r.durable == item.durable && file_is(&b, 0, 0, 10), "%s: %v", item.name, e)
		if !item.visible { testing.expectf(t, r.reused == 10 && b.server.gets == 0 && b.server.heads == 1, "%s: %v", item.name, r) }
		testing.expectf(t, dir_count(b.dir) == 1 && open_files(b.dir) == 0, "%s: files at the end", item.name)
	}
}

@(test)
test_resume_with_restarts :: proc(t: ^testing.T) {
	b: Bench
	if !bench_open(t, &b, "restart") { return }
	defer bench_close(&b)
	opts := by_parts()
	opts.restarts = 1
	b.server.move_at, b.server.next_size = 8, 10
	r, e := go(&b, opts, nil)
	testing.expect(t, e == .None && r.restarts == 1 && r.reused == 0 && file_is(&b, 1, 0, 10) && dir_count(b.dir) == 1)
	testing.expect_value(t, b.server.gets, 6)

	// The new object is empty: the last round is one GET and does not take the files of the first one.
	b.server.move_at, b.server.next_size = 8, 0
	r, e = go(&b, opts, nil)
	testing.expect(t, e == .None && r.restarts == 1 && r.parts == 0 && !r.leftover && file_is(&b, 2, 0, 0))
	testing.expect_value(t, dir_count(b.dir), 1)

	// The last round ends before it takes the files: they are still there, and the failure says so.
	b.server = part_server()
	testing.expect(t, os.write_entire_file(b.dest, "old") == nil)
	b.server.move_at, b.server.next_size = 8, 20
	opts.max_bytes = 15
	f: Failure
	defer failure_destroy(&f)
	r, e = go(&b, opts, &f)
	testing.expect(t, e == .Limit && f.restarts == 1 && f.resumable && file_is_old(&b) && dir_count(b.dir) == 3)
}

@(test)
test_resume_cancelled :: proc(t: ^testing.T) {
	b: Bench
	if !bench_open(t, &b, "cancel") { return }
	defer bench_close(&b)
	opts := by_parts()
	opts.cancel, opts.cancel_user = part_cancel, &b.server
	b.server.hold_at = 4
	f: Failure
	defer failure_destroy(&f)
	_, e := go(&b, opts, &f)
	testing.expect(t, e == .Invalid_Input && f.cancelled && f.resumable && file_is_old(&b))
	testing.expect_value(t, b.server.asked, 1)
	testing.expect_value(t, parts_on_disk(&b, 0), [3]bool{true, false, false})

	// Now while the first part is read from the disk.
	Hold :: struct {
		server: ^Part_Server,
		blocks: int,
	}
	hold := Hold{server = &b.server}
	b.fault = {user = &hold, on_reuse = proc(user: rawptr, _, _: u64) {
		h := (^Hold)(user) // lifetime: the test owns it until the call returns; one worker
		h.blocks += 1
		sync.atomic_store(&h.server.pressed, true)
		time.sleep(200 * time.Millisecond) // the calling thread asks every 5 ms
	}}
	b.server.hold_at, b.server.asked = -1, 0
	sync.atomic_store(&b.server.pressed, false)
	_, e = go(&b, opts, &f)
	testing.expect(t, e == .Invalid_Input && f.cancelled && f.resumable && file_is_old(&b))
	testing.expect_value(t, b.server.gets, 0)
	testing.expect_value(t, b.server.asked, 1)
	testing.expect_value(t, hold.blocks, 1)
	b.fault = {}
	sync.atomic_store(&b.server.pressed, false)
	r, again := go(&b, opts, nil)
	testing.expect(t, again == .None && r.reused == 4 && file_is(&b, 0, 0, 10))
}

// A part longer than the read buffer: the stop is seen between two blocks.
@(test)
test_resume_stops_between_blocks :: proc(t: ^testing.T) {
	b: Bench
	if !bench_open(t, &b, "blocks") { return }
	defer bench_close(&b)
	LENGTH :: 3 * SCRATCH_BYTES
	bytes, ae := make([]u8, LENGTH, context.temp_allocator)
	if !testing.expect(t, ae == nil) { return }
	for &v, i in bytes { v = u8(i * 7 + i >> 9) }
	id := Digest{0 = 1}
	h: Entry_Hash
	entry_init(&h, id, 0)
	entry_update(&h, bytes)
	entry := entry_final(&h)
	testing.expect(t, os.write_entire_file(b.data, bytes) == nil && os.write_entire_file(b.table, entry[:]) == nil)
	data_fd := sys_open(cstring_of(b.data), O_RDONLY | O_CLOEXEC)
	table_fd := sys_open(cstring_of(b.table), O_RDONLY | O_CLOEXEC)
	defer { sys_close(data_fd); sys_close(table_fd) }
	Watch :: struct {
		stop:   bool,
		blocks: int,
		at:     u64, // press before this byte
	}
	for at in ([4]u64{max(u64), 0, SCRATCH_BYTES, 2 * SCRATCH_BYTES}) {
		w := Watch{at = at}
		fault := Stage_Fault{user = &w, on_reuse = proc(user: rawptr, _, done: u64) {
			w := (^Watch)(user) // lifetime: this loop owns it; no thread
			w.blocks += 1
			if done == w.at { sync.atomic_store(&w.stop, true) }
		}}
		files := Part_Files{active = true, table_fd = table_fd, identity = id, fault = &fault}
		ok := reuse_part(files, data_fd, 0, {last = LENGTH - 1, length = LENGTH}, &w.stop)
		testing.expect_value(t, ok, at == max(u64))
		testing.expect_value(t, w.blocks, 3 if ok else int(at / SCRATCH_BYTES) + 1)
	}
}

@(private = "file")
cstring_of :: proc(s: string) -> cstring { return strings.clone_to_cstring(s, context.temp_allocator) }

@(test)
test_resume_wrong_digest :: proc(t: ^testing.T) {
	for deny in ([2]bool{false, true}) {
		for details in ([2]bool{true, false}) {
			b: Bench
			if !bench_open(t, &b, "digest") { return }
			defer bench_close(&b)
			right: [10]u8
			for &v, i in right { v = part_byte(0, i) }
			good, bad := sigv4.digest_hex(sigv4.sha256(right[:])), sigv4.digest_hex(sigv4.sha256(right[:9]))
			opts := by_parts()
			opts.expected_sha256 = string(bad[:])
			b.fault.deny_cleanup = deny
			f: Failure
			defer failure_destroy(&f)
			_, e := go(&b, opts, &f if details else nil)
			testing.expect(t, e == .Invalid_Response && file_is_old(&b))
			if details { testing.expectf(t, f.digest_mismatch && !f.resumable && f.cleanup_failed == deny, "%v", f) }
			testing.expect_value(t, dir_count(b.dir), 3 if deny else 1)
			b.fault = {}
			opts.expected_sha256 = string(good[:])
			r, again := go(&b, opts, nil)
			testing.expect(t, again == .None && r.verified && r.reused == 0 && b.server.gets == 3 && file_is(&b, 0, 0, 10))
			testing.expect_value(t, dir_count(b.dir), 1)
		}
	}
}

@(test)
test_resume_leftover_table :: proc(t: ^testing.T) {
	b: Bench
	if !bench_open(t, &b, "leftover") { return }
	defer bench_close(&b)
	b.fault.deny_cleanup = true
	r, e := go(&b, by_parts(), nil)
	testing.expect(t, e == .None && r.leftover && file_is(&b, 0, 0, 10) && dir_count(b.dir) == 2 && os.exists(b.table))
	b.fault = {}
	r, e = go(&b, by_parts(), nil)
	testing.expect(t, e == .None && !r.leftover && r.reused == 0 && b.server.gets == 3 && dir_count(b.dir) == 1)
}

// Second is a call for the same destination that is made while the first one runs.
@(private = "file")
Second :: struct {
	client:  Client,
	server:  Part_Server,
	dest:    string,
	at, n:   int, // the hook that makes the call, counted from one
	made:    bool,
	result:  Parallel_Result,
	err:     Error,
	discard: Error,
}

@(private = "file")
second_open :: proc(t: ^testing.T, s: ^Second, b: ^Bench) -> bool {
	s.server, s.dest = part_server(), b.dest
	s.server.version = 1 // its bytes differ
	hooks := Hooks{user = &s.server, transport = part_transport, sleep = part_sleep}
	return testing.expect_value(t, client_init(&s.client, test_config(), hooks, mem.mutex_allocator(&b.locked)), Error.None)
}

@(private = "file")
second_call :: proc(s: ^Second) {
	s.n += 1
	if s.made || s.n != s.at { return }
	s.made = true
	s.result, s.err = download_parallel_limits(&s.client, "example-bucket", "book", s.dest, by_parts(), 1, nil)
	object_meta_destroy(&s.result.meta, s.client.allocator)
	s.discard = download_discard(s.dest, s.client.allocator)
}

@(test)
test_resume_files_of_a_running_call :: proc(t: ^testing.T) {
	for moment in ([2]string{"open", "closed"}) {
		b: Bench
		if !bench_open(t, &b, moment) { return }
		defer bench_close(&b)
		if !leave_parts(t, &b) { return }
		s := Second{at = 1}
		if !second_open(t, &s, &b) { return }
		defer client_destroy(&s.client)
		opts := by_parts()
		b.fault.user = &s
		if moment == "open" {
			b.fault.on_stage = proc(user: rawptr, _: ^Stage) { second_call((^Second)(user)) }
		} else {
			// The second sync is the first one of a directory: the data file is closed and not yet renamed.
			opts.durable, s.at = true, 2
			b.fault.sync = proc(user: rawptr, fd: c.int) -> c.int {
				second_call((^Second)(user))
				return disk.sync_full(fd)
			}
		}
		r, e := go(&b, opts, nil)
		testing.expect(t, s.made && s.err == .None && s.result.reused == 0 && !s.result.leftover, "the second call has a private stage")
		testing.expect_value(t, s.server.gets, 3)
		testing.expect_value(t, s.discard, Error.Cleanup_Failed)
		testing.expectf(t, e == .None && r.reused == 8 && file_is(&b, 0, 0, 10), "%s: the first call: %v %v", moment, e, r)
		testing.expect(t, dir_count(b.dir) == 1 && open_files(b.dir) == 0)
	}
}

// A call that waited at the name while the holder ended must not take the file that has gone.
@(test)
test_resume_table_that_has_gone :: proc(t: ^testing.T) {
	b: Bench
	if !bench_open(t, &b, "gone") { return }
	defer bench_close(&b)
	first, s1, e1 := resume_open(b.dest, 10, context.allocator, false, nil)
	if !testing.expect(t, e1 == .None && first.active) { return }
	second, _, e2 := resume_open(b.dest, 10, context.allocator, false, nil)
	testing.expect(t, e2 == .None && !second.active)
	kept, clean := resume_end(&first, &s1, false)
	testing.expect(t, kept && clean)
	third, s3, e3 := resume_open(b.dest, 6, context.allocator, false, nil)
	if !testing.expect(t, e3 == .None && third.active) { return }
	testing.expect(t, os.remove(b.table) == nil)
	testing.expect(t, !resume_ours(&third, &s3), "a table that was removed by hand")
	kept, clean = resume_end(&third, &s3, false)
	testing.expect(t, !kept && clean)
	testing.expect_value(t, open_files(b.dir), 0)
}

// A holder ends after another call has opened the table and before that call locks it.
@(test)
test_resume_table_that_goes_before_the_lock :: proc(t: ^testing.T) {
	Holder :: struct {
		files:    Resume,
		stage:    Stage,
		mismatch: bool,
		n:        int,
	}
	for mismatch in ([2]bool{false, true}) {
		b: Bench
		if !bench_open(t, &b, "before-lock") { return }
		defer bench_close(&b)
		h := Holder{mismatch = mismatch}
		e: Error
		h.files, h.stage, e = resume_open(b.dest, 10, context.allocator, false, nil)
		if !testing.expect(t, e == .None && h.files.active) { return }
		fault := Stage_Fault{user = &h, on_lock = proc(user: rawptr) {
			h := (^Holder)(user) // lifetime: the test owns it until resume_open returns
			h.n += 1
			if h.n > 1 { return }
			if !h.mismatch { stage_promote(&h.stage) }
			resume_end(&h.files, &h.stage, h.mismatch)
		}}
		next, stage, ne := resume_open(b.dest, 10, context.allocator, false, &fault)
		if !testing.expect(t, ne == .None && next.active) { return }
		testing.expect_value(t, h.n, 2)
		testing.expect(t, resume_ours(&next, &stage), "the next call holds a table that has no name")
		length, _ := stage_length(&stage)
		testing.expect_value(t, length, u64(10))
		kept, clean := resume_end(&next, &stage, false)
		testing.expect(t, kept && clean && dir_count(b.dir) == 3 && open_files(b.dir) == 0)
	}
}

@(test)
test_resume_foreign_files :: proc(t: ^testing.T) {
	Shape :: enum {Symlink, Dangling, Directory, Fifo, Linked, Writable, Readable}
	for on_table in ([2]bool{false, true}) {
		for shape in Shape {
			b: Bench
			if !bench_open(t, &b, fmt.tprintf("foreign-%v-%v", shape, on_table)) { return }
			defer bench_close(&b)
			path := b.table if on_table else b.data
			other := strings.concatenate({b.dir, "/mine"}, context.temp_allocator)
			testing.expect(t, os.write_entire_file(other, "mine") == nil)
			p, o := cstring_of(path), cstring_of(other)
			switch shape {
			case .Symlink: testing.expect(t, posix.symlink(o, p) == .OK)
			case .Dangling: testing.expect(t, posix.symlink("nowhere", p) == .OK)
			case .Directory: testing.expect(t, os.make_directory(path) == nil)
			case .Fifo: testing.expect(t, posix.mkfifo(p, {.IRUSR, .IWUSR}) == .OK)
			case .Linked: testing.expect(t, posix.link(o, p) == .OK && posix.chmod(p, {.IRUSR, .IWUSR}) == .OK)
			case .Writable, .Readable:
				testing.expect(t, os.write_entire_file(path, "mine") == nil)
				mode := posix.mode_t{.IRUSR, .IWUSR, .IRGRP, .IROTH}
				if shape == .Writable { mode += {.IWGRP, .IWOTH} }
				testing.expect(t, posix.chmod(p, mode) == .OK)
			}
			before: posix.stat_t
			testing.expect(t, posix.lstat(p, &before) == .OK)
			count := dir_count(b.dir)
			r, e := go(&b, by_parts(), nil)
			testing.expectf(t, e == .None && r.reused == 0 && !r.leftover && file_is(&b, 0, 0, 10), "%v %v: %v", shape, on_table, e)
			b.server.refuse_at = 8
			f: Failure
			defer failure_destroy(&f)
			_, e = go(&b, by_parts(), &f)
			testing.expectf(t, e == .Tls_Validation && !f.resumable && !f.cleanup_failed, "%v %v: %v", shape, on_table, f)
			testing.expectf(t, dir_count(b.dir) == count, "%v %v: a file of the call is left", shape, on_table)
			testing.expect_value(t, download_discard(b.dest), Error.Cleanup_Failed)
			after: posix.stat_t
			testing.expectf(t, posix.lstat(p, &after) == .OK && after.st_ino == before.st_ino && after.st_mode == before.st_mode &&
				after.st_size == before.st_size && after.st_mtim == before.st_mtim, "%v %v: the foreign file changed", shape, on_table)
			mine, _ := os.read_entire_file(other, context.temp_allocator)
			testing.expect_value(t, string(mine), "mine")
			testing.expectf(t, dir_count(b.dir) == count && open_files(b.dir) == 0, "%v %v: files", shape, on_table)
		}
	}
}

@(test)
test_resume_files_replaced_during_the_call :: proc(t: ^testing.T) {
	Swap :: struct {
		path: string,
		gone: bool,
	}
	for item in 0 ..< 4 {
		b: Bench
		if !bench_open(t, &b, "replaced") { return }
		defer bench_close(&b)
		swap := Swap{path = b.data if item < 2 else b.table, gone = item % 2 == 1}
		b.fault = {user = &swap, on_stage = proc(user: rawptr, _: ^Stage) {
			s := (^Swap)(user) // lifetime: the test owns it until the call returns
			os.remove(s.path)
			if !s.gone { put(s.path, transmute([]u8)string("mine")) }
		}}
		f: Failure
		defer failure_destroy(&f)
		_, e := go(&b, by_parts(), &f)
		testing.expectf(t, e == .File_Io && !f.resumable && !f.published && !f.cleanup_failed && file_is_old(&b), "%d: %v", item, f)
		mine, _ := os.read_entire_file(swap.path, context.temp_allocator)
		testing.expect_value(t, string(mine), "" if swap.gone else "mine")
		testing.expect_value(t, open_files(b.dir), 0)
	}
}

@(test)
test_resume_damaged_files :: proc(t: ^testing.T) {
	Damage :: struct {
		name:   string,
		reused: u64,
		change: proc(b: ^Bench, data, table: []u8),
	}
	cases := [?]Damage {
		{"nothing", 8, proc(b: ^Bench, data, table: []u8) {}},
		{"table-short", 4, proc(b: ^Bench, data, table: []u8) { put(b.table, table[:40]) }},
		{"table-empty", 0, proc(b: ^Bench, data, table: []u8) { put(b.table, transmute([]u8)string("")) }},
		{"table-long", 8, proc(b: ^Bench, data, table: []u8) {
			long: [500]u8 = 7
			copy(long[:], table)
			put(b.table, long[:])
		}},
		{"table-other", 0, proc(b: ^Bench, data, table: []u8) {
			for &v in table { v ~= 1 }
			put(b.table, table)
		}},
		{"table-swapped", 0, proc(b: ^Bench, data, table: []u8) {
			swapped: [64]u8
			copy(swapped[:32], table[32:64])
			copy(swapped[32:], table[:32])
			put(b.table, swapped[:])
		}},
		{"table-gone", 0, proc(b: ^Bench, data, table: []u8) { os.remove(b.table) }},
		{"data-short", 4, proc(b: ^Bench, data, table: []u8) { put(b.data, data[:6]) }},
		{"data-long", 8, proc(b: ^Bench, data, table: []u8) {
			long: [500]u8 = 7
			copy(long[:], data)
			put(b.data, long[:])
		}},
		{"data-byte", 4, proc(b: ^Bench, data, table: []u8) {
			data[3] ~= 1
			put(b.data, data)
		}},
		{"data-gone", 0, proc(b: ^Bench, data, table: []u8) { os.remove(b.data) }},
	}
	for item in cases {
		b: Bench
		if !bench_open(t, &b, fmt.tprintf("damaged-%s", item.name)) { return }
		defer bench_close(&b)
		if !leave_parts(t, &b) { return }
		data, de := os.read_entire_file(b.data, context.temp_allocator)
		table, te := os.read_entire_file(b.table, context.temp_allocator)
		if !testing.expect(t, de == nil && te == nil && len(data) == 10 && len(table) == 64) { return }
		item.change(&b, data, table)
		r, e := go(&b, by_parts(), nil)
		testing.expectf(t, e == .None && r.reused == item.reused && file_is(&b, 0, 0, 10), "%s: %v %v", item.name, e, r)
		testing.expectf(t, b.server.gets == 3 - int(item.reused / 4) && dir_count(b.dir) == 1, "%s: %d GETs", item.name, b.server.gets)
	}
}

// What was fetched for another object, range or part size is not used.
@(test)
test_resume_other_downloads :: proc(t: ^testing.T) {
	for item in 0 ..< 4 {
		b: Bench
		if !bench_open(t, &b, "other") { return }
		defer bench_close(&b)
		if !leave_parts(t, &b) { return }
		opts := by_parts()
		first, version, gets := 0, 0, 3
		switch item {
		case 0: b.server.version, version = 1, 1
		case 1: opts.range, first = Range_Spec{kind = .Open, first = 1}, 1
		case 2: opts.part_size, gets = 5, 2
		case 3: b.server.size = 7; opts.range, gets = Range_Spec{kind = .Closed, last = 7}, 2 // the bytes agree
		}
		r, e := go(&b, opts, nil)
		size := min(b.server.size, 8 if item == 3 else 10) - first
		testing.expectf(t, e == .None && r.reused == 0 && b.server.gets == gets && file_is(&b, version, first, size), "%d: %v %v", item, e, r)
	}
}

@(test)
test_resume_entry_that_cannot_be_written :: proc(t: ^testing.T) {
	b: Bench
	if !bench_open(t, &b, "entry") { return }
	defer bench_close(&b)
	b.fault = {user = &b, on_table = proc(user: rawptr, fd: c.int) {
		b := (^Bench)(user) // lifetime: the test owns it until the call returns
		only_read := sys_open(cstring_of(b.table), O_RDONLY | O_CLOEXEC)
		posix.dup2(posix.FD(only_read), posix.FD(fd))
		sys_close(only_read)
	}}
	b.server.refuse_at = 8
	_, e := go(&b, by_parts(), nil)
	testing.expect(t, e == .Tls_Validation && file_is_old(&b))
	testing.expect_value(t, parts_on_disk(&b, 0), [3]bool{})
	b.server.refuse_at = -1
	r, again := go(&b, by_parts(), nil)
	testing.expect(t, again == .None && r.reused == 0 && file_is(&b, 0, 0, 10) && dir_count(b.dir) == 1)
}

@(test)
test_resume_empty_object :: proc(t: ^testing.T) {
	b: Bench
	if !bench_open(t, &b, "empty", 0) { return }
	defer bench_close(&b)
	r, e := go(&b, by_parts(), nil)
	testing.expect(t, e == .None && r.parts == 0 && b.server.gets == 1 && file_is(&b, 0, 0, 0))
	testing.expect_value(t, dir_count(b.dir), 1)
	b.server.size = 3 // not empty: one part, whatever parallel_above says
	r, e = go(&b, by_parts(), nil)
	testing.expect(t, e == .None && r.parts == 1 && b.server.gets == 1 && file_is(&b, 0, 0, 3) && dir_count(b.dir) == 1)
}

@(test)
test_download_discard :: proc(t: ^testing.T) {
	b: Bench
	if !bench_open(t, &b, "discard") { return }
	defer bench_close(&b)
	testing.expect_value(t, download_discard(b.dest), Error.None)
	testing.expect_value(t, dir_count(b.dir), 1)
	missing := strings.concatenate({b.dir, "/no/such/book"}, context.temp_allocator)
	testing.expect_value(t, download_discard(missing), Error.None)
	testing.expect_value(t, dir_count(b.dir), 1)
	for bad in ([4]string{"", "a/", "..", "a\x00b"}) { testing.expect_value(t, download_discard(bad), Error.Invalid_Input) }
	for gone in ([3]string{"", b.table, b.data}) {
		if !leave_parts(t, &b) { return }
		if gone != "" { os.remove(gone) }
		testing.expect_value(t, download_discard(b.dest), Error.None)
		testing.expect(t, dir_count(b.dir) == 1 && file_is_old(&b) && open_files(b.dir) == 0)
	}
	if !leave_parts(t, &b) { return }
	dir := cstring_of(b.dir)
	testing.expect(t, posix.chmod(dir, {.IRUSR, .IXUSR}) == .OK)
	testing.expect_value(t, download_discard(b.dest), Error.Cleanup_Failed)
	testing.expect(t, posix.chmod(dir, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	testing.expect_value(t, dir_count(b.dir), 3)
	r, e := go(&b, by_parts(), nil)
	testing.expect(t, e == .None && r.reused == 0, "parts that could not be removed are not used")
}

@(test)
test_resume_allocation_sweep :: proc(t: ^testing.T) {
	b: Bench
	if !bench_open(t, &b, "allocations") { return }
	defer bench_close(&b)
	failed, done := 0, false
	for k in 1 ..= 2000 {
		testing.expect(t, os.write_entire_file(b.dest, "old") == nil)
		download_discard(b.dest)
		if !leave_parts(t, &b) { return }
		// One worker: the calling thread and the worker never allocate at the same time.
		inner := b.client.allocator
		fault := Fault{inner = inner, fail_at = k}
		b.client.allocator = fault_allocator(&fault)
		f: Failure
		r, e := go(&b, by_parts(), &f if k % 2 == 0 else nil)
		failure_destroy(&f)
		b.client.allocator = inner
		testing.expectf(t, open_files(b.dir) == 0, "allocation %d: a descriptor is open", k)
		if e == .None {
			testing.expectf(t, r.reused == 8 && file_is(&b, 0, 0, 10) && dir_count(b.dir) == 1, "allocation %d: %v", k, r)
			if fault.count < k {
				done = true
				break
			}
			continue
		}
		failed += 1
		testing.expectf(t, e == .Allocation && file_is_old(&b) && dir_count(b.dir) == 3, "allocation %d: %v", k, e)
	}
	testing.expectf(t, done && failed > 10, "%d allocations failed", failed)
	for k in 1 ..= 5 {
		testing.expect(t, os.write_entire_file(b.dest, "old") == nil)
		if !leave_parts(t, &b) { return }
		fault := Fault{inner = context.allocator, fail_at = k}
		e := download_discard(b.dest, fault_allocator(&fault))
		testing.expectf(t, e == (.Allocation if k <= 4 else .None) && dir_count(b.dir) == (3 if k <= 4 else 1), "allocation %d: %v", k, e)
		testing.expect_value(t, open_files(b.dir), 0)
	}
}
