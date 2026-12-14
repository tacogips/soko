#+build darwin
package objectfs

// Integration tests: a whole Bukko-style session over the public API on an isolated tree,
// store open/close edge cases, and competing writers. Offline and local only; there is no
// network service in this package, so there is no loopback listener to exercise.

import "core:c"
import "core:fmt"
import "core:slice"
import "core:testing"
import "core:thread"

@(test)
test_integration_session_across_reopen_and_modes :: proc(t: ^testing.T) {
	f := fixture_begin(t, "integration-session")
	defer fixture_end(&f)

	root := fx_path(&f, "deep/er/root")
	layout := "deep/er/root/bukko-library"
	st, err := store_open(f.base, root, BUCKET)
	expect_err(t, err, .None, "open creates a missing nested root")
	if err != .None {
		return
	}
	sc := store_default_scope(st)

	// Import from a nested trusted location; the blank type is kept as binary, the explicit one trimmed.
	report := pattern(90000, 21)
	testing.expect(t, mkdirs(f.base, fx_path(&f, "io/in")))
	testing.expect(t, write_plain(fx_path(&f, "io/in/report.PDF"), report))
	pres, perr := object_put_file(sc, "documents/aa/report.PDF", f.io, "in/report.PDF", "")
	expect_err(t, perr, .None, "put file")
	testing.expect_value(t, pres.content_type, DEFAULT_CONTENT_TYPE)
	testing.expect_value(t, pres.size, u64(len(report)))
	testing.expect_value(t, pres.sha256, sha256_hex(report, context.temp_allocator))
	testing.expect_value(t, pres.etag, md5_hex(report, context.temp_allocator))
	put_result_destroy(&pres, context.allocator)
	nres, nerr := object_put_bytes(sc, "documents/aa/note.txt", bs("hello"), "  text/plain \n")
	expect_err(t, nerr, .None, "put bytes")
	testing.expect_value(t, nres.content_type, "text/plain")
	testing.expect_value(t, nres.etag, "5d41402abc4b2a76b9719d911017c592")
	put_result_destroy(&nres, context.allocator)

	// Reads infer the type from the final extension, ignoring ASCII case.
	pm, found, herr := object_head(sc, "documents/aa/report.PDF")
	expect_err(t, herr, .None, "head")
	testing.expect(t, found)
	testing.expect_value(t, pm.content_type, "application/pdf")
	testing.expect_value(t, pm.size, u64(len(report)))
	object_meta_destroy(&pm, context.allocator)
	nm, nfound, _ := object_head(sc, "documents/aa/note.txt")
	testing.expect(t, nfound)
	testing.expect_value(t, nm.content_type, "text/plain; charset=utf-8")
	object_meta_destroy(&nm, context.allocator)

	ids, ierr := object_list_ids(sc, "documents/")
	expect_err(t, ierr, .None, "list ids")
	testing.expect_value(t, len(ids), 2)
	if len(ids) == 2 {
		testing.expect_value(t, ids[0].key, "documents/aa/note.txt")
		testing.expect_value(t, ids[1].key, "documents/aa/report.PDF")
		testing.expect_value(t, ids[0].bucket, BUCKET)
	}
	object_ids_destroy(ids, context.allocator)

	// Exactly the managed layout: raw files, no sidecars, no stages.
	testing.expect(t, file_equals(fx_path(&f, fmt.tprintf("%s/documents/aa/report.PDF", layout)), report))
	testing.expect(t, strings_equal(dir_names(fx_path(&f, layout)), []string{"documents"}))
	testing.expect(t, strings_equal(dir_names(fx_path(&f, fmt.tprintf("%s/documents/aa", layout))), []string{"note.txt", "report.PDF"}))

	// Reopen read-only: reads and exports work, every mutation is refused before it starts.
	store_close(st)
	ro, roerr := store_open(f.base, root, BUCKET, true)
	expect_err(t, roerr, .None, "reopen read-only")
	if roerr != .None {
		return
	}
	rsc := store_default_scope(ro)
	expect_get(t, rsc, "documents/aa/report.PDF", report)
	testing.expect_value(t, list_count(t, rsc, ""), 2)
	expect_err(t, put_err(rsc, "documents/aa/x.bin", bs("x")), .Read_Only, "put")
	expect_err(t, object_delete(rsc, "documents/aa/note.txt"), .Read_Only, "delete")
	_, rferr := object_put_file(rsc, "documents/aa/y.bin", f.io, "in/report.PDF", "")
	expect_err(t, rferr, .Read_Only, "put file")
	em, eerr := object_export(rsc, "documents/aa/report.PDF", Range{100, 199}, f.io, "exports/2026/part.bin")
	expect_err(t, eerr, .None, "export from read-only store")
	testing.expect_value(t, em.size, u64(len(report)))
	object_meta_destroy(&em, context.allocator)
	testing.expect(t, file_equals(fx_path(&f, "io/exports/2026/part.bin"), report[100:200]))
	testing.expect_value(t, len(dir_names(fx_path(&f, fmt.tprintf("%s/documents/aa", layout)))), 2)
	store_close(ro)

	// Back to writable: a second bucket is independent, deletes are idempotent.
	st2, e2 := store_open(f.base, root, BUCKET)
	expect_err(t, e2, .None, "reopen writable")
	if e2 != .None {
		return
	}
	defer store_close(st2)
	sc2 := store_default_scope(st2)
	other, serr := store_scope(st2, "archive-2026")
	expect_err(t, serr, .None, "scope")
	expect_err(t, put_err(other, "documents/aa/report.PDF", bs("archived")), .None, "put other bucket")
	expect_err(t, object_delete(sc2, "documents/aa/report.PDF"), .None, "delete")
	expect_err(t, object_delete(sc2, "documents/aa/report.PDF"), .None, "repeated delete")
	expect_err(t, get_err(sc2, "documents/aa/report.PDF"), .Not_Found, "gone")
	expect_get(t, other, "documents/aa/report.PDF", bs("archived"))
	testing.expect_value(t, list_count(t, sc2, ""), 1)
	testing.expect_value(t, list_count(t, other, ""), 1)
	testing.expect(t, strings_equal(dir_names(fx_path(&f, "deep/er/root")), []string{"archive-2026", "bukko-library"}))
}

@(test)
test_integration_store_open_edge_cases :: proc(t: ^testing.T) {
	f := fixture_begin(t, "integration-open")
	defer fixture_end(&f)

	// Malformed roots and default buckets never touch the filesystem.
	for rel in ([]string{"", "../escape", "a/../b", "/abs/root", "a//b", "a/./b", "trailing/"}) {
		_, err := store_open(f.base, rel, BUCKET)
		expect_err(t, err, .Invalid_Input, fmt.tprintf("root %q", rel))
	}
	for bucket in ([]string{"", "ab", "Upper", "1.2.3.4", "a..b", "-lead", "trail-", "under_score"}) {
		_, err := store_open(f.base, fx_path(&f, "newroot"), bucket)
		expect_err(t, err, .Invalid_Input, fmt.tprintf("bucket %q", bucket))
	}
	_, newroot_err := trusted_dir_open(fx_path(&f, "newroot"))
	testing.expect(t, newroot_err != .None) // validation failed before any directory was made

	// Read-only mode requires everything to exist and creates nothing.
	_, rerr := store_open(f.base, fx_path(&f, "newroot"), BUCKET, true)
	expect_err(t, rerr, .Not_Found, "read-only missing root")
	_, newroot_err2 := trusted_dir_open(fx_path(&f, "newroot"))
	testing.expect(t, newroot_err2 != .None)
	testing.expect(t, mkdirs(f.base, fx_path(&f, "emptyroot")))
	_, berr := store_open(f.base, fx_path(&f, "emptyroot"), BUCKET, true)
	expect_err(t, berr, .Not_Found, "read-only missing bucket")
	testing.expect_value(t, len(dir_names(fx_path(&f, "emptyroot"))), 0)

	// A regular file in the root path is not a directory to descend through or replace.
	testing.expect(t, write_plain(fx_path(&f, "plainfile"), bs("x")))
	_, werr := store_open(f.base, fx_path(&f, "plainfile/root"), BUCKET)
	expect_err(t, werr, .Access_Denied, "root below a regular file")
	_, wrerr := store_open(f.base, fx_path(&f, "plainfile/root"), BUCKET, true)
	expect_err(t, wrerr, .Access_Denied, "read-only root below a regular file is not absence")
	testing.expect(t, file_equals(fx_path(&f, "plainfile"), bs("x")))

	// A dangling link at the root is refused and its target is not created.
	testing.expect_value(t, t_symlink("nowhere", fx_cstr(&f, "dangling")), c.int(0))
	_, derr := store_open(f.base, fx_path(&f, "dangling"), BUCKET)
	testing.expect(t, derr != .None)
	_, target_err := trusted_dir_open(fx_path(&f, "nowhere"))
	testing.expect(t, target_err != .None)

	// A bucket entry that is a regular file is refused for the default bucket.
	testing.expect(t, mkdirs(f.base, fx_path(&f, "badbucket")))
	testing.expect(t, write_plain(fx_path(&f, fmt.tprintf("badbucket/%s", BUCKET)), bs("x")))
	_, ferr := store_open(f.base, fx_path(&f, "badbucket"), BUCKET)
	expect_err(t, ferr, .Access_Denied, "default bucket is a file")

	// Closing nothing is allowed, and a store can be reopened after close.
	store_close(nil)
	for _ in 0 ..< 5 {
		s, err := store_open(f.base, fx_path(&f, "reopen"), BUCKET)
		expect_err(t, err, .None, "reopen")
		store_close(s)
	}
}

@(test)
test_integration_competing_writers_to_one_key :: proc(t: ^testing.T) {
	f := fixture_begin(t, "integration-writers")
	defer fixture_end(&f)

	N :: 8
	jobs: [N]Put_Job
	threads: [N]^thread.Thread
	for i in 0 ..< N {
		jobs[i] = Put_Job {
			sc   = f.sc,
			key  = "race/winner.bin",
			data = pattern(40000 + i * 7919, i + 1),
		}
		threads[i] = thread.create(put_worker)
		threads[i].data = &jobs[i]
	}
	for i in 0 ..< N {
		thread.start(threads[i])
	}
	for i in 0 ..< N {
		thread.join(threads[i])
		thread.destroy(threads[i])
	}
	for i in 0 ..< N {
		expect_err(t, jobs[i].err, .None, fmt.tprintf("writer %d", i))
	}

	// Exactly one complete version survives; no writer's stage is left behind.
	meta, body, err := object_get(f.sc, "race/winner.bin", nil)
	expect_err(t, err, .None, "get winner")
	if err == .None {
		matches := 0
		for job in jobs {
			if slice.equal(body, job.data) {
				matches += 1
			}
		}
		testing.expect_value(t, matches, 1)
		testing.expect_value(t, meta.etag, md5_hex(body, context.temp_allocator))
		object_meta_destroy(&meta, context.allocator)
		object_bytes_destroy(body, context.allocator)
	}
	testing.expect_value(t, list_count(t, f.sc, ""), 1)
	testing.expect_value(t, count_stages(&f, "store/bukko-library/race"), 0)
	testing.expect_value(t, len(dir_names(fx_path(&f, "store/bukko-library/race"))), 1)
}
