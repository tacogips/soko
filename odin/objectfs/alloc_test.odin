#+test
#+build darwin
package objectfs

// Allocation tests. Every public call takes its allocator explicitly and uses it for scratch
// buffers as well as results, so a tracking allocator passed to the call sees all of the call's
// memory. Each test asserts that nothing is live once the results have been destroyed, that no
// pointer was freed twice or through the wrong allocator, and that transfer memory stays bounded.
// The Store itself is allocated with the test's default allocator and is not part of the probe.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:testing"

probe_begin :: proc(tr: ^mem.Tracking_Allocator) -> runtime.Allocator {
	mem.tracking_allocator_init(tr, context.allocator)
	return mem.tracking_allocator(tr)
}

probe_end :: proc(t: ^testing.T, tr: ^mem.Tracking_Allocator, what: string, loc := #caller_location) {
	testing.expectf(t, len(tr.allocation_map) == 0, "%s: %d allocation(s) still live", what, len(tr.allocation_map), loc = loc)
	testing.expectf(t, len(tr.bad_free_array) == 0, "%s: %d bad free(s)", what, len(tr.bad_free_array), loc = loc)
	mem.tracking_allocator_destroy(tr)
}

// Scratch for one call is at most a few transfer buffers (stream buffer, ETag buffer).
PEAK_LIMIT :: i64(4 * TRANSFER_CHUNK)

expect_peak_bounded :: proc(t: ^testing.T, tr: ^mem.Tracking_Allocator, what: string, loc := #caller_location) {
	peak := i64(tr.peak_memory_allocated)
	testing.expectf(t, peak <= PEAK_LIMIT, "%s: peak %d bytes exceeds the %d byte transfer bound", what, peak, PEAK_LIMIT, loc = loc)
}

@(test)
test_alloc_every_result_is_released_with_its_own_allocator :: proc(t: ^testing.T) {
	f := fixture_begin(t, "alloc-lifecycle")
	defer fixture_end(&f)
	data := pattern(150000, 2)
	testing.expect(t, write_plain(fx_path(&f, "io/src.bin"), data))

	tr: mem.Tracking_Allocator
	al := probe_begin(&tr)

	r1, e1 := object_put_bytes(f.sc, "a/b.txt", data, "text/plain", al)
	expect_err(t, e1, .None, "put bytes")
	put_result_destroy(&r1, al)
	r2, e2 := object_put_file(f.sc, "a/c.txt", f.io, "src.bin", "", al)
	expect_err(t, e2, .None, "put file")
	put_result_destroy(&r2, al)

	hm, found, he := object_head(f.sc, "a/b.txt", al)
	expect_err(t, he, .None, "head")
	testing.expect(t, found)
	object_meta_destroy(&hm, al)

	gm, body, ge := object_get(f.sc, "a/b.txt", nil, al)
	expect_err(t, ge, .None, "get")
	testing.expect_value(t, len(body), len(data))
	object_meta_destroy(&gm, al)
	object_bytes_destroy(body, al)

	rm, rbody, re := object_get(f.sc, "a/b.txt", Range{5, 100000}, al)
	expect_err(t, re, .None, "get range")
	testing.expect_value(t, len(rbody), 99996)
	object_meta_destroy(&rm, al)
	object_bytes_destroy(rbody, al)

	empty_m, empty_body, empty_err := object_get(f.sc, "a/b.txt", Range{0, 0}, al)
	expect_err(t, empty_err, .None, "get one byte")
	object_meta_destroy(&empty_m, al)
	object_bytes_destroy(empty_body, al)

	cl := Collect {
		data = make([dynamic]u8, context.temp_allocator),
	}
	sm, se := object_stream(f.sc, "a/b.txt", Range{0, 70000}, collect_sink, &cl, al)
	expect_err(t, se, .None, "stream")
	object_meta_destroy(&sm, al)

	page, le := object_list(f.sc, List_Request{max_keys = u32(1)}, al)
	expect_err(t, le, .None, "list")
	testing.expect(t, page.truncated)
	list_page_destroy(&page, al)
	ids, ie := object_list_ids(f.sc, "", al)
	expect_err(t, ie, .None, "list ids")
	testing.expect_value(t, len(ids), 2)
	object_ids_destroy(ids, al)

	em, ee := object_export(f.sc, "a/b.txt", Range{1, 10}, f.io, "out/x.bin", al)
	expect_err(t, ee, .None, "export")
	object_meta_destroy(&em, al)

	// Absent and invalid requests allocate nothing that outlives them.
	_, absent_body, absent_err := object_get(f.sc, "a/missing", nil, al)
	expect_err(t, absent_err, .Not_Found, "absent get")
	testing.expect(t, absent_body == nil)
	_, _, rerr := object_get(f.sc, "a/b.txt", Range{150000, 150001}, al)
	expect_err(t, rerr, .Range_Not_Satisfiable, "range")
	_, ierr := object_put_bytes(f.sc, "../x", data, "", al)
	expect_err(t, ierr, .Invalid_Input, "invalid key")
	_, absent_found, absent_herr := object_head(f.sc, "nothing/here", al)
	testing.expect(t, !absent_found)
	expect_err(t, absent_herr, .None, "absent head")

	probe_end(t, &tr, "lifecycle")
}

Fault_Op :: enum {
	Put_Bytes,
	Put_File,
	Export,
	Get,
	Stream,
	List,
	Head,
}

@(test)
test_alloc_injected_failures_release_everything_and_keep_old_bytes :: proc(t: ^testing.T) {
	f := fixture_begin(t, "alloc-faults")
	defer fixture_end(&f)
	fresh := pattern(100000, 5)
	old := pattern(777, 1)
	testing.expect(t, write_plain(fx_path(&f, "io/src.bin"), fresh))
	testing.expect(t, write_plain(fx_path(&f, "io/existing.bin"), old))
	expect_err(t, put_err(f.sc, "keep/me.bin", old), .None, "seed")

	cur_obj := old // what the object must hold
	cur_exp := old // what io/existing.bin must hold

	tr: mem.Tracking_Allocator
	al := probe_begin(&tr)
	for point in ([]Fault_Point{.Write, .Read, .Sync, .Close, .Rename}) {
		for op in Fault_Op {
			f.store.fault = Fault {
				point     = point,
				remaining = 1,
			}
			err: Error
			switch op {
			case .Put_Bytes:
				res, e := object_put_bytes(f.sc, "keep/me.bin", fresh, "", al)
				err = e
				if e == .None {
					put_result_destroy(&res, al)
					cur_obj = fresh
				}
			case .Put_File:
				res, e := object_put_file(f.sc, "keep/me.bin", f.io, "src.bin", "", al)
				err = e
				if e == .None {
					put_result_destroy(&res, al)
					cur_obj = fresh
				}
			case .Export:
				m, e := object_export(f.sc, "keep/me.bin", nil, f.io, "existing.bin", al)
				err = e
				if e == .None {
					object_meta_destroy(&m, al)
					cur_exp = cur_obj
				}
			case .Get:
				m, body, e := object_get(f.sc, "keep/me.bin", nil, al)
				err = e
				if e == .None {
					object_meta_destroy(&m, al)
					object_bytes_destroy(body, al)
				}
			case .Stream:
				cl := Collect {
					data = make([dynamic]u8, context.temp_allocator),
				}
				m, e := object_stream(f.sc, "keep/me.bin", nil, collect_sink, &cl, al)
				err = e
				if e == .None {
					object_meta_destroy(&m, al)
				}
			case .List:
				page, e := object_list(f.sc, List_Request{}, al)
				err = e
				if e == .None {
					list_page_destroy(&page, al)
				}
			case .Head:
				m, found, e := object_head(f.sc, "keep/me.bin", al)
				err = e
				if found {
					object_meta_destroy(&m, al)
				}
			}
			f.store.fault = {}

			// Whatever happened, the committed bytes are exactly the last successful write and no
			// stage of this operation is left behind.
			obj_ok := expect_get(t, f.sc, "keep/me.bin", cur_obj)
			exp_ok := file_equals(fx_path(&f, "io/existing.bin"), cur_exp)
			stages := count_stages(&f, "store/bukko-library/keep") + count_stages(&f, "io")
			testing.expectf(t, obj_ok && exp_ok && stages == 0, "fault %v during %v (err=%v): object ok=%v, export ok=%v, stages=%d", point, op, err, obj_ok, exp_ok, stages)
		}
	}

	// A failed cleanup is reported distinctly, the old bytes survive, and nothing leaks.
	f.store.fault = Fault {
		point        = .Rename,
		remaining    = 1,
		deny_cleanup = 1,
	}
	primary: Error
	_, cerr := object_put_bytes(f.sc, "keep/me.bin", fresh, "", al, &primary)
	f.store.fault = {}
	expect_err(t, cerr, .Cleanup_Failed, "cleanup denied")
	testing.expect_value(t, primary, Error.Io)
	probe_end(t, &tr, "injected failures")
	expect_get(t, f.sc, "keep/me.bin", cur_obj)
	testing.expect_value(t, count_stages(&f, "store/bukko-library/keep"), 1) // reported, hidden from listings
	testing.expect_value(t, list_count(t, f.sc, ""), 1)
}

@(test)
test_alloc_transfer_memory_is_bounded_for_multi_megabyte_objects :: proc(t: ^testing.T) {
	f := fixture_begin(t, "alloc-bounded")
	defer fixture_end(&f)
	big := pattern(3 * 1024 * 1024 + 17, 8) // below the 4 MiB MD5 limit: the ETag hashes every byte
	expect_err(t, put_err(f.sc, "big/obj.bin", big), .None, "seed")
	testing.expect(t, write_plain(fx_path(&f, "io/big.bin"), big))

	{
		tr: mem.Tracking_Allocator
		al := probe_begin(&tr)
		cl := Collect {
			data = make([dynamic]u8, context.temp_allocator),
		}
		m, err := object_stream(f.sc, "big/obj.bin", nil, collect_sink, &cl, al)
		expect_err(t, err, .None, "stream")
		testing.expect_value(t, len(cl.data), len(big))
		testing.expect(t, cl.max_chunk <= TRANSFER_CHUNK)
		object_meta_destroy(&m, al)
		expect_peak_bounded(t, &tr, "stream")
		probe_end(t, &tr, "stream")
	}
	{
		tr: mem.Tracking_Allocator
		al := probe_begin(&tr)
		res, err := object_put_file(f.sc, "big/copy.bin", f.io, "big.bin", "", al)
		expect_err(t, err, .None, "put file")
		testing.expect_value(t, res.size, u64(len(big)))
		put_result_destroy(&res, al)
		expect_peak_bounded(t, &tr, "put_file")
		probe_end(t, &tr, "put_file")
	}
	{
		tr: mem.Tracking_Allocator
		al := probe_begin(&tr)
		m, err := object_export(f.sc, "big/obj.bin", nil, f.io, "exported/big.bin", al)
		expect_err(t, err, .None, "export")
		object_meta_destroy(&m, al)
		expect_peak_bounded(t, &tr, "export")
		probe_end(t, &tr, "export")
		testing.expect(t, file_equals(fx_path(&f, "io/exported/big.bin"), big))
	}
	{
		tr: mem.Tracking_Allocator
		al := probe_begin(&tr)
		res, err := object_put_bytes(f.sc, "big/bytes.bin", big, "", al)
		expect_err(t, err, .None, "put bytes")
		put_result_destroy(&res, al)
		expect_peak_bounded(t, &tr, "put_bytes") // the caller's slice is never copied
		probe_end(t, &tr, "put_bytes")
	}
	{
		tr: mem.Tracking_Allocator
		al := probe_begin(&tr)
		m, found, err := object_head(f.sc, "big/obj.bin", al)
		expect_err(t, err, .None, "head")
		testing.expect(t, found)
		object_meta_destroy(&m, al)
		expect_peak_bounded(t, &tr, "head")
		probe_end(t, &tr, "head")
	}
	testing.expect_value(t, count_stages(&f, "store/bukko-library/big"), 0)
	testing.expect_value(t, count_stages(&f, "io"), 0)
}

// The default macOS descriptor limit is 256. A leak of even one descriptor per operation
// would exhaust it long before the loop ends and surface as an I/O error.
@(test)
test_alloc_repeated_operations_leak_neither_memory_nor_descriptors :: proc(t: ^testing.T) {
	f := fixture_begin(t, "alloc-repeat")
	defer fixture_end(&f)
	data := pattern(5000, 3)
	testing.expect(t, write_plain(fx_path(&f, "io/src.bin"), data))

	tr: mem.Tracking_Allocator
	al := probe_begin(&tr)
	failures := 0
	for i in 0 ..< 400 {
		key := fmt.tprintf("loop/k%d.bin", i % 7)
		res, perr := object_put_bytes(f.sc, key, data, "", al)
		if perr != .None {
			failures += 1
		} else {
			put_result_destroy(&res, al)
		}
		fres, ferr := object_put_file(f.sc, key, f.io, "src.bin", "", al)
		if ferr != .None {
			failures += 1
		} else {
			put_result_destroy(&fres, al)
		}
		hm, found, herr := object_head(f.sc, key, al)
		if herr != .None || !found {
			failures += 1
		} else {
			object_meta_destroy(&hm, al)
		}
		gm, body, gerr := object_get(f.sc, key, Range{10, 20}, al)
		if gerr != .None || len(body) != 11 {
			failures += 1
		} else {
			object_meta_destroy(&gm, al)
			object_bytes_destroy(body, al)
		}
		em, eerr := object_export(f.sc, key, nil, f.io, "exported.bin", al)
		if eerr != .None {
			failures += 1
		} else {
			object_meta_destroy(&em, al)
		}
		page, lerr := object_list(f.sc, List_Request{prefix = "loop/", max_keys = u32(3)}, al)
		if lerr != .None {
			failures += 1
		} else {
			list_page_destroy(&page, al)
		}
		if object_delete(f.sc, key) != .None {
			failures += 1
		}

		// Expected failures, which must release everything too.
		if get_err_with(f.sc, "loop/absent", al) != .Not_Found {
			failures += 1
		}
		_, _, rerr := object_get(f.sc, key, Range{9, 1}, al)
		if rerr != .Not_Found && rerr != .Range_Not_Satisfiable {
			failures += 1
		}
		_, ierr := object_put_bytes(f.sc, "bad//key", data, "", al)
		if ierr != .Invalid_Input {
			failures += 1
		}
		_, xerr := object_put_file(f.sc, key, f.io, "missing.bin", "", al)
		if xerr != .Not_Found {
			failures += 1
		}
		if i % 10 == 0 {
			f.store.fault = Fault {
				point     = .Rename,
				remaining = 1,
			}
			_, ferr2 := object_put_bytes(f.sc, key, data, "", al)
			f.store.fault = {}
			if ferr2 != .Io {
				failures += 1
			}
		}
	}
	testing.expect_value(t, failures, 0)
	testing.expect_value(t, count_stages(&f, "store/bukko-library/loop"), 0)
	probe_end(t, &tr, "repeated operations")
}

get_err_with :: proc(sc: Scope, key: string, al: runtime.Allocator) -> Error {
	meta, body, err := object_get(sc, key, nil, al)
	if err == .None {
		object_meta_destroy(&meta, al)
		object_bytes_destroy(body, al)
	}
	return err
}
