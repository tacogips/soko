#+test
#+build darwin
package s3

import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import p "core:sys/posix"
import "core:testing"
import "../../vendor/odin-http-client/odin/http"
import "../publish/disk"

Durable_Probe :: struct {
	dest: string,
	calls, stages, fail_at: int,
	fail_visible, replace_fd: bool,
	swapped: bool,
	visible_at: int,
	inodes: [80]u64,
}

durable_probe_sync :: proc(user: rawptr, fd: c.int) -> c.int {
	probe := (^Durable_Probe)(user)
	st: Stat
	if sys_fstat(fd, &st) != 0 { return last_errno() }
	if probe.calls == len(probe.inodes) { return p.EIO }
	probe.inodes[probe.calls] = st.ino
	probe.calls += 1
	body, _ := os.read_entire_file(probe.dest, context.temp_allocator)
	if len(body) > 0 && string(body) != "old" { probe.visible_at = probe.calls }
	if probe.calls == probe.fail_at || (probe.fail_visible && probe.visible_at != 0) { return p.EIO }
	return disk.sync_full(fd)
}

durable_probe_stage :: proc(user: rawptr, stage: ^Stage) {
	probe := (^Durable_Probe)(user)
	probe.stages += 1
	if !probe.replace_fd { return }
	fd := sys_open(stage.path_c, O_RDONLY | O_CLOEXEC)
	if fd < 0 { return }
	defer sys_close(fd)
	probe.swapped = p.dup2(p.FD(fd), p.FD(stage.fd)) == p.FD(stage.fd)
}

durable_inode :: proc(path: string) -> u64 {
	cs, e := cstr(path, context.temp_allocator)
	if e != .None { return 0 }
	fd := sys_open(cs, O_RDONLY | O_CLOEXEC)
	if fd < 0 { return 0 }
	defer sys_close(fd)
	st: Stat
	if sys_fstat(fd, &st) != 0 { return 0 }
	return st.ino
}

@(test)
durable_download_reports_commit_point_and_preserves_retries :: proc(t: ^testing.T) {
	Case :: struct {
		name: string,
		durable, retry: bool,
		fail_at: int,
		fail_visible: bool,
		point: Stage_Fault_Point,
		deny_cleanup, replace_fd: bool,
		want: Error,
	}
	cases := [?]Case{
		{name = "plain", want = .None},
		{name = "new-parents", durable = true, want = .None},
		{name = "retry", durable = true, retry = true, want = .None},
		{name = "data", durable = true, fail_at = 1, want = .File_Io},
		{name = "ancestor", durable = true, fail_at = 2, want = .File_Io},
		{name = "close", durable = true, point = .Close, want = .File_Io},
		{name = "rename", durable = true, point = .Rename, want = .File_Io},
		{name = "parent", durable = true, fail_visible = true, want = .File_Io},
		{name = "cleanup", durable = true, point = .Rename, deny_cleanup = true, want = .File_Io},
		{name = "write", durable = true, replace_fd = true, want = .File_Io},
	}
	for tc in cases {
		dir := fresh_dir(fmt.tprintf("durable-%s", tc.name))
		defer os.remove_all(dir)
		parent := fmt.tprintf("%s/g/p", dir)
		dest := fmt.tprintf("%s/f", parent)
		if tc.name != "new-parents" {
			testing.expect(t, os.make_directory_all(parent) == nil)
			testing.expect(t, os.write_entire_file(dest, "old") == nil)
		}
		fields := []http.Field{{"Content-Length", "5"}, {"ETag", "\"v1\""}}
		steps := [3]Step{ok_step(200, fields), ok_step(200, fields, "hello"), {}}
		count := 2
		if tc.retry {
			steps[1] = ok_step(503, nil)
			steps[2] = ok_step(200, fields, "hello")
			count = 3
		}
		script := Script{steps = steps[:count]}
		cfg := test_config()
		cfg.retries = 2
		client := new_client(t, &script, cfg)
		defer client_destroy(&client)
		probe := Durable_Probe{dest = dest, fail_at = tc.fail_at, fail_visible = tc.fail_visible, replace_fd = tc.replace_fd}
		fault := Stage_Fault{point = tc.point, remaining = 1, deny_cleanup = tc.deny_cleanup,
			sync = durable_probe_sync, on_stage = durable_probe_stage, user = &probe}
		client.stage_fault = &fault
		failure: Failure
		defer failure_destroy(&failure)
		result, e := download_file(&client, "example-bucket", "key", dest, {durable = tc.durable}, &failure)
		defer download_result_destroy(&result, client.allocator)
		testing.expectf(t, e == tc.want, "%s: got %v, want %v", tc.name, e, tc.want)
		testing.expect_value(t, result.durable, tc.durable && tc.want == .None)
		testing.expect_value(t, failure.published, tc.fail_visible)
		testing.expect_value(t, failure.cleanup_failed, tc.deny_cleanup)
		testing.expect_value(t, script.next, count)
		testing.expect_value(t, probe.stages, count - 1)
		testing.expect_value(t, probe.swapped, tc.replace_fd)
		body, read_error := os.read_entire_file(dest, context.temp_allocator)
		testing.expect(t, read_error == nil)
		testing.expect_value(t, string(body), "hello" if tc.want == .None || tc.fail_visible else "old")
		testing.expect_value(t, dir_count(parent), 2 if tc.deny_cleanup else 1)

		if !tc.durable || tc.replace_fd { testing.expect_value(t, probe.calls, 0) }
		if tc.durable && (tc.want == .None || tc.fail_visible) {
			testing.expect_value(t, probe.inodes[0], durable_inode(dest))
			testing.expect_value(t, probe.inodes[1], durable_inode(fmt.tprintf("%s/g", dir)))
			testing.expect_value(t, probe.inodes[2], durable_inode(dir))
			if testing.expect(t, probe.calls > 3) {
				testing.expect_value(t, probe.inodes[probe.calls - 1], durable_inode(parent))
				testing.expect_value(t, probe.visible_at, probe.calls)
			}
		}
	}
}

@(test)
durable_stage_releases_partly_prepared_paths :: proc(t: ^testing.T) {
	dir := fresh_dir("durable-stage-alloc")
	defer os.remove_all(dir)
	dest := fmt.tprintf("%s/p/f", dir)
	succeeded := false
	for k in 1 ..= 24 {
		f := Fault{fail_at = k, inner = context.allocator}
		stage, e := stage_create(dest, fault_allocator(&f), true)
		if e == .None {
			succeeded = true
			testing.expect_value(t, stage_discard(&stage), Error.None)
		} else {
			testing.expect_value(t, e, Error.Allocation)
		}
		testing.expect(t, dir_count(fmt.tprintf("%s/p", dir)) <= 0)
	}
	testing.expect(t, succeeded)
}

@(test)
durable_stage_refuses_inaccessible_ancestor :: proc(t: ^testing.T) {
	dir := fresh_dir("durable-stage-ancestor")
	defer os.remove_all(dir)
	grandparent := fmt.tprintf("%s/g", dir)
	parent := fmt.tprintf("%s/p", grandparent)
	dest := fmt.tprintf("%s/f", parent)
	for existing in ([2]bool{true, false}) {
		os.remove_all(grandparent)
		if existing && !testing.expect(t, os.make_directory_all(parent) == nil) { return }
		stage, e := stage_create(dest, context.allocator, true)
		if !testing.expect_value(t, e, Error.None) { return }
		defer stage_discard(&stage)
		name, ne := strings.clone_to_cstring(grandparent, context.temp_allocator)
		if !testing.expect(t, ne == nil) { return }
		if !testing.expect_value(t, p.chmod(name, {.IXUSR}), p.result.OK) { return }
		promotion := stage_promote(&stage)
		testing.expect_value(t, p.chmod(name, {.IRUSR, .IWUSR, .IXUSR}), p.result.OK)
		testing.expect_value(t, promotion, Error.File_Io)
		testing.expect_value(t, stage_discard(&stage), Error.None)
		testing.expect_value(t, dir_count(parent), 0)
	}
}

@(test)
durable_parallel_single_and_ranges_report_publication :: proc(t: ^testing.T) {
	for mode in ([2]Range_Scenario{.Small, .Normal}) {
		for fail_at in 0 ..= 3 {
			fail_visible := fail_at == 3
			dir := fresh_dir(fmt.tprintf("durable-parallel-%v-%d", mode, fail_at))
			defer os.remove_all(dir)
			dest := fmt.tprintf("%s/p/f", dir)
			if !testing.expect(t, os.make_directory_all(fmt.tprintf("%s/p", dir)) == nil) { return }
			if !testing.expect(t, os.write_entire_file(dest, "old") == nil) { return }
			server := Range_Server{mode = mode}
			hooks := Hooks{user = &server, transport = range_server_transport, sleep = range_server_sleep}
			client: Client
			locked: mem.Mutex_Allocator
			mem.mutex_allocator_init(&locked, context.allocator)
			if !testing.expect_value(t, client_init(&client, test_config(), hooks, mem.mutex_allocator(&locked)), Error.None) { return }
			defer client_destroy(&client)
			probe := Durable_Probe{dest = dest, fail_at = 0 if fail_visible else fail_at, fail_visible = fail_visible}
			fault := Stage_Fault{sync = durable_probe_sync, user = &probe}
			client.stage_fault = &fault
			opts := Parallel_Options{durable = true, part_size = 4, parallel_above = 8, workers = 2}
			if mode == .Small { opts.parallel_above = RANGE_BYTES }
			failure: Failure
			defer failure_destroy(&failure)
			result, e := download_parallel_limits(&client, "example-bucket", "book", dest, opts, 1, &failure)
			defer parallel_result_destroy(&result, client.allocator)
			testing.expect_value(t, e, Error.File_Io if fail_at != 0 else .None)
			testing.expect_value(t, failure.published, fail_visible)
			testing.expect_value(t, result.durable, fail_at == 0)
			testing.expect_value(t, server.gets, 1 if mode == .Small else 3)
			data, de := os.read_entire_file(dest, context.temp_allocator)
			expected: [RANGE_BYTES]u8
			for &b, i in expected { b = u8(i * 19 + 3) }
			testing.expect(t, de == nil)
			testing.expect_value(t, string(data), "old" if fail_at == 1 || fail_at == 2 else string(expected[:]))
			testing.expect_value(t, dir_count(fmt.tprintf("%s/p", dir)), 1)
		}
	}
}

@(test)
durable_download_rejects_non_directory_before_get :: proc(t: ^testing.T) {
	dir := fresh_dir("durable-parent-is-file")
	defer os.remove_all(dir)
	parent := fmt.tprintf("%s/p", dir)
	if !testing.expect(t, os.write_entire_file(parent, "old") == nil) { return }
	fields := []http.Field{{"Content-Length", "5"}, {"ETag", "\"v1\""}}
	script := Script{steps = []Step{ok_step(200, fields)}}
	client := new_client(t, &script, test_config())
	defer client_destroy(&client)
	failure: Failure
	defer failure_destroy(&failure)
	result, e := download_file(&client, "example-bucket", "key", fmt.tprintf("%s/f", parent), {durable = true}, &failure)
	defer download_result_destroy(&result, client.allocator)
	testing.expect_value(t, e, Error.File_Io)
	testing.expect(t, !failure.published && !failure.cleanup_failed)
	testing.expect_value(t, script.next, 1)
}
