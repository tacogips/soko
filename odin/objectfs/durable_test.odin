#+test
#+build darwin
package objectfs

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:testing"
import "../publish/disk"

Sync_Log :: struct {
	dest: string,
	n, fail_at: int,
	inodes: [8]u64,
	contents: [8]string,
}

log_sync :: proc(user: rawptr, fd: c.int) -> c.int {
	log := (^Sync_Log)(user)
	if log.n >= len(log.inodes) { return 5 }
	st: Stat
	if sys_fstat(fd, &st) != 0 { return last_errno() }
	log.inodes[log.n] = st.ino
	if log.dest != "" {
		body, _ := os.read_entire_file(log.dest, context.temp_allocator)
		log.contents[log.n] = string(body)
	}
	log.n += 1
	if log.n == log.fail_at { return 5 }
	return disk.sync_full(fd)
}

inode_of :: proc(f: ^Fixture, rel: string) -> u64 {
	st: Stat
	fd := t_open(fx_cstr(f, rel), O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
	if fd < 0 { return 0 }
	defer sys_close(fd)
	if sys_fstat(fd, &st) != 0 { return 0 }
	return st.ino
}

@(test)
durable_open_syncs_through_base_and_propagates_each_failure :: proc(t: ^testing.T) {
	f := fixture_begin(t, "durable-open")
	defer fixture_end(&f)
	for fail_at in 0 ..= 4 {
		log := Sync_Log{fail_at = fail_at}
		s, e := store_open_with_fault(f.io, "nested/root", BUCKET, false, context.allocator, true, {sync = log_sync, user = &log})
		if fail_at != 0 {
			testing.expect_value(t, e, Error.Io)
			testing.expect(t, s == nil)
			testing.expect_value(t, log.n, fail_at)
		} else {
			testing.expect_value(t, e, Error.None)
			testing.expect(t, s != nil && s.durable)
			testing.expect_value(t, log.n, 4)
			for rel, i in ([4]string{"io/nested/root/" + BUCKET, "io/nested/root", "io/nested", "io"}) {
				testing.expect_value(t, log.inodes[i], inode_of(&f, rel))
			}
		}
		store_close(s)
	}
	log := Sync_Log{fail_at = 1}
	reader, e := store_open_with_fault(f.io, "nested/root", BUCKET, true, context.allocator, true, {sync = log_sync, user = &log})
	defer store_close(reader)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, log.n, 0)
}

@(test)
durable_write_order_and_failure_states :: proc(t: ^testing.T) {
	f := fixture_begin(t, "durable-writes")
	defer fixture_end(&f)
	new_bytes := transmute([]u8)string("new")
	old_bytes := transmute([]u8)string("old")
	source, e := object_put_bytes(f.sc, "source", new_bytes, "")
	put_result_destroy(&source, context.allocator)
	if !testing.expect_value(t, e, Error.None) { return }
	testing.expect(t, write_plain(fx_path(&f, "io/import"), new_bytes))

	// One invocation creates parents after the durable open. Later invocations
	// reuse parents made by a plain writer, including after a failed attempt.
	f.store.durable = true
	write_state: Write_State
	r, re := object_put_file(f.sc, "new/parents/file", f.io, "import", "", state = &write_state)
	put_result_destroy(&r, context.allocator)
	testing.expect_value(t, re, Error.None)
	testing.expect_value(t, write_state, Write_State.Durable)
	r, re = object_put_bytes(f.sc, "put/new/file", new_bytes, "", state = &write_state)
	put_result_destroy(&r, context.allocator)
	testing.expect_value(t, re, Error.None)
	testing.expect_value(t, write_state, Write_State.Durable)
	meta, me := object_export(f.sc, "source", nil, f.io, "out/new/file", state = &write_state)
	object_meta_destroy(&meta, context.allocator)
	testing.expect_value(t, me, Error.None)
	testing.expect_value(t, write_state, Write_State.Durable)

	for is_export in ([2]bool{false, true}) {
		key := "p/f"
		anchor := "store/" + BUCKET
		if is_export { anchor = "io" }
		parent := fmt.tprintf("%s/p", anchor)
		dest := fmt.tprintf("%s/%s", anchor, key)
		testing.expect(t, mkdirs(f.base, fx_rel(&f, parent)))
		sync_count := 3 if is_export else 4
		for fail_at in 0 ..= sync_count {
			testing.expect(t, write_plain(fx_path(&f, dest), old_bytes))
			log := Sync_Log{dest = fx_path(&f, dest), fail_at = fail_at}
			f.store.fault = {sync = log_sync, user = &log}
			write_state = .Durable
			if is_export {
				m, export_err := object_export(f.sc, "source", nil, f.io, key, state = &write_state)
				e = export_err
				object_meta_destroy(&m, context.allocator)
			} else {
				result, put_err := object_put_bytes(f.sc, key, new_bytes, "", state = &write_state)
				e = put_err
				put_result_destroy(&result, context.allocator)
			}
			testing.expect_value(t, e, Error.None if fail_at == 0 else .Io)
			expected := Write_State.Unchanged
			if fail_at == 0 { expected = .Durable }
			if fail_at == sync_count { expected = .Published }
			testing.expect_value(t, write_state, expected)
			testing.expect_value(t, log.n, sync_count if fail_at == 0 else fail_at)
			testing.expect(t, log.inodes[0] != inode_of(&f, dest) || expected != .Unchanged)
			testing.expect(t, log.inodes[0] != inode_of(&f, parent))
			if log.n > 1 { testing.expect_value(t, log.inodes[1], inode_of(&f, anchor)) }
			if !is_export && log.n > 2 { testing.expect_value(t, log.inodes[2], inode_of(&f, "store")) }
			for i in 0 ..< log.n {
				testing.expect_value(t, log.contents[i], "new" if i == sync_count - 1 else "old")
			}
			body, read_err := os.read_entire_file(fx_path(&f, dest), context.temp_allocator)
			testing.expect(t, read_err == nil)
			testing.expect_value(t, string(body), "old" if expected == .Unchanged else "new")
			if log.n == sync_count { testing.expect_value(t, log.inodes[sync_count - 1], inode_of(&f, parent)) }
			entries, dir_err := os.read_directory_by_path(fx_path(&f, parent), -1, context.temp_allocator)
			testing.expect(t, dir_err == nil && len(entries) == 1)
			f.store.fault = {}
		}
	}
}

@(test)
durable_delete_retries_after_publication_and_resets_state :: proc(t: ^testing.T) {
	f := fixture_begin(t, "durable-delete")
	defer fixture_end(&f)
	// Compile and exercise the existing Bukko call shapes with five and two arguments.
	legacy, legacy_error := store_open(f.base, fx_rel(&f, "store"), BUCKET, false, context.allocator)
	if !testing.expect_value(t, legacy_error, Error.None) { return }
	testing.expect_value(t, object_delete(store_default_scope(legacy), "missing"), Error.None)
	store_close(legacy)

	r, e := object_put_bytes(f.sc, "p/f", transmute([]u8)string("old"), "")
	put_result_destroy(&r, context.allocator)
	testing.expect_value(t, e, Error.None)
	f.store.durable = true
	log := Sync_Log{dest = fx_path(&f, "store/" + BUCKET + "/p/f"), fail_at = 1}
	f.store.fault = {sync = log_sync, user = &log, point = .Unlink, remaining = 1}
	state := Write_State.Durable
	testing.expect_value(t, object_delete(f.sc, "p/f", &state), Error.Io)
	testing.expect_value(t, state, Write_State.Unchanged)
	testing.expect_value(t, log.n, 0)
	testing.expect_value(t, object_delete(f.sc, "p/f", &state), Error.Io)
	testing.expect_value(t, state, Write_State.Published)
	testing.expect_value(t, log.n, 1)
	testing.expect_value(t, log.contents[0], "")
	testing.expect_value(t, object_delete(f.sc, "p/f", &state), Error.None)
	testing.expect_value(t, state, Write_State.Durable)
	testing.expect_value(t, log.n, 2)
	testing.expect_value(t, log.inodes[1], inode_of(&f, "store/" + BUCKET + "/p"))
	testing.expect_value(t, object_delete(f.sc, "p", &state), Error.None)
	testing.expect_value(t, state, Write_State.Durable)
	testing.expect_value(t, object_delete(f.sc, "absent/f", &state), Error.None)
	testing.expect_value(t, state, Write_State.Published)
	testing.expect_value(t, object_delete(f.sc, "../invalid", &state), Error.Invalid_Input)
	testing.expect_value(t, state, Write_State.Unchanged)

	alias, alias_err := object_put_bytes(f.sc, "p/Alias", transmute([]u8)string("old"), "")
	put_result_destroy(&alias, context.allocator)
	testing.expect_value(t, alias_err, Error.None)
	// Case-sensitive volumes resolve the alternate spelling as an absent leaf.
	if inode_of(&f, "store/" + BUCKET + "/p/alias") != 0 {
		state = .Durable
		testing.expect_value(t, object_delete(f.sc, "p/alias", &state), Error.Alias_Conflict)
		testing.expect_value(t, state, Write_State.Unchanged)
	}

	fixture_reopen(&f, true)
	state = .Durable
	testing.expect_value(t, object_delete(f.sc, "p/f", &state), Error.Read_Only)
	testing.expect_value(t, state, Write_State.Unchanged)
}

@(test)
durable_put_allocation_failure_discards_stage :: proc(t: ^testing.T) {
	f := fixture_begin(t, "durable-alloc")
	defer fixture_end(&f)
	f.store.durable = true
	operation :: proc(f: ^Fixture, allocator: runtime.Allocator) -> Error {
		state := Write_State.Published
		r, e := object_put_bytes(f.sc, "p/f", transmute([]u8)string("new"), "", allocator, state = &state)
		put_result_destroy(&r, allocator)
		testing.expect_value(f.t, state, Write_State.Durable if e == .None else .Unchanged)
		return e
	}
	after :: proc(f: ^Fixture, e: Error) -> bool {
		count, re := object_bucket_remnants(f.sc)
		_, found, he := object_head(f.sc, "p/f", context.temp_allocator)
		return re == .None && count == 0 && he == .None && found == (e == .None)
	}
	alloc_sweep(t, &f, "durable put", operation, after)
}
