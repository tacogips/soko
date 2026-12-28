#+test
package s3

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "../../vendor/odin-http-client/odin/http"
import "../sigv4"

@(private = "file")
Write_Case :: struct {
	name:     string,
	delete_:  bool,
	create:   bool,
	retries:  int,
	steps:    []Step,
	want:     Error,
	attempts: int,
	effect:   Write_Effect,
}

@(private = "file")
error_body :: proc($code: string) -> string {
	return "<Error><Code>" + code + "</Code></Error>"
}

@(private = "file")
lost :: proc(e: http.Error, phase: http.Phase, status := 0) -> Step {
	return Step{fail = e, phase = phase, status = status}
}

@(private = "file")
expect_failure :: proc(t: ^testing.T, name: string, f: Failure, want: Error, attempts: int, effect: Write_Effect) {
	testing.expectf(t, f.err == want, "%s: error %v, want %v", name, f.err, want)
	testing.expectf(t, f.attempts == attempts, "%s: %d attempts, want %d", name, f.attempts, attempts)
	testing.expectf(t, f.effect == effect, "%s: effect %v, want %v", name, f.effect, effect)
}

@(test)
test_write_effect_table :: proc(t: ^testing.T) {
	big := strings.repeat("x", int(ERROR_BODY_CAP) + 1, context.temp_allocator)
	reply_lost := lost(.Truncated, .Head)
	cases := []Write_Case {
		{"create lost then 412", false, true, 2, {reply_lost, ok_step(412)}, .Precondition_Failed, 2, .Unknown},
		{"create 412", false, true, 2, {ok_step(412)}, .Precondition_Failed, 1, .None},
		{"create refused connection then 412", false, true, 2, {lost(.Connect, .Dial), ok_step(412)}, .Precondition_Failed, 2, .None},
		{"create cut 200 then 412", false, true, 2, {lost(.Truncated, .Body, 200), ok_step(412)}, .Precondition_Failed, 2, .Committed},
		{"delete lost then 404", true, false, 2, {reply_lost, ok_step(404)}, .Not_Found_Object, 2, .Unknown},
		{"delete 404", true, false, 2, {ok_step(404)}, .Not_Found_Object, 1, .None},
		{"delete lost", true, false, 0, {reply_lost}, .Unavailable, 1, .Unknown},
		{"send timeout", false, false, 0, {lost(.Timeout, .Send)}, .Unavailable, 1, .Unknown},
		{"head socket error", false, false, 0, {lost(.Socket_Io, .Head)}, .Unavailable, 1, .Unknown},
		{"dial timeout", false, false, 0, {lost(.Timeout, .Dial)}, .Unavailable, 1, .None},
		{"tls refused", false, false, 0, {lost(.Tls_Validation, .Handshake)}, .Tls_Validation, 1, .None},
		{"503", false, false, 0, {ok_step(503)}, .Unavailable, 1, .Unknown},
		{"500 InternalError", false, false, 0, {ok_step(500, nil, error_body("InternalError"))}, .Unavailable, 1, .Unknown},
		{"400 RequestTimeout", false, false, 0, {ok_step(400, nil, error_body("RequestTimeout"))}, .Http_Error, 1, .Unknown},
		{"408", false, false, 0, {ok_step(408)}, .Unavailable, 1, .Unknown},
		{"429", false, false, 0, {ok_step(429)}, .Unavailable, 1, .Unknown},
		{"301", false, false, 0, {ok_step(301)}, .Redirect_Refused, 1, .None},
		{"400", false, false, 0, {ok_step(400)}, .Http_Error, 1, .None},
		{"403", false, false, 0, {ok_step(403)}, .Access_Denied, 1, .None},
		{"409", false, false, 0, {ok_step(409)}, .Http_Error, 1, .None},
		{"412", false, false, 0, {ok_step(412)}, .Precondition_Failed, 1, .None},
		{"403 cut", false, false, 0, {lost(.Truncated, .Body, 403)}, .Unavailable, 1, .Unknown},
		{"200 with too large a body", false, false, 0, {ok_step(200, nil, big)}, .Limit, 1, .Committed},
		{"no phase from a custom transport", false, false, 0, {lost(.Timeout, .Validate)}, .Unavailable, 1, .Unknown},
		{"local validation", false, false, 0, {lost(.Limit, .Validate)}, .Limit, 1, .None},
		{"503 stays unknown after a refused connection", false, false, 1, {ok_step(503), lost(.Connect, .Dial)}, .Unavailable, 2, .Unknown},
	}
	for cs in cases {
		cfg := test_config()
		cfg.retries = cs.retries
		s := Script{steps = cs.steps}
		c := new_client(t, &s, cfg)
		f: Failure
		e: Error
		if cs.delete_ {
			e = delete_object(&c, "example-bucket", "k", &f)
		} else {
			cond := Put_Conditions{if_none_match = "*"} if cs.create else Put_Conditions{}
			_, e = put_object_bytes(&c, "example-bucket", "k", []u8{1, 2}, "", &f, cond)
		}
		testing.expectf(t, e == cs.want, "%s: returned %v, want %v", cs.name, e, cs.want)
		expect_failure(t, cs.name, f, cs.want, cs.attempts, cs.effect)
		testing.expectf(t, len(s.captured) == cs.attempts, "%s: %d requests", cs.name, len(s.captured))
		failure_destroy(&f)
		client_destroy(&c)
	}
}

@(test)
test_reading_has_no_effect :: proc(t: ^testing.T) {
	cfg := test_config()
	cfg.retries = 1
	s := Script{steps = []Step{lost(.Truncated, .Head), ok_step(503), lost(.Truncated, .Head)}}
	c := new_client(t, &s, cfg)
	defer client_destroy(&c)
	f: Failure
	defer failure_destroy(&f)

	f.effect = .Committed
	_, he := head_object(&c, "example-bucket", "k", nil, &f)
	testing.expect_value(t, he, Error.Unavailable)
	expect_failure(t, "head", f, .Unavailable, 2, .None)
	f.effect = .Committed
	_, ge := get_object_bytes(&c, "example-bucket", "k", {}, &f)
	testing.expect_value(t, ge, Error.Unavailable)
	expect_failure(t, "get", f, .Unavailable, 2, .None)
	f.effect = .Committed
	_, le := list_all(&c, "example-bucket", {}, &f)
	testing.expect_value(t, le, Error.Unavailable)
	expect_failure(t, "list", f, .Unavailable, 2, .None)
	f.effect = .Committed
	testing.expect_value(t, head_bucket(&c, "example-bucket", &f), Error.Unavailable)
	expect_failure(t, "head bucket", f, .Unavailable, 2, .None)
}

@(test)
test_unsent_write_has_no_effect :: proc(t: ^testing.T) {
	cfg := test_config()
	cfg.max_upload_bytes = 2
	s := Script{steps = []Step{ok_step(200)}}
	c := new_client(t, &s, cfg)
	defer client_destroy(&c)
	cfg.capabilities = Capabilities{.Read}
	reader := new_client(t, &s, cfg)
	defer client_destroy(&reader)
	f: Failure
	defer failure_destroy(&f)

	f.effect = .Committed
	put_object_bytes(&reader, "example-bucket", "k", {1}, "", &f)
	expect_failure(t, "denied put", f, .Policy_Denied, 0, .None)
	f.effect = .Committed
	delete_object(&reader, "example-bucket", "k", &f)
	expect_failure(t, "denied delete", f, .Policy_Denied, 0, .None)
	f.effect = .Committed
	put_object_bytes(&c, "example-bucket", "", {1}, "", &f)
	expect_failure(t, "bad key", f, .Invalid_Key, 0, .None)
	f.effect = .Committed
	put_object_bytes(&c, "example-bucket", "k", {1}, "", &f, {if_match = "bad"})
	expect_failure(t, "bad condition", f, .Invalid_Header, 0, .None)
	f.effect = .Committed
	put_object_bytes(&c, "example-bucket", "k", {1, 2, 3}, "", &f)
	expect_failure(t, "over the limit", f, .Limit, 0, .None)
	testing.expect_value(t, len(s.captured), 0)
}

// Success leaves the failure alone, and the call forms without the new fields keep compiling.
@(test)
test_success_leaves_failure_untouched :: proc(t: ^testing.T) {
	s := Script{steps = []Step{ok_step(200)}}
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)
	f := Failure{status = 77, effect = .Unknown}
	data := []u8{1}
	_, e := put_object_bytes(&c, "example-bucket", "k", data, "text/plain", &f)
	testing.expect_value(t, e, Error.None)
	_, e = put_object_bytes(&c, "example-bucket", "k", data, "text/plain", &f, {if_none_match = "*"})
	testing.expect_value(t, e, Error.None)
	_, e = put_object_bytes(&c, "example-bucket", "k", data, "text/plain", &f, {if_match = "\"a\""})
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, delete_object(&c, "example-bucket", "k", &f), Error.None)
	testing.expect(t, f.status == 77 && f.effect == .Unknown)
}

@(private = "file")
clock_until_first_reply :: proc(user: rawptr) -> (i64, bool) {
	s := (^Script)(user)
	return 1767225600, s.next == 0
}

// Late_Fault refuses allocations of one size (any size when zero) once the first exchange began.
@(private = "file")
Late_Fault :: struct {
	script: ^Script,
	size:   int,
	inner:  mem.Allocator,
}

@(private = "file")
late_fault_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	f := (^Late_Fault)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.script.next > 0 && (f.size == 0 || f.size == size) { return nil, .Out_Of_Memory }
	}
	return f.inner.procedure(f.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
test_effect_survives_local_failures :: proc(t: ^testing.T) {
	{ // the clock fails before the second attempt
		s := Script{steps = []Step{lost(.Truncated, .Head), ok_step(200)}}
		c := new_client(t, &s, test_config())
		defer client_destroy(&c)
		c.hooks.clock = clock_until_first_reply
		f: Failure
		defer failure_destroy(&f)
		put_object_bytes(&c, "example-bucket", "k", {1}, "", &f)
		expect_failure(t, "clock", f, .Clock, 2, .Unknown)
		testing.expect_value(t, len(s.captured), 1)
	}
	{ // the second attempt cannot be signed
		s := Script{steps = []Step{lost(.Truncated, .Head), ok_step(200)}}
		c := new_client(t, &s, test_config())
		defer client_destroy(&c)
		late := Late_Fault{script = &s, inner = c.allocator}
		c.allocator = mem.Allocator{late_fault_proc, &late}
		f: Failure
		defer failure_destroy(&f)
		put_object_bytes(&c, "example-bucket", "k", {1}, "", &f)
		expect_failure(t, "allocation", f, .Allocation, 2, .Unknown)
		testing.expect_value(t, len(s.captured), 1)
	}
	dir := fresh_dir("effect-tag")
	src := strings.concatenate({dir, "/src"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(src, []u8{1}) == nil)
	for from_file in ([]bool{false, true}) { // the write was accepted, but its tag cannot be copied
		tag := "a-tag-of-37-bytes-and-no-other-buffer"
		s := Script{steps = []Step{ok_step(200, []http.Field{{"ETag", "\"a-tag-of-37-bytes-and-no-other-buffer\""}})}}
		c := new_client(t, &s, test_config())
		defer client_destroy(&c)
		late := Late_Fault{script = &s, size = len(tag), inner = c.allocator}
		c.allocator = mem.Allocator{late_fault_proc, &late}
		f: Failure
		defer failure_destroy(&f)
		if from_file {
			put_object_file(&c, "example-bucket", "k", src, "", &f)
		} else {
			put_object_bytes(&c, "example-bucket", "k", {1}, "", &f)
		}
		expect_failure(t, "tag copy", f, .Allocation, 1, .Committed)
		testing.expect_value(t, f.status, 200)
	}
}

// ---------------------------------------------------------------- source changes

SOURCE_SIZE :: SCRATCH_BYTES * 2 + 17

@(private = "file")
OLD_TIME := time.unix(1_600_000_000, 0)

@(private = "file")
Change :: enum {
	None,
	Append,
	Truncate,
	Rewrite,
	Replace,
}

@(private = "file")
Source_Hook :: struct {
	path:   string,
	at:     Snapshot_Step,
	change: Change,
	undo:   bool, // before the last fstat, restore the size and the modification time
	done:   bool,
	failed: bool,
}

@(private = "file")
change_source :: proc(h: ^Source_Hook) -> bool {
	switch h.change {
	case .None:
	case .Append:
		f, e := os.open(h.path, {.Write, .Append})
		if e != nil { return false }
		defer os.close(f)
		n, we := os.write(f, []u8{0xee})
		return we == nil && n == 1
	case .Truncate:
		f, e := os.open(h.path, {.Write})
		if e != nil { return false }
		defer os.close(f)
		return os.truncate(f, SCRATCH_BYTES + 5) == nil
	case .Rewrite:
		f, e := os.open(h.path, {.Write})
		if e != nil { return false }
		defer os.close(f)
		n, we := os.write_at(f, []u8{0xee}, 3)
		return we == nil && n == 1
	case .Replace:
		other := strings.concatenate({h.path, ".new"}, context.temp_allocator)
		if os.write_entire_file(other, transmute([]u8)string("other")) != nil { return false }
		return os.rename(other, h.path) == nil
	}
	return true
}

@(private = "file")
source_step :: proc(user: rawptr, step: Snapshot_Step, copied: u64) {
	h := (^Source_Hook)(user)
	if h.undo && h.done && step == .Stat {
		f, e := os.open(h.path, {.Write})
		h.failed ||= e != nil || os.truncate(f, SOURCE_SIZE) != nil
		if e == nil { os.close(f) }
		h.failed ||= os.change_times(h.path, OLD_TIME, OLD_TIME) != nil
	}
	if step != h.at || h.done { return }
	h.done = true
	h.failed = !change_source(h)
}

// make_source writes a file with an old modification time, so a later write always shows.
@(private = "file")
make_source :: proc(t: ^testing.T, dir: string, size: int, marker: string) -> (path: string, data: []u8) {
	path = strings.concatenate({dir, "/src.bin"}, context.temp_allocator)
	data = make([]u8, size, context.temp_allocator)
	for i in 0 ..< len(data) { data[i] = u8(i * 7 + 3) }
	copy(data, marker)
	testing.expect(t, os.write_entire_file(path, data) == nil)
	testing.expect(t, os.change_times(path, OLD_TIME, OLD_TIME) == nil)
	return
}

// marked_descriptors counts open regular files that start with the marker: the source and
// any snapshot of it, whatever other tests of this process have open.
@(private = "file")
marked_descriptors :: proc(marker: string) -> (n: int) {
	for fd in i32(0) ..< 1024 {
		st: Stat
		if sys_fstat(fd, &st) != 0 || st.mode & S_IFMT != S_IFREG { continue }
		buf: [32]u8
		got := sys_pread(fd, &buf, uint(len(marker)), 0)
		if got == len(marker) && string(buf[:got]) == marker { n += 1 }
	}
	return
}

@(test)
test_put_file_source_changes :: proc(t: ^testing.T) {
	Case :: struct {
		name:    string,
		at:      Snapshot_Step,
		change:  Change,
		fail:    Snapshot_Step,
		tight:   bool, // the size equals the upload limit
		undo:    bool, // only the probe can see the change
		err:     Error,
		changed: bool,
	}
	cases := []Case {
		{"appended during the copy", .Block, .Append, .None, false, false, .File_Io, true},
		{"appended before the probe", .Probe, .Append, .None, false, false, .File_Io, true},
		{"appended after the probe", .Stat, .Append, .None, false, false, .File_Io, true},
		{"appended and restored", .Probe, .Append, .None, false, true, .File_Io, true},
		{"grew past the limit", .Probe, .Append, .None, true, false, .File_Io, true},
		{"truncated", .Block, .Truncate, .None, false, false, .File_Io, true},
		{"rewritten in place", .Block, .Rewrite, .None, false, false, .File_Io, true},
		{"path replaced", .Block, .Replace, .None, false, false, .None, false},
		{"probe fails", .None, .None, .Probe, false, false, .File_Io, false},
		{"fstat fails", .None, .None, .Stat, false, false, .File_Io, false},
		{"unchanged at the limit", .None, .None, .None, true, false, .None, false},
	}
	marker := "source-change-marker"
	for cs in cases {
		dir := fresh_dir("source-change")
		scratch := fresh_dir("source-change-scratch")
		path, data := make_source(t, dir, SOURCE_SIZE, marker)
		cfg := test_config()
		cfg.scratch_dir = scratch
		if cs.tight { cfg.max_upload_bytes = SOURCE_SIZE }
		s := Script{steps = []Step{ok_step(200)}}
		c := new_client(t, &s, cfg)
		defer client_destroy(&c)
		hook := Source_Hook{path = path, at = cs.at, change = cs.change, undo = cs.undo}
		fault := Snapshot_Fault{on_step = source_step, user = &hook, fail = cs.fail}
		c.snapshot_fault = &fault
		f := Failure{effect = .Committed}
		defer failure_destroy(&f)
		p, e := put_object_file(&c, "example-bucket", "k", path, "", &f)
		testing.expectf(t, e == cs.err, "%s: got %v, want %v", cs.name, e, cs.err)
		testing.expectf(t, hook.done == (cs.change != .None) && !hook.failed, "%s: the change did not happen", cs.name)
		if cs.err == .None {
			want := sigv4.digest_hex(sigv4.sha256(data))
			testing.expectf(t, len(s.captured) == 1 && string(s.captured[0].body) == string(data), "%s: wrong bytes sent", cs.name)
			testing.expectf(t, p.size == SOURCE_SIZE && p.sha256 == want, "%s: wrong size or digest", cs.name)
		} else {
			expect_failure(t, cs.name, f, .File_Io, 0, .None)
			testing.expectf(t, f.source_changed == cs.changed, "%s: source_changed %v", cs.name, f.source_changed)
			testing.expectf(t, len(s.captured) == 0, "%s: a request was sent", cs.name)
		}
		testing.expectf(t, dir_count(scratch) == 0, "%s: scratch file left", cs.name)
		testing.expectf(t, marked_descriptors(marker) == 0, "%s: open descriptor left", cs.name)
	}
}

@(private = "file")
rewrite_after_first :: proc(s: ^Script, n: int) {
	if n != 0 { return }
	path := strings.concatenate({s.dir, "/src.bin"}, context.temp_allocator)
	_ = os.write_entire_file(path, transmute([]u8)string("changed between the attempts"))
}

@(test)
test_put_file_retry_sends_the_snapshot :: proc(t: ^testing.T) {
	dir := fresh_dir("source-retry")
	path, data := make_source(t, dir, SOURCE_SIZE, "")
	cfg := test_config()
	cfg.scratch_dir = dir
	s := Script{steps = []Step{ok_step(503), ok_step(200)}, on_call = rewrite_after_first, dir = dir}
	c := new_client(t, &s, cfg)
	defer client_destroy(&c)
	p, e := put_object_file(&c, "example-bucket", "k", path)
	testing.expect_value(t, e, Error.None)
	now, re := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, re == nil && string(now) == "changed between the attempts")
	want := sigv4.digest_hex(sigv4.sha256(data))
	testing.expect_value(t, len(s.captured), 2)
	for r in s.captured {
		testing.expect(t, string(r.body) == string(data))
		testing.expect_value(t, field_of(r.fields, "x-amz-content-sha256"), string(want[:]))
	}
	testing.expect(t, p.size == SOURCE_SIZE && p.sha256 == want)
}

@(private = "file")
empty_unlinked_descriptors :: proc() -> (n: int) {
	for fd in i32(0) ..< 1024 {
		st: Stat
		if sys_fstat(fd, &st) == 0 && st.mode & S_IFMT == S_IFREG && st.nlink == 0 && st.size == 0 { n += 1 }
	}
	return
}

@(test)
test_snapshot_allocation_sweep :: proc(t: ^testing.T) {
	marker := "snapshot-sweep-marker"
	dir := fresh_dir("snapshot-sweep")
	scratch := fresh_dir("snapshot-sweep-scratch")
	path, _ := make_source(t, dir, 4099, marker)
	complete := 0
	last := 0
	for k in 1 ..= 12 {
		f := Fault{fail_at = k, inner = context.allocator}
		snap, e := snapshot_file(path, 1 << 20, scratch, fault_allocator(&f))
		if e == .None {
			complete += 1
			testing.expect_value(t, snap.length, u64(4099))
			snapshot_close(&snap)
		} else {
			last = k
			testing.expect_value(t, e, Error.Allocation)
			testing.expect(t, snap.fd == -1 && !snap.source_changed)
		}
		testing.expect_value(t, dir_count(scratch), 0)
		testing.expect_value(t, marked_descriptors(marker), 0)
	}
	testing.expect(t, complete > 0 && last > 0)
	// The last failing allocation comes when the snapshot exists but is empty, so the marker
	// cannot find it. Other tests hold few such files at a time, a leak would hold 64.
	for _ in 0 ..< 64 {
		f := Fault{fail_at = last, inner = context.allocator}
		_, e := snapshot_file(path, 1 << 20, scratch, fault_allocator(&f))
		testing.expect_value(t, e, Error.Allocation)
	}
	testing.expect(t, empty_unlinked_descriptors() < 64)
}
