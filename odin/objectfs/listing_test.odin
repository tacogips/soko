#+test
#+build darwin
package objectfs

import "core:c"
import "core:fmt"
import "core:mem"
import "core:strings"
import p "core:sys/posix"
import "base:runtime"
import "core:testing"

Walk_Denial :: struct {
	step: List_Step,
	key:  string,
	path: cstring,
	rc:   c.int,
	hit:  bool,
}

deny_walk :: proc(user: rawptr, step: List_Step, key: string) {
	h := cast(^Walk_Denial)user
	if step == h.step && key == h.key {
		h.hit = true
		h.rc = t_chmod(h.path, 0o444)
	}
}

@(test)
test_walk_denied_during_lookup :: proc(t: ^testing.T) {
	f := fixture_begin(t, "walk-denied-during-lookup")
	defer fixture_end(&f)
	expect_err(t, put_err(f.sc, "d/x", bs("x")), .None, "seed nested")
	expect_err(t, put_err(f.sc, "z", bs("z")), .None, "seed sibling")
	d := fx_cstr(&f, "store/bukko-library/d")
	b := fx_cstr(&f, "store/bukko-library")
	defer t_chmod(d, 0o755)
	defer t_chmod(b, 0o755)
	testing.expect_value(t, t_chmod(d, 0o444), c.int(0))
	probe := get_err(f.sc, "d/x")
	testing.expect_value(t, t_chmod(d, 0o755), c.int(0))
	if probe == .None do return
	expect_err(t, probe, .Access_Denied, "permission probe")

	for h in ([]Walk_Denial{{.Name, "d/x", d, 0, false},
	                       {.Directory, "d", b, 0, false}}) {
		hook := h
		f.store.fault = Fault{on_list = deny_walk, user = &hook}
		// Restrict the second walk to d so a later sibling cannot mask its error.
		prefix := "d" if h.step == .Directory else ""
		page, err := object_list(f.sc, List_Request{prefix = prefix})
		testing.expect(t, hook.hit)
		testing.expect_value(t, hook.rc, c.int(0))
		testing.expect_value(t, t_chmod(h.path, 0o755), c.int(0))
		expect_err(t, err, .Access_Denied, "walk must report denied lookup")
		testing.expect_value(t, len(page.entries), 0)
		list_page_destroy(&page, context.allocator)
		// Remove the top-level sibling before exercising the second stat.
		if h.step == .Name {
			expect_err(t, object_delete(f.sc, "z"), .None, "remove sibling")
		}
	}
}

@(test)
test_walk_stat_fault :: proc(t: ^testing.T) {
	f := fixture_begin(t, "walk-stat-fault")
	defer fixture_end(&f)
	for key in ([]string{"a", "b", "c"}) {
		expect_err(t, put_err(f.sc, key, bs("x")), .None, "seed")
	}
	for skip in 0..<3 {
		f.store.fault = Fault{point = .Stat, remaining = 1, skip = skip}
		page, err := object_list(f.sc, {})
		expect_err(t, err, .Io, "list reports stat fault")
		testing.expect_value(t, len(page.entries), 0)
		list_page_destroy(&page, context.allocator)

		f.store.fault = Fault{point = .Stat, remaining = 1, skip = skip}
		ids, ierr := object_list_ids(f.sc, "")
		expect_err(t, ierr, .Io, "ids reports stat fault")
		testing.expect_value(t, len(ids), 0)
		object_ids_destroy(ids, context.allocator)
	}
}

seed_denied_listing :: proc(f: ^Fixture) -> (path: cstring, binds: bool) {
	for key in ([]string{"a", "b", "c"}) {
		expect_err(f.t, put_err(f.sc, key, bs("x")), .None, "seed")
	}
	path = fx_cstr(f, "store/bukko-library/b")
	testing.expect_value(f.t, t_chmod(path, 0), c.int(0))
	probe := get_err(f.sc, "b")
	if probe != .None do expect_err(f.t, probe, .Access_Denied, "file permission probe")
	return path, probe == .Access_Denied
}

expect_listing :: proc(t: ^testing.T, sc: Scope, req: List_Request, keys: []string,
	omitted: int, token: string, want := Error.None, loc := #caller_location) {
	page, err := object_list(sc, req)
	defer list_page_destroy(&page, context.allocator)
	testing.expect_value(t, err, want, loc = loc)
	testing.expect_value(t, len(page.entries), len(keys), loc = loc)
	for i in 0..<min(len(keys), len(page.entries)) {
		testing.expect_value(t, page.entries[i].key, keys[i], loc = loc)
	}
	testing.expect_value(t, page.omitted, omitted, loc = loc)
	testing.expect_value(t, page.truncated, token != "", loc = loc)
	testing.expect_value(t, page.next_token, token, loc = loc)
}

@(test)
test_listing_omitted_and_strict :: proc(t: ^testing.T) {
	f := fixture_begin(t, "listing-omitted-strict")
	defer fixture_end(&f)
	path, binds := seed_denied_listing(&f)
	defer t_chmod(path, 0o644)
	if !binds do return

	expect_listing(t, f.sc, {}, {"a", "c"}, 1, "")
	expect_listing(t, f.sc, {max_keys = u32(1)}, {"a"}, 0, "a")
	expect_listing(t, f.sc, {max_keys = u32(1), continuation_token = "a"}, {}, 1, "b")
	expect_listing(t, f.sc, {max_keys = u32(1), continuation_token = "b"}, {"c"}, 0, "")
	expect_listing(t, f.sc, {strict = true}, {}, 0, "", .Access_Denied)
	expect_listing(t, f.sc, {strict = true, max_keys = u32(0)}, {}, 0, "")
	expect_listing(t, f.sc, {strict = true, max_keys = u32(1)}, {"a"}, 0, "a")
	expect_listing(t, f.sc, {strict = true, max_keys = u32(1), continuation_token = "a"}, {}, 0, "", .Access_Denied)

	allocator := context.allocator
	prefix := ""
	legacy, legacy_err := object_list_ids(f.sc, prefix, allocator)
	defer object_ids_destroy(legacy, allocator)
	expect_err(t, legacy_err, .None, "legacy list")
	testing.expect_value(t, len(legacy), 2)
	count := 7
	ids, err := object_list_ids(f.sc, "", allocator, omitted = &count)
	defer object_ids_destroy(ids, allocator)
	expect_err(t, err, .None, "counting list")
	testing.expect_value(t, len(ids), 2)
	testing.expect_value(t, count, 1)
	count = 7
	strict, strict_err := object_list_ids(f.sc, "", allocator, strict = true, omitted = &count)
	defer object_ids_destroy(strict, allocator)
	expect_err(t, strict_err, .Access_Denied, "strict list")
	testing.expect_value(t, len(strict), 0)
	testing.expect_value(t, count, 0)
}

@(test)
test_listing_omitted_across_pages :: proc(t: ^testing.T) {
	f := fixture_begin(t, "listing-omitted-pages")
	defer fixture_end(&f)
	expect_err(t, put_err(f.sc, "0000", bs("x")), .None, "seed bucket")
	for i in 1..=1000 {
		testing.expect(t, write_plain(fx_path(&f, fmt.tprintf("store/%s/%04d", BUCKET, i)), bs("x")))
	}
	first := fx_cstr(&f, "store/bukko-library/0000")
	last := fx_cstr(&f, "store/bukko-library/1000")
	defer t_chmod(first, 0o644)
	defer t_chmod(last, 0o644)
	testing.expect_value(t, t_chmod(first, 0), c.int(0))
	testing.expect_value(t, t_chmod(last, 0), c.int(0))
	probe := get_err(f.sc, "0000")
	if probe == .None do return
	expect_err(t, probe, .Access_Denied, "permission probe")
	n := 7
	a := context.allocator
	ids, err := object_list_ids(f.sc, "", a, omitted = &n)
	defer object_ids_destroy(ids, a)
	expect_err(t, err, .None, "drain")
	testing.expect_value(t, len(ids), 999)
	testing.expect_value(t, n, 2)
}

List_Change :: struct {
	step: List_Step,
	key: string,
	path, target: cstring,
	directory: bool,
	rc: c.int,
	hit: bool,
}

change_listing :: proc(user: rawptr, step: List_Step, key: string) {
	h := cast(^List_Change)user
	if h.step != step || h.key != key do return
	h.hit = true
	if h.directory {
		h.rc = c.int(p.rmdir(h.path))
	} else {
		h.rc = c.int(p.unlink(h.path))
	}
	if h.rc == 0 && h.target != nil {
		h.rc = t_symlink(h.target, h.path)
	}
}

@(test)
test_listing_vanishing_names_and_token :: proc(t: ^testing.T) {
	f := fixture_begin(t, "listing-vanishing")
	defer fixture_end(&f)
	expect_err(t, put_err(f.sc, "z", bs("z")), .None, "seed survivor")
	for step in ([]List_Step{.Name, .Directory, .Page}) {
		h := List_Change{step = step, key = "a", path = fx_cstr(&f, "store/bukko-library/a")}
		req := List_Request{}
		if step == .Directory {
			testing.expect(t, mkdirs(f.base, fx_rel(&f, "store/bukko-library/a")))
			h.directory = true
		} else {
			expect_err(t, put_err(f.sc, "a", bs("a")), .None, "seed vanished")
		}
		if step == .Page {
			h.key = ""
			req.max_keys = u32(1)
		}
		f.store.fault = Fault{on_list = change_listing, user = &h}
		if step == .Page {
			expect_listing(t, f.sc, req, {}, 0, "a")
		} else {
			expect_listing(t, f.sc, req, {"z"}, 0, "")
		}
		f.store.fault = {}
		testing.expect(t, h.hit)
		testing.expect_value(t, h.rc, c.int(0))
		expect_listing(t, f.sc, {continuation_token = "a"}, {"z"}, 0, "")
	}
}

@(test)
test_listing_replaced_by_link :: proc(t: ^testing.T) {
	f := fixture_begin(t, "listing-replaced-link")
	defer fixture_end(&f)
	expect_err(t, put_err(f.sc, "z", bs("z")), .None, "seed survivor")
	expect_err(t, put_err(f.sc, "target/x", bs("x")), .None, "seed target")
	h := List_Change{step = .Directory, key = "a", directory = true,
		path = fx_cstr(&f, "store/bukko-library/a"), target = "target"}
	testing.expect(t, mkdirs(f.base, fx_rel(&f, "store/bukko-library/a")))
	f.store.fault = Fault{on_list = change_listing, user = &h}
	expect_listing(t, f.sc, {}, {"target/x", "z"}, 0, "")
	testing.expect(t, h.hit)
	testing.expect_value(t, h.rc, c.int(0))
	testing.expect_value(t, c.int(p.unlink(h.path)), c.int(0))
	for strict in ([]bool{false, true}) {
		expect_err(t, put_err(f.sc, "a", bs("a")), .None, "seed replaced")
		h.step, h.key, h.directory, h.target, h.hit = .Page, "", false, "z", false
		if strict {
			expect_listing(t, f.sc, {strict = true}, {}, 0, "", .Access_Denied)
		} else {
			expect_listing(t, f.sc, {}, {"target/x", "z"}, 1, "")
		}
		testing.expect(t, h.hit)
		testing.expect_value(t, h.rc, c.int(0))
		testing.expect_value(t, c.int(p.unlink(h.path)), c.int(0))
	}
}

@(test)
test_page_bounds_exhaustive :: proc(t: ^testing.T) {
	keys := [?]string{"b", "d", "f", "h", "j", "l", "n", "p", "r"}
	cursors := [?]string{"", "a", "b", "c", "d", "e", "f", "g", "h", "i",
		"j", "k", "l", "m", "n", "o", "p", "q", "r", "s"}
	for count in 0..=len(keys) {
		for cursor in cursors {
			for limit in -1..=11 {
				first := 0
				for key in keys[:count] {
					if strings.compare(key, cursor) > 0 do break
					first += 1
				}
				last := min(first + limit, count)
				more := last < count
				if limit <= 0 do first, last, more = 0, 0, false
				lo, hi, truncated := page_bounds(keys[:count], cursor, limit)
				testing.expectf(t, lo == first && hi == last && truncated == more,
					"count %d cursor %q limit %d: got (%d, %d, %v), expected (%d, %d, %v)",
					count, cursor, limit, lo, hi, truncated, first, last, more)
			}
		}
	}
}

@(test)
test_listing_denied_allocation_sweep :: proc(t: ^testing.T) {
	f := fixture_begin(t, "listing-denied-alloc")
	defer fixture_end(&f)
	path, binds := seed_denied_listing(&f)
	defer t_chmod(path, 0o644)
	if !binds do return
	for strict in ([]bool{false, true}) {
		for n in 1..=128 {
			tr: mem.Tracking_Allocator
			backing := probe_begin(&tr)
			fa := Fail_Alloc{backing = backing, fail_at = n}
			al := runtime.Allocator{procedure = fail_alloc_proc, data = &fa}
			page, err := object_list(f.sc, {strict = strict}, al)
			want := Error.Access_Denied if strict else Error.None
			if fa.failed {
				want = .Out_Of_Memory
			}
			expect_err(t, err, want, "denied allocation sweep")
			if want == .None {
				testing.expect_value(t, page.omitted, 1)
			} else {
				testing.expect_value(t, len(page.entries), 0)
			}
			list_page_destroy(&page, al)
			probe_end(t, &tr, "denied allocation sweep")
			if !fa.failed do break
			testing.expect(t, n < 128)
		}
	}
}
