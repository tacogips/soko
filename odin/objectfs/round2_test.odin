#+test
#+build darwin
package objectfs

// Round 2 regression tests (review findings 1, 2, 3, 4, 7): non-directory root/bucket
// classification, max_keys = 0 validation, per-call concurrent failure reporting and allocation
// fault injection. Offline, local, isolated trees in objectfs-fixtures below RAVEN_OUTPUT_DIR.

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:mem"
import "core:sync"
import "core:testing"
import "core:thread"

// ---------------------------------------------------------------------------------------
// Finding 1: a regular file at the root or bucket path is never absence
// ---------------------------------------------------------------------------------------

@(test)
test_regular_file_at_bucket_is_access_denied_on_every_path :: proc(t: ^testing.T) {
	f := fixture_begin(t, "bucket-file")
	defer fixture_end(&f)

	testing.expect(t, write_plain(fx_path(&f, "store/file-bkt"), bs("not a directory")))
	sc, serr := store_scope(f.store, "file-bkt")
	expect_err(t, serr, .None, "scope")

	found, herr := head_status(sc, "a/b.txt")
	testing.expect(t, !found)
	expect_err(t, herr, .Access_Denied, "head")
	expect_err(t, get_err(sc, "a/b.txt"), .Access_Denied, "get")
	_, serr2 := object_stream(sc, "a/b.txt", nil, proc(user: rawptr, chunk: []u8) -> bool {return true}, nil)
	expect_err(t, serr2, .Access_Denied, "stream")
	_, xerr := object_export(sc, "a/b.txt", nil, f.io, "out.bin")
	expect_err(t, xerr, .Access_Denied, "export")
	expect_err(t, object_delete(sc, "a/b.txt"), .Access_Denied, "delete")
	_, lerr := object_list(sc, List_Request{})
	expect_err(t, lerr, .Access_Denied, "list")
	_, l0err := object_list(sc, List_Request{max_keys = u32(0)})
	expect_err(t, l0err, .Access_Denied, "list max_keys=0")
	_, ids_err := object_list_ids(sc, "")
	expect_err(t, ids_err, .Access_Denied, "list ids")
	expect_err(t, put_err(sc, "a/b.txt", bs("x")), .Access_Denied, "put")
	testing.expect(t, file_equals(fx_path(&f, "store/file-bkt"), bs("not a directory")))

	// A regular file where the *default* bucket should be: both open modes agree.
	testing.expect(t, write_plain(fx_path(&f, "store/file-default"), bs("x")))
	for ro in ([]bool{false, true}) {
		_, oerr := store_open(f.base, fx_rel(&f, "store"), "file-default", ro)
		expect_err(t, oerr, .Access_Denied, fmt.tprintf("open default bucket is a file (read_only=%v)", ro))
	}

	// Inside a healthy bucket a regular file as a *parent segment* is plain absence of the object.
	expect_err(t, put_err(f.sc, "plain", bs("leaf")), .None, "seed leaf")
	found2, herr2 := head_status(f.sc, "plain/child.txt")
	testing.expect(t, !found2)
	expect_err(t, herr2, .None, "head below a leaf")
	expect_err(t, get_err(f.sc, "plain/child.txt"), .Not_Found, "get below a leaf")
	expect_err(t, object_delete(f.sc, "plain/child.txt"), .None, "delete below a leaf")
}

// ---------------------------------------------------------------------------------------
// Finding 3: max_keys = 0 still validates the bucket directory
// ---------------------------------------------------------------------------------------

@(test)
test_list_max_keys_zero_validates_the_bucket :: proc(t: ^testing.T) {
	f := fixture_begin(t, "list-zero")
	defer fixture_end(&f)

	zero := List_Request {
		max_keys = u32(0),
	}
	// Healthy and absent buckets: an empty terminal page.
	page, err := object_list(f.sc, zero)
	expect_err(t, err, .None, "healthy bucket")
	testing.expect(t, len(page.entries) == 0 && !page.truncated && len(page.next_token) == 0)
	absent, _ := store_scope(f.store, "absent-bucket")
	_, aerr := object_list(absent, zero)
	expect_err(t, aerr, .None, "absent bucket")

	// A symlinked bucket is refused, not listed as empty.
	testing.expect_value(t, t_symlink("../outside", fx_cstr(&f, "store/link-bkt")), c.int(0))
	linked, _ := store_scope(f.store, "link-bkt")
	_, lerr := object_list(linked, zero)
	expect_err(t, lerr, .Access_Denied, "symlinked bucket")

	// A permission-denied bucket is refused.
	testing.expect(t, mkdirs(f.base, fx_rel(&f, "store/denied-bkt")))
	denied_path := fx_cstr(&f, "store/denied-bkt")
	testing.expect_value(t, t_chmod(denied_path, 0), c.int(0))
	defer t_chmod(denied_path, 0o755)
	denied, _ := store_scope(f.store, "denied-bkt")
	probe, perr := object_list(denied, List_Request{})
	if perr != .None {
		_, zerr := object_list(denied, zero)
		expect_err(t, zerr, .Access_Denied, "denied bucket")
	} else {
		list_page_destroy(&probe, context.allocator) // privileged runner: nothing to observe
	}
}

// ---------------------------------------------------------------------------------------
// Finding 2: concurrent Cleanup_Failed reports each caller's own primary error
// ---------------------------------------------------------------------------------------

Concurrent_Ctx :: struct {
	b_done:    sync.Sema, // posted when the byte put has finished failing
	link_path: cstring, // destination leaf of the file put, replaced by a link mid-flight
}

// Runs on the file put's thread after its first chunk: waits until the other call has failed
// completely, then turns its own destination into a link so its publication check fails.
concurrent_hook :: proc(user: rawptr) {
	c := cast(^Concurrent_Ctx)user
	sync.sema_wait(&c.b_done)
	t_symlink("../outside", c.link_path)
}

Concurrent_Job :: struct {
	sc:       Scope,
	key:      string,
	src:      Trusted_Dir,
	file:     bool,
	ctx:      ^Concurrent_Ctx,
	primary:  Error,
	err:      Error,
}

concurrent_worker :: proc(th: ^thread.Thread) {
	context = runtime.default_context()
	job := cast(^Concurrent_Job)th.data
	a := runtime.heap_allocator()
	if job.file {
		res, err := object_put_file(job.sc, job.key, job.src, "src.bin", "", a, &job.primary)
		job.err = err
		if err == .None {
			put_result_destroy(&res, a)
		}
	} else {
		res, err := object_put_bytes(job.sc, job.key, pattern(1000, 5), "", a, &job.primary)
		job.err = err
		if err == .None {
			put_result_destroy(&res, a)
		}
		sync.sema_post(&job.ctx.b_done)
	}
}

@(test)
test_concurrent_cleanup_failures_report_their_own_primary_error :: proc(t: ^testing.T) {
	f := fixture_begin(t, "concurrent-failure")
	defer fixture_end(&f)
	testing.expect(t, write_plain(fx_path(&f, "io/src.bin"), pattern(5000, 9)))

	for i in 0 ..< 8 {
		dir := fmt.tprintf("k%d", i)
		ctx := new(Concurrent_Ctx)
		defer free(ctx)
		ctx.link_path = fx_cstr(&f, fmt.tprintf("store/bukko-library/%s/a.bin", dir))
		// One injected sync failure (consumed by the byte put, which runs while the file put
		// is parked in its hook) and two denied cleanups, one per call.
		f.store.fault = Fault {
			point           = .Sync,
			remaining       = 1,
			deny_cleanup    = 2,
			on_source_chunk = concurrent_hook,
			user            = ctx,
		}
		file_job := Concurrent_Job {
			sc   = f.sc,
			key  = fmt.tprintf("%s/a.bin", dir),
			src  = f.io,
			file = true,
			ctx  = ctx,
		}
		byte_job := Concurrent_Job {
			sc  = f.sc,
			key = fmt.tprintf("%s/b.bin", dir),
			ctx = ctx,
		}
		ta := thread.create(concurrent_worker)
		ta.data = &file_job
		tb := thread.create(concurrent_worker)
		tb.data = &byte_job
		thread.start(ta)
		thread.start(tb)
		thread.join(ta)
		thread.join(tb)
		thread.destroy(ta)
		thread.destroy(tb)
		f.store.fault = {}

		expect_err(t, byte_job.err, .Cleanup_Failed, "byte put result")
		expect_err(t, byte_job.primary, .Io, "byte put primary error")
		expect_err(t, file_job.err, .Cleanup_Failed, "file put result")
		expect_err(t, file_job.primary, .Access_Denied, "file put primary error")
		testing.expect_value(t, count_stages(&f, fmt.tprintf("store/bukko-library/%s", dir)), 2)
		expect_err(t, get_err(f.sc, fmt.tprintf("%s/b.bin", dir)), .Not_Found, "failed put stored nothing")
	}
}

// The per-call report also works sequentially with different causes, and is reset by a
// successful call that reuses the same variable.
@(test)
test_primary_error_is_per_call_and_reset :: proc(t: ^testing.T) {
	f := fixture_begin(t, "primary-reset")
	defer fixture_end(&f)
	primary := Error.Aborted // stale value that must be cleared
	res, err := object_put_bytes(f.sc, "p/ok.bin", bs("ok"), "", context.allocator, &primary)
	expect_err(t, err, .None, "plain put")
	expect_err(t, primary, .None, "cleared on success")
	put_result_destroy(&res, context.allocator)

	f.store.fault = Fault {
		point        = .Write,
		remaining    = 1,
		deny_cleanup = 1,
	}
	_, err = object_put_bytes(f.sc, "p/bad.bin", bs("x"), "", context.allocator, &primary)
	f.store.fault = {}
	expect_err(t, err, .Cleanup_Failed, "denied cleanup")
	expect_err(t, primary, .Io, "primary retained for this call")

	// A failure whose cleanup succeeds returns the cause itself and leaves `primary` None.
	f.store.fault = Fault {
		point     = .Write,
		remaining = 1,
	}
	_, err = object_put_bytes(f.sc, "p/bad2.bin", bs("x"), "", context.allocator, &primary)
	f.store.fault = {}
	expect_err(t, err, .Io, "plain failure")
	expect_err(t, primary, .None, "no cleanup failure to report")
}

// ---------------------------------------------------------------------------------------
// Finding 4: allocation failure injection
// ---------------------------------------------------------------------------------------

// Wraps an allocator and fails exactly the `fail_at`-th allocation or resize.
Fail_Alloc :: struct {
	backing: runtime.Allocator,
	count:   int,
	fail_at: int,
	failed:  bool,
}

fail_alloc_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	fa := cast(^Fail_Alloc)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		fa.count += 1
		if fa.count == fa.fail_at {
			fa.failed = true
			return nil, .Out_Of_Memory
		}
	}
	return fa.backing.procedure(fa.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

Alloc_Op :: #type proc(f: ^Fixture, al: runtime.Allocator) -> Error
Alloc_After :: #type proc(f: ^Fixture, err: Error) -> bool

// Runs `op` with the 1st, 2nd, ... allocation failing until a run completes without hitting the
// injected failure. Every run must be leak free, report Out_Of_Memory exactly when an
// allocation failed, and leave the filesystem consistent (`after`).
alloc_sweep :: proc(t: ^testing.T, f: ^Fixture, what: string, op: Alloc_Op, after: Alloc_After) {
	for n in 1 ..< 600 {
		tr: mem.Tracking_Allocator
		mem.tracking_allocator_init(&tr, context.allocator)
		fa := Fail_Alloc {
			backing = mem.tracking_allocator(&tr),
			fail_at = n,
		}
		al := runtime.Allocator {
			procedure = fail_alloc_proc,
			data      = &fa,
		}
		err := op(f, al)
		live := len(tr.allocation_map)
		bad := len(tr.bad_free_array)
		mem.tracking_allocator_destroy(&tr)
		testing.expectf(t, live == 0 && bad == 0, "%s: allocation #%d: %d live, %d bad frees (err=%v)", what, n, live, bad, err)
		if fa.failed {
			testing.expectf(t, err == .Out_Of_Memory, "%s: allocation #%d failed but the call returned %v", what, n, err)
		} else {
			testing.expectf(t, err == .None, "%s: unexpected %v without an injected failure", what, err)
		}
		testing.expectf(t, after(f, err), "%s: allocation #%d: inconsistent state after %v", what, n, err)
		if !fa.failed {
			testing.expectf(t, n > 1, "%s: the operation allocated nothing", what)
			return
		}
	}
	testing.expectf(t, false, "%s: sweep did not terminate", what)
}

OLD_BYTES :: "old-bytes"
NEW_BYTES :: "new-bytes"

// Object `k/obj.bin` holds either the old or the new bytes, never anything else, and no stage
// remains beside it.
put_state_ok :: proc(f: ^Fixture, err: Error) -> bool {
	want := OLD_BYTES
	if err == .None {
		want = NEW_BYTES
	}
	meta, body, gerr := object_get(f.sc, "k/obj.bin", nil)
	if gerr != .None {
		return false
	}
	defer {
		object_meta_destroy(&meta, context.allocator)
		object_bytes_destroy(body, context.allocator)
	}
	return string(body) == want && count_stages(f, "store/bukko-library/k") == 0
}

unchanged_state_ok :: proc(f: ^Fixture, err: Error) -> bool {
	meta, body, gerr := object_get(f.sc, "k/obj.bin", nil)
	if gerr != .None {
		return false
	}
	defer {
		object_meta_destroy(&meta, context.allocator)
		object_bytes_destroy(body, context.allocator)
	}
	return string(body) == OLD_BYTES && count_stages(f, "store/bukko-library/k") == 0
}

op_put_bytes :: proc(f: ^Fixture, al: runtime.Allocator) -> Error {
	res, err := object_put_bytes(f.sc, "k/obj.bin", bs(NEW_BYTES), "text/plain", al)
	if err == .None {
		put_result_destroy(&res, al)
	}
	return err
}

op_put_file :: proc(f: ^Fixture, al: runtime.Allocator) -> Error {
	res, err := object_put_file(f.sc, "k/obj.bin", f.io, "new.bin", "", al)
	if err == .None {
		put_result_destroy(&res, al)
	}
	return err
}

op_head :: proc(f: ^Fixture, al: runtime.Allocator) -> Error {
	meta, found, err := object_head(f.sc, "k/obj.bin", al)
	if err == .None {
		if !found {
			return .Io
		}
		object_meta_destroy(&meta, al)
	}
	return err
}

op_get :: proc(f: ^Fixture, al: runtime.Allocator) -> Error {
	meta, body, err := object_get(f.sc, "k/obj.bin", Range{0, 2}, al)
	if err == .None {
		object_meta_destroy(&meta, al)
		object_bytes_destroy(body, al)
	}
	return err
}

op_stream :: proc(f: ^Fixture, al: runtime.Allocator) -> Error {
	meta, err := object_stream(f.sc, "k/obj.bin", nil, proc(user: rawptr, chunk: []u8) -> bool {return true}, nil, al)
	if err == .None {
		object_meta_destroy(&meta, al)
	}
	return err
}

op_list :: proc(f: ^Fixture, al: runtime.Allocator) -> Error {
	page, err := object_list(f.sc, List_Request{max_keys = u32(2)}, al)
	if err == .None {
		if len(page.entries) != 2 || !page.truncated || len(page.next_token) == 0 {
			err = .Io
		}
		list_page_destroy(&page, al)
	}
	return err
}

op_list_ids :: proc(f: ^Fixture, al: runtime.Allocator) -> Error {
	ids, err := object_list_ids(f.sc, "", al)
	if err == .None {
		if len(ids) != 4 {
			err = .Io
		}
		object_ids_destroy(ids, al)
	}
	return err
}

op_export :: proc(f: ^Fixture, al: runtime.Allocator) -> Error {
	meta, err := object_export(f.sc, "k/obj.bin", nil, f.io, "out.bin", al)
	if err == .None {
		object_meta_destroy(&meta, al)
	}
	return err
}

export_state_ok :: proc(f: ^Fixture, err: Error) -> bool {
	want := "old-export"
	if err == .None {
		want = OLD_BYTES // the stored object is exported
	}
	return file_equals(fx_path(f, "io/out.bin"), bs(want)) && count_stages(f, "io") == 0 && unchanged_state_ok(f, .Out_Of_Memory)
}

alloc_fixture :: proc(t: ^testing.T, name: string) -> (f: Fixture) {
	f = fixture_begin(t, name)
	testing.expect(t, write_plain(fx_path(&f, "io/new.bin"), bs(NEW_BYTES)))
	expect_err(t, put_err(f.sc, "k/obj.bin", bs(OLD_BYTES)), .None, "seed")
	for extra in ([]string{"k/two.bin", "k/three.bin", "m/four.bin"}) {
		expect_err(t, put_err(f.sc, extra, bs("x")), .None, "seed extra")
	}
	return
}

@(test)
test_allocation_failure_put_bytes_never_publishes_partial_results :: proc(t: ^testing.T) {
	f := alloc_fixture(t, "oom-put-bytes")
	defer fixture_end(&f)
	alloc_sweep(t, &f, "put_bytes", op_put_bytes, put_state_ok)
}

@(test)
test_allocation_failure_put_file_never_publishes_partial_results :: proc(t: ^testing.T) {
	f := alloc_fixture(t, "oom-put-file")
	defer fixture_end(&f)
	alloc_sweep(t, &f, "put_file", op_put_file, put_state_ok)
}

@(test)
test_allocation_failure_reads_release_everything :: proc(t: ^testing.T) {
	f := alloc_fixture(t, "oom-reads")
	defer fixture_end(&f)
	alloc_sweep(t, &f, "head", op_head, unchanged_state_ok)
	alloc_sweep(t, &f, "get", op_get, unchanged_state_ok)
	alloc_sweep(t, &f, "stream", op_stream, unchanged_state_ok)
	alloc_sweep(t, &f, "list", op_list, unchanged_state_ok)
	alloc_sweep(t, &f, "list_ids", op_list_ids, unchanged_state_ok)
}

// store_open: every allocation failure closes the descriptors it opened and returns nothing.
op_store_open :: proc(f: ^Fixture, al: runtime.Allocator) -> Error {
	s, err := store_open(f.base, fx_rel(f, "store"), BUCKET, false, al)
	if err == .None {
		if s == nil {
			return .Io
		}
		store_close(s)
	} else if s != nil {
		return .Io
	}
	return err
}

// Objects above the 4 MiB MD5 limit take the stat-derived ETag path.
op_head_big :: proc(f: ^Fixture, al: runtime.Allocator) -> Error {
	meta, found, err := object_head(f.sc, "k/big.bin", al)
	if err == .None {
		if !found || len(meta.etag) != 32 || meta.size != u64(MD5_ETAG_MAX_BYTES) + 1 {
			err = .Io
		}
		object_meta_destroy(&meta, al)
	}
	return err
}

@(test)
test_allocation_failure_store_open_and_large_object_etag :: proc(t: ^testing.T) {
	f := alloc_fixture(t, "oom-open-big")
	defer fixture_end(&f)
	alloc_sweep(t, &f, "store_open", op_store_open, unchanged_state_ok)

	big := make([]u8, int(MD5_ETAG_MAX_BYTES) + 1)
	defer delete(big)
	testing.expect(t, write_plain(fx_path(&f, "store/" + BUCKET + "/k/big.bin"), big))
	alloc_sweep(t, &f, "head_big", op_head_big, unchanged_state_ok)
}

@(test)
test_allocation_failure_export_keeps_the_old_destination :: proc(t: ^testing.T) {
	f := alloc_fixture(t, "oom-export")
	defer fixture_end(&f)
	testing.expect(t, write_plain(fx_path(&f, "io/out.bin"), bs("old-export")))
	alloc_sweep(t, &f, "export", op_export, export_state_ok)
}

// A duplicate key reported by the directory stream (possible while a directory mutates) is
// released by the listing: exercised through the same sort the listing uses, with the tracker.
@(test)
test_listing_releases_duplicate_directory_entries :: proc(t: ^testing.T) {
	tr: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tr, context.allocator)
	defer mem.tracking_allocator_destroy(&tr)
	al := mem.tracking_allocator(&tr)
	w := Walk {
		keys      = make([dynamic]string, al),
		allocator = al,
	}
	for k in ([]string{"x/1", "x/1", "x/2", "x/1"}) {
		c, _ := fmt_clone(k, al)
		append(&w.keys, c)
	}
	sort_unique_keys(&w.keys, true, al)
	testing.expect_value(t, len(w.keys), 2)
	for k in w.keys {
		delete(k, al)
	}
	delete(w.keys)
	testing.expect_value(t, len(tr.allocation_map), 0)
}

fmt_clone :: proc(s: string, al: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	b, err := make([]u8, len(s), al)
	if err != .None {
		return "", err
	}
	copy(b, s)
	return string(b), .None
}

// A slice carries no capacity. Its owner must be able to free exactly
// len(slice) * size_of(T) bytes, even for a partially filled growth buffer.
@(test)
list_ids_returns_exact_allocation :: proc(t: ^testing.T) {
	f := alloc_fixture(t, "list-exact")
	defer fixture_end(&f)
	tr: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tr, context.allocator)
	defer mem.tracking_allocator_destroy(&tr)
	al := mem.tracking_allocator(&tr)
	for prefix, i in ([]string{"absent/", "m/", "k/", ""}) {
		ids, err := object_list_ids(f.sc, prefix, al)
		testing.expect_value(t, err, Error.None)
		counts := [4]int{0, 1, 3, 4}
		testing.expect_value(t, len(ids), counts[i])
		if len(ids) == 0 {
			testing.expect(t, raw_data(ids) == nil)
		} else {
			block, found := tr.allocation_map[raw_data(ids)]
			testing.expect(t, found)
			testing.expect_value(t, block.size, len(ids) * size_of(Object_Id))
		}
		object_ids_destroy(ids, al)
		testing.expect_value(t, len(tr.allocation_map), 0)
		testing.expect_value(t, len(tr.bad_free_array), 0)
	}
}
