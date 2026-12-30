#+test
#+build darwin
package objectfs

// Boundary tests: digest vectors beyond one block, 64 KiB chunk edges, name-length limits,
// cursor and page-size edges, a directory swapped under an open operation, and import sources
// that change while being copied. Fixtures are `objectfs-fixtures/<name>` below RAVEN_OUTPUT_DIR; every name
// here is unique so the parallel test runner never shares a tree.

import "core:c"
import "core:fmt"
import "core:strings"
import "core:testing"

foreign import blibc "system:System.framework"

@(default_calling_convention = "c")
foreign blibc {
	@(link_name = "truncate")
	b_truncate :: proc(path: cstring, length: i64) -> c.int ---
}

B_O_APPEND :: c.int(0x0008)

// Sorted entry names of a directory (without "." and ".."), or nil when it cannot be opened.
dir_names :: proc(path: string) -> []string {
	d, e := trusted_dir_open(path)
	if e != .None {
		return nil
	}
	defer trusted_dir_close(&d)
	nc := Names_Ctx {
		names     = make([dynamic]string, context.temp_allocator),
		allocator = context.temp_allocator,
	}
	each_entry(d.fd, &nc, collect_name)
	sort_strings(nc.names[:])
	return nc.names[:]
}

rep :: proc(s: string, n: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< n {
		strings.write_string(&b, s)
	}
	return strings.to_string(b)
}

join_slash :: proc(parts: []string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for p, i in parts {
		if i > 0 {
			strings.write_byte(&b, '/')
		}
		strings.write_string(&b, p)
	}
	return strings.to_string(b)
}

// ---------------------------------------------------------------------------------------
// Digest vectors that cross block boundaries
// ---------------------------------------------------------------------------------------

@(test)
test_boundary_digest_vectors_beyond_one_block :: proc(t: ^testing.T) {
	a := context.temp_allocator
	million := make([]u8, 1_000_000, a)
	for i in 0 ..< len(million) {
		million[i] = 'a'
	}
	// RFC 1321 suite and the FIPS 180-4 long messages.
	testing.expect_value(t, md5_hex(million, a), "7707d6ae4e027c70eea2a935c2296f21")
	testing.expect_value(t, sha256_hex(million, a), "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
	testing.expect_value(t, md5_hex(bs("a"), a), "0cc175b9c0f1b6a831c399e269772661")
	testing.expect_value(t, md5_hex(bs("abcdefghijklmnopqrstuvwxyz"), a), "c3fcd3d76192e4007dfb496cca67e13b")
	testing.expect_value(t, md5_hex(bs("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"), a), "d174ab98d277d9f5a5611c2c9f419d9f")
	testing.expect_value(t, sha256_hex(bs("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"), a), "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
	testing.expect_value(t, hex_lower([]u8{0x00, 0x0f, 0x10, 0xff, 0xab}, a), "000f10ffab")
	testing.expect_value(t, hex_lower(nil, a), "")
}

// ---------------------------------------------------------------------------------------
// 64 KiB chunk edges: byte put, file put, get, stream, export and ranges agree
// ---------------------------------------------------------------------------------------

@(test)
test_boundary_chunk_edge_sizes_agree_across_paths :: proc(t: ^testing.T) {
	f := fixture_begin(t, "chunk-edges")
	defer fixture_end(&f)

	for n in ([]int{0, 1, 65535, 65536, 65537, 131071, 131072, 131073}) {
		data := pattern(n, n % 97)
		want_sha := sha256_hex(data, context.temp_allocator)
		want_md5 := md5_hex(data, context.temp_allocator)
		bkey := fmt.tprintf("edge/bytes-%d.bin", n)
		fkey := fmt.tprintf("edge/file-%d.bin", n)
		src := fmt.tprintf("src-%d.bin", n)
		testing.expect(t, write_plain(fx_path(&f, fmt.tprintf("io/%s", src)), data))

		r1, e1 := object_put_bytes(f.sc, bkey, data, "")
		expect_err(t, e1, .None, fmt.tprintf("put bytes %d", n))
		r2, e2 := object_put_file(f.sc, fkey, f.io, src, "")
		expect_err(t, e2, .None, fmt.tprintf("put file %d", n))
		if e1 == .None {
			testing.expect_value(t, r1.size, u64(n))
			testing.expect_value(t, r1.sha256, want_sha)
			testing.expect_value(t, r1.etag, want_md5)
			put_result_destroy(&r1, context.allocator)
		}
		if e2 == .None {
			testing.expect_value(t, r2.size, u64(n))
			testing.expect_value(t, r2.sha256, want_sha)
			testing.expect_value(t, r2.etag, want_md5)
			put_result_destroy(&r2, context.allocator)
		}
		for key in ([]string{bkey, fkey}) {
			expect_get(t, f.sc, key, data)
			head, found, herr := object_head(f.sc, key)
			expect_err(t, herr, .None, "head")
			testing.expect(t, found)
			testing.expect_value(t, head.size, u64(n))
			testing.expect_value(t, head.etag, want_md5)
			if found {
				m := head
				object_meta_destroy(&m, context.allocator)
			}

			cl := Collect {
				data = make([dynamic]u8, context.temp_allocator),
			}
			sm, serr := object_stream(f.sc, key, nil, collect_sink, &cl)
			expect_err(t, serr, .None, "stream")
			testing.expect_value(t, string(cl.data[:]), string(data))
			testing.expectf(t, cl.max_chunk <= TRANSFER_CHUNK, "size %d: chunk of %d bytes exceeds the transfer bound", n, cl.max_chunk)
			if serr == .None {
				object_meta_destroy(&sm, context.allocator)
			}

			dest := fmt.tprintf("out-%d-%d.bin", n, len(key))
			em, eerr := object_export(f.sc, key, nil, f.io, dest)
			expect_err(t, eerr, .None, "export")
			testing.expect(t, file_equals(fx_path(&f, fmt.tprintf("io/%s", dest)), data))
			if eerr == .None {
				object_meta_destroy(&em, context.allocator)
			}
		}
	}
	testing.expect_value(t, count_stages(&f, "io"), 0)
	testing.expect_value(t, count_stages(&f, "store/bukko-library/edge"), 0)
}

@(test)
test_boundary_ranges_across_chunk_edges :: proc(t: ^testing.T) {
	f := fixture_begin(t, "chunk-ranges")
	defer fixture_end(&f)

	data := pattern(131073, 9)
	expect_err(t, put_err(f.sc, "edge/ranges.bin", data), .None, "put")
	cases := [?][2]u64 {
		{0, 0},
		{0, 65535},
		{65535, 65536},
		{65536, 131071},
		{131072, 131072},
		{131071, max(u64)},
		{65535, max(u64)},
		{1, 131072},
		{131072, 1 << 40},
		{0, max(u64)},
	}
	for rg, i in cases {
		lo := rg[0]
		hi := int(min(rg[1], u64(len(data) - 1))) + 1
		want := data[int(lo):hi]
		tag := fmt.tprintf("[%d,%d]", rg[0], rg[1])

		meta, body, err := object_get(f.sc, "edge/ranges.bin", Range{rg[0], rg[1]})
		expect_err(t, err, .None, fmt.tprintf("get %s", tag))
		if err == .None {
			testing.expect_value(t, string(body), string(want))
			testing.expect_value(t, meta.size, u64(len(data)))
			object_meta_destroy(&meta, context.allocator)
			object_bytes_destroy(body, context.allocator)
		}

		cl := Collect {
			data = make([dynamic]u8, context.temp_allocator),
		}
		sm, serr := object_stream(f.sc, "edge/ranges.bin", Range{rg[0], rg[1]}, collect_sink, &cl)
		expect_err(t, serr, .None, fmt.tprintf("stream %s", tag))
		testing.expect_value(t, string(cl.data[:]), string(want))
		testing.expect(t, cl.max_chunk <= TRANSFER_CHUNK)
		if serr == .None {
			object_meta_destroy(&sm, context.allocator)
		}

		dest := fmt.tprintf("range-%d.bin", i)
		em, eerr := object_export(f.sc, "edge/ranges.bin", Range{rg[0], rg[1]}, f.io, dest)
		expect_err(t, eerr, .None, fmt.tprintf("export %s", tag))
		testing.expect(t, file_equals(fx_path(&f, fmt.tprintf("io/%s", dest)), want))
		if eerr == .None {
			testing.expect_value(t, em.size, u64(len(data))) // the export reports the source identity
			object_meta_destroy(&em, context.allocator)
		}
	}
	// The last unsatisfiable start: exactly at EOF, and reversed bounds at the ends.
	for rg in ([][2]u64{{131073, 131073}, {131073, max(u64)}, {131072, 131071}, {max(u64), max(u64)}, {1, 0}}) {
		expect_err(t, get_range_err(f.sc, "edge/ranges.bin", rg[0], rg[1]), .Range_Not_Satisfiable, fmt.tprintf("[%d,%d]", rg[0], rg[1]))
	}
	testing.expect_value(t, count_stages(&f, "io"), 0)
}

get_range_err :: proc(sc: Scope, key: string, a, b: u64) -> Error {
	meta, body, err := object_get(sc, key, Range{a, b})
	if err == .None {
		object_meta_destroy(&meta, context.allocator)
		object_bytes_destroy(body, context.allocator)
	}
	return err
}

// ---------------------------------------------------------------------------------------
// Name length limits
// ---------------------------------------------------------------------------------------

@(test)
test_boundary_key_length_limits_at_the_store :: proc(t: ^testing.T) {
	f := fixture_begin(t, "key-limits")
	defer fixture_end(&f)

	seg := rep("a", 200)
	mb := rep("\xc3\xa9", 100) // 200 bytes of two-byte characters
	ascii_ok := join_slash([]string{seg, seg, seg, seg, rep("a", 220)})
	ascii_long := join_slash([]string{seg, seg, seg, seg, rep("a", 221)})
	multi_ok := join_slash([]string{mb, mb, mb, mb, strings.concatenate([]string{mb, rep("x", 20)}, context.temp_allocator)})
	multi_long := join_slash([]string{mb, mb, mb, mb, strings.concatenate([]string{mb, rep("x", 21)}, context.temp_allocator)})
	testing.expect_value(t, len(ascii_ok), 1024)
	testing.expect_value(t, len(ascii_long), 1025)
	testing.expect_value(t, len(multi_ok), 1024)
	testing.expect_value(t, len(multi_long), 1025)

	for key in ([]string{ascii_ok, multi_ok}) {
		data := pattern(321, len(key))
		res, err := object_put_bytes(f.sc, key, data, "")
		expect_err(t, err, .None, "put at the 1024 byte limit")
		if err == .None {
			testing.expect_value(t, res.id.key, key)
			put_result_destroy(&res, context.allocator)
		}
		expect_get(t, f.sc, key, data)
		testing.expect_value(t, list_count(t, f.sc, ""), 1)
		expect_err(t, object_delete(f.sc, key), .None, "delete at the limit")
		expect_err(t, get_err(f.sc, key), .Not_Found, "get after delete")
	}

	// 1025 bytes are refused by every operation and nothing is created.
	for key in ([]string{ascii_long, multi_long}) {
		expect_err(t, put_err(f.sc, key, bs("x")), .Invalid_Input, "put 1025")
		expect_err(t, get_err(f.sc, key), .Invalid_Input, "get 1025")
		expect_err(t, object_delete(f.sc, key), .Invalid_Input, "delete 1025")
		_, found, herr := object_head(f.sc, key)
		testing.expect(t, !found)
		expect_err(t, herr, .Invalid_Input, "head 1025")
	}
	// Both limit keys were created and then deleted; the 1025-byte ones must leave no new entries.
	before := len(dir_names(fx_path(&f, "store/bukko-library")))
	testing.expect_value(t, before, 2) // the two first segments left over from the 1024 byte keys

	// Directory-entry names are limited by the filesystem (255 bytes on APFS), which the store
	// reports as invalid input rather than as absence or a generic I/O failure.
	name255 := rep("n", 255)
	name256 := rep("n", 256)
	expect_err(t, put_err(f.sc, name255, bs("ok")), .None, "put 255 byte name")
	expect_get(t, f.sc, name255, bs("ok"))
	expect_err(t, put_err(f.sc, name256, bs("x")), .Invalid_Input, "put 256 byte name")
	expect_err(t, get_err(f.sc, name256), .Invalid_Input, "get 256 byte name")
	expect_err(t, object_delete(f.sc, name256), .Invalid_Input, "delete 256 byte name")
	deep := join_slash([]string{name256, "f"})
	expect_err(t, put_err(f.sc, deep, bs("x")), .Invalid_Input, "put below a 256 byte directory")
	expect_err(t, get_err(f.sc, deep), .Invalid_Input, "get below a 256 byte directory")
	testing.expect_value(t, count_stages(&f, "store/bukko-library"), 0)
	testing.expect_value(t, len(dir_names(fx_path(&f, "store/bukko-library"))), before + 1)
}

// ---------------------------------------------------------------------------------------
// Listing: page-size edges, cursor precedence, foreign entries
// ---------------------------------------------------------------------------------------

seed_plain_keys :: proc(f: ^Fixture, dir_rel: string, n: int) {
	testing.expect(f.t, mkdirs(f.base, fx_rel(f, fmt.tprintf("store/bukko-library/%s", dir_rel))))
	for i in 0 ..< n {
		testing.expect(f.t, write_plain(fx_path(f, fmt.tprintf("store/bukko-library/%s/%04d.txt", dir_rel, i)), bs("x")))
	}
}

list_keys :: proc(t: ^testing.T, sc: Scope, req: List_Request, loc := #caller_location) -> (keys: []string, truncated: bool, token: string) {
	page, err := object_list(sc, req)
	expect_err(t, err, .None, "list", loc)
	out := make([dynamic]string, context.temp_allocator)
	for e in page.entries {
		append(&out, strings.clone(e.key, context.temp_allocator))
	}
	truncated = page.truncated
	token = strings.clone(page.next_token, context.temp_allocator)
	list_page_destroy(&page, context.allocator)
	return out[:], truncated, token
}

@(test)
test_boundary_page_size_edges_999_1000_1001 :: proc(t: ^testing.T) {
	for n in ([]int{999, 1000, 1001}) {
		f := fixture_begin(t, fmt.tprintf("page-edge-%d", n))
		seed_plain_keys(&f, "p", n)

		keys, truncated, token := list_keys(t, f.sc, List_Request{prefix = "p/"})
		testing.expect_value(t, len(keys), min(n, 1000))
		testing.expect_value(t, truncated, n > 1000)
		if n > 1000 {
			testing.expect_value(t, token, "p/0999.txt")
			tail, ttrunc, ttoken := list_keys(t, f.sc, List_Request{prefix = "p/", continuation_token = token})
			testing.expect_value(t, len(tail), n - 1000)
			testing.expect(t, !ttrunc && ttoken == "")
			if len(tail) == 1 {
				testing.expect_value(t, tail[0], "p/1000.txt")
			}
		} else {
			testing.expect_value(t, token, "") // a terminal page carries no token
		}

		// A request above the cap is clamped; zero is an empty terminal page; one advances by one.
		big, btrunc, _ := list_keys(t, f.sc, List_Request{prefix = "p/", max_keys = max(u32)})
		testing.expect_value(t, len(big), min(n, 1000))
		testing.expect_value(t, btrunc, n > 1000)
		zero, ztrunc, ztoken := list_keys(t, f.sc, List_Request{prefix = "p/", max_keys = u32(0)})
		testing.expect(t, len(zero) == 0 && !ztrunc && ztoken == "")
		one, otrunc, otoken := list_keys(t, f.sc, List_Request{prefix = "p/", max_keys = u32(1)})
		testing.expect(t, len(one) == 1 && otrunc && otoken == "p/0000.txt")
		fixture_end(&f)
	}
}

@(test)
test_boundary_cursor_precedence_and_prefix_edges :: proc(t: ^testing.T) {
	f := fixture_begin(t, "cursors")
	defer fixture_end(&f)
	for k in ([]string{"k/a", "k/b", "k/c", "k/d"}) {
		expect_err(t, put_err(f.sc, k, bs("v")), .None, "seed")
	}

	Case :: struct {
		req:   List_Request,
		want:  []string,
		trunc: bool,
		tok:   string,
	}
	cases := []Case {
		{List_Request{prefix = "k/", continuation_token = "k/b"}, {"k/c", "k/d"}, false, ""},
		{List_Request{prefix = "k/", start_after = "k/b"}, {"k/c", "k/d"}, false, ""},
		{List_Request{continuation_token = "k/c", start_after = "k/a"}, {"k/d"}, false, ""}, // token wins
		{List_Request{start_after = "k/c"}, {"k/d"}, false, ""},
		{List_Request{continuation_token = "k/bb"}, {"k/c", "k/d"}, false, ""}, // cursor need not exist
		{List_Request{continuation_token = "zzz"}, {}, false, ""},
		{List_Request{continuation_token = "k/d"}, {}, false, ""}, // strictly after
		{List_Request{prefix = "k"}, {"k/a", "k/b", "k/c", "k/d"}, false, ""}, // partial component
		{List_Request{prefix = "k/c"}, {"k/c"}, false, ""},
		{List_Request{prefix = "k/c/"}, {}, false, ""},
		{List_Request{prefix = "kk"}, {}, false, ""},
		{List_Request{prefix = "K/"}, {}, false, ""}, // byte comparison, not case folding
		{List_Request{prefix = "k/c", continuation_token = "k/a"}, {"k/c"}, false, ""}, // cursor outside the prefix
		{List_Request{prefix = "k/c", continuation_token = "k/c"}, {}, false, ""},
		{List_Request{prefix = "k/", max_keys = u32(2)}, {"k/a", "k/b"}, true, "k/b"},
		{List_Request{prefix = "k/", continuation_token = "k/b", max_keys = u32(2)}, {"k/c", "k/d"}, false, ""}, // exact final page
		{List_Request{prefix = "k/", max_keys = u32(4)}, {"k/a", "k/b", "k/c", "k/d"}, false, ""},
		{List_Request{prefix = "k/", max_keys = u32(3)}, {"k/a", "k/b", "k/c"}, true, "k/c"},
	}
	for cs, i in cases {
		keys, trunc, tok := list_keys(t, f.sc, cs.req)
		testing.expectf(t, strings_equal(keys, cs.want) && trunc == cs.trunc && tok == cs.tok, "case %d: got %v trunc=%v token=%q; want %v trunc=%v token=%q", i, keys, trunc, tok, cs.want, cs.trunc, cs.tok)
	}

	// A deleted cursor still positions the next page.
	expect_err(t, object_delete(f.sc, "k/b"), .None, "delete")
	keys, trunc, _ := list_keys(t, f.sc, List_Request{prefix = "k/", continuation_token = "k/b"})
	testing.expect(t, strings_equal(keys, []string{"k/c", "k/d"}) && !trunc)
}

@(test)
test_boundary_listing_skips_foreign_entries_but_keeps_dot_names :: proc(t: ^testing.T) {
	f := fixture_begin(t, "foreign-entries")
	defer fixture_end(&f)

	expect_err(t, put_err(f.sc, "docs/real.txt", bs("r")), .None, "seed")
	expect_err(t, put_err(f.sc, "docs/.hidden", bs("h")), .None, "dot-prefixed name is a valid key")
	expect_err(t, put_err(f.sc, "docs/..x", bs("d")), .None, "name that merely begins with two dots")
	base := "store/bukko-library"
	testing.expect(t, write_plain(fx_path(&f, fmt.tprintf("%s/docs/.SOKO-TMP-upper", base)), bs("stage")))
	testing.expect(t, write_plain(fx_path(&f, fmt.tprintf("%s/docs/.soko-tmp-0123456789abcdef", base)), bs("stage")))
	testing.expect(t, write_plain(fx_path(&f, fmt.tprintf("%s/docs/back\\slash", base)), bs("x")))
	testing.expect(t, write_plain(fx_path(&f, fmt.tprintf("%s/docs/ctl\x01name", base)), bs("x")))
	testing.expect(t, mkdirs(f.base, fx_rel(&f, fmt.tprintf("%s/.soko-tmp-dir", base))))
	testing.expect(t, write_plain(fx_path(&f, fmt.tprintf("%s/.soko-tmp-dir/inner.txt", base)), bs("x")))
	testing.expect(t, mkdirs(f.base, fx_rel(&f, fmt.tprintf("%s/emptydir/nested", base))))

	keys, trunc, _ := list_keys(t, f.sc, List_Request{})
	testing.expect(t, strings_equal(keys, []string{"docs/..x", "docs/.hidden", "docs/real.txt"}) && !trunc)

	// Foreign names are not addressable keys either.
	for key in ([]string{"docs/.SOKO-TMP-upper", "docs/.soko-tmp-0123456789abcdef", ".soko-tmp-dir/inner.txt"}) {
		expect_err(t, get_err(f.sc, key), .Invalid_Input, fmt.tprintf("get %q", key))
		expect_err(t, put_err(f.sc, key, bs("x")), .Invalid_Input, fmt.tprintf("put %q", key))
		expect_err(t, object_delete(f.sc, key), .Invalid_Input, fmt.tprintf("delete %q", key))
	}
	// A directory at a key is absent, cannot be overwritten, and survives a delete.
	expect_err(t, get_err(f.sc, "emptydir"), .Not_Found, "get directory")
	expect_err(t, put_err(f.sc, "emptydir", bs("x")), .Access_Denied, "put over directory")
	expect_err(t, object_delete(f.sc, "emptydir"), .None, "delete directory is a no-op")
	testing.expect(t, len(dir_names(fx_path(&f, fmt.tprintf("%s/emptydir", base)))) == 1)
	testing.expect(t, file_equals(fx_path(&f, fmt.tprintf("%s/docs/.SOKO-TMP-upper", base)), bs("stage")))
}

// ---------------------------------------------------------------------------------------
// Import and export locations
// ---------------------------------------------------------------------------------------

@(test)
test_boundary_nested_import_export_paths_and_malformed_locations :: proc(t: ^testing.T) {
	f := fixture_begin(t, "nested-io")
	defer fixture_end(&f)

	data := pattern(70001, 3)
	testing.expect(t, mkdirs(f.base, fx_rel(&f, "io/in/deep")))
	testing.expect(t, write_plain(fx_path(&f, "io/in/deep/file.txt"), data))

	res, err := object_put_file(f.sc, "docs/imported.txt", f.io, "in/deep/file.txt", "")
	expect_err(t, err, .None, "nested import")
	if err == .None {
		testing.expect_value(t, res.sha256, sha256_hex(data, context.temp_allocator))
		testing.expect_value(t, res.content_type, DEFAULT_CONTENT_TYPE) // blank type is not inferred on put
		put_result_destroy(&res, context.allocator)
	}
	expect_get(t, f.sc, "docs/imported.txt", data)

	m1, e1 := object_export(f.sc, "docs/imported.txt", nil, f.io, "out/a/b/c.txt")
	expect_err(t, e1, .None, "export creating parents")
	object_meta_destroy(&m1, context.allocator)
	testing.expect(t, file_equals(fx_path(&f, "io/out/a/b/c.txt"), data))
	// A second export to the same destination replaces it atomically with the requested slice.
	m2, e2 := object_export(f.sc, "docs/imported.txt", Range{10, 19}, f.io, "out/a/b/c.txt")
	expect_err(t, e2, .None, "export replacing")
	object_meta_destroy(&m2, context.allocator)
	testing.expect(t, file_equals(fx_path(&f, "io/out/a/b/c.txt"), data[10:20]))
	testing.expect_value(t, count_stages(&f, "io/out/a/b"), 0)

	malformed := []string{"", ".", "in//deep/file.txt", "in/./deep/file.txt", "in/../in/deep/file.txt", "in/deep/", "/in/deep/file.txt", "in/deep/fi\x00le.txt"}
	for rel in malformed {
		_, perr := object_put_file(f.sc, "docs/other.txt", f.io, rel, "")
		expect_err(t, perr, .Invalid_Input, fmt.tprintf("import %q", rel))
		_, xerr := object_export(f.sc, "docs/imported.txt", nil, f.io, rel)
		expect_err(t, xerr, .Invalid_Input, fmt.tprintf("export %q", rel))
	}
	expect_err(t, get_err(f.sc, "docs/other.txt"), .Not_Found, "failed imports store nothing")
	testing.expect_value(t, len(dir_names(fx_path(&f, "io"))), 2) // "in" and "out" only
}

// ---------------------------------------------------------------------------------------
// A directory replaced while an operation holds it open
// ---------------------------------------------------------------------------------------

// Hook state travels through `Fault.user`, so concurrent tests never share it.
Swap_Ctx :: struct {
	dir:   cstring,
	moved: cstring,
	done:  bool,
}

parent_swap_hook :: proc(user: rawptr) {
	c := cast(^Swap_Ctx)user
	if !c.done {
		c.done = true
		t_rename(c.dir, c.moved)
		t_symlink("../../outside", c.dir) // relative to the bucket directory that holds the link
	}
}

@(test)
test_boundary_parent_swapped_for_a_link_during_put_stays_pinned :: proc(t: ^testing.T) {
	f := fixture_begin(t, "parent-swap")
	defer fixture_end(&f)

	secret := bs("SECRET")
	testing.expect(t, write_plain(fx_path(&f, "outside/secret.txt"), secret))
	data := pattern(200000, 11)
	testing.expect(t, write_plain(fx_path(&f, "io/src.bin"), data))
	swap := Swap_Ctx {
		dir   = fx_cstr(&f, "store/bukko-library/docs"),
		moved = fx_cstr(&f, "store/bukko-library/docs-moved"),
	}

	f.store.fault = Fault {
		on_source_chunk = parent_swap_hook,
		user            = &swap,
	}
	res, err := object_put_file(f.sc, "docs/obj.bin", f.io, "src.bin", "")
	f.store.fault = {}
	testing.expect(t, swap.done)
	expect_err(t, err, .None, "put through the pinned parent")
	if err == .None {
		testing.expect_value(t, res.size, u64(len(data)))
		put_result_destroy(&res, context.allocator)
	}
	// The write landed in the directory that was open, not behind the substituted link.
	testing.expect(t, file_equals(fx_path(&f, "store/bukko-library/docs-moved/obj.bin"), data))
	testing.expect_value(t, len(dir_names(fx_path(&f, "outside"))), 1)
	testing.expect(t, file_equals(fx_path(&f, "outside/secret.txt"), secret))
	testing.expect_value(t, count_stages(&f, "store/bukko-library/docs-moved"), 0)
	testing.expect_value(t, count_stages(&f, "outside"), 0)

	// New operations see the link and refuse it rather than report absence or follow it.
	expect_err(t, get_err(f.sc, "docs/obj.bin"), .Access_Denied, "get through the link")
	expect_err(t, put_err(f.sc, "docs/new.bin", bs("x")), .Access_Denied, "put through the link")
	expect_err(t, object_delete(f.sc, "docs/obj.bin"), .Access_Denied, "delete through the link")
	testing.expect_value(t, len(dir_names(fx_path(&f, "outside"))), 1)
}

// ---------------------------------------------------------------------------------------
// Import sources that change while being copied
// ---------------------------------------------------------------------------------------

Grow_Ctx :: struct {
	path:     cstring,
	done:     bool,
	appended: bool, // the extra bytes really reached the source file
}

grow_hook :: proc(user: rawptr) {
	c := cast(^Grow_Ctx)user
	if !c.done {
		c.done = true
		fd := t_open(c.path, O_WRONLY | B_O_APPEND)
		if fd >= 0 {
			extra := pattern(5000, 3)
			n := sys_write(fd, raw_data(extra), uint(len(extra)))
			c.appended = n == len(extra)
			sys_close(fd)
		}
	}
}

Shrink_Ctx :: struct {
	path:      cstring,
	done:      bool,
	truncated: bool,
}

shrink_hook :: proc(user: rawptr) {
	c := cast(^Shrink_Ctx)user
	if !c.done {
		c.done = true
		c.truncated = b_truncate(c.path, 1000) == 0
	}
}

@(test)
test_boundary_growing_import_source_digest_describes_published_file :: proc(t: ^testing.T) {
	f := fixture_begin(t, "grow-source")
	defer fixture_end(&f)

	original := pattern(70000, 4)
	testing.expect(t, write_plain(fx_path(&f, "io/src.bin"), original))
	grow := Grow_Ctx {
		path = fx_cstr(&f, "io/src.bin"),
	}
	f.store.fault = Fault {
		on_source_chunk = grow_hook,
		user            = &grow,
	}
	res, err := object_put_file(f.sc, "docs/grown.bin", f.io, "src.bin", "")
	f.store.fault = {}
	expect_err(t, err, .None, "put growing source")
	testing.expect(t, grow.done)
	testing.expect(t, grow.appended) // the source really grew while it was being copied
	if err != .None {
		return
	}
	defer put_result_destroy(&res, context.allocator)

	meta, body, gerr := object_get(f.sc, "docs/grown.bin", nil)
	expect_err(t, gerr, .None, "get")
	if gerr != .None {
		return
	}
	defer {
		object_meta_destroy(&meta, context.allocator)
		object_bytes_destroy(body, context.allocator)
	}
	// Mixed bytes are acceptable, a lying digest is not.
	testing.expect_value(t, res.size, u64(len(body)))
	testing.expect_value(t, meta.size, res.size)
	testing.expect_value(t, res.sha256, sha256_hex(body, context.temp_allocator))
	testing.expect_value(t, res.etag, md5_hex(body, context.temp_allocator))
	testing.expect_value(t, res.size, u64(75000)) // the whole grown source: 65536 + 4464 + 5000
	testing.expect_value(t, string(body[:TRANSFER_CHUNK]), string(original[:TRANSFER_CHUNK]))
	testing.expect_value(t, count_stages(&f, "store/bukko-library/docs"), 0)
}

@(test)
test_boundary_shrinking_import_source_digest_describes_published_file :: proc(t: ^testing.T) {
	f := fixture_begin(t, "shrink-source")
	defer fixture_end(&f)

	original := pattern(200000, 6)
	testing.expect(t, write_plain(fx_path(&f, "io/src.bin"), original))
	shrink := Shrink_Ctx {
		path = fx_cstr(&f, "io/src.bin"),
	}
	f.store.fault = Fault {
		on_source_chunk = shrink_hook,
		user            = &shrink,
	}
	res, err := object_put_file(f.sc, "docs/shrunk.bin", f.io, "src.bin", "")
	f.store.fault = {}
	expect_err(t, err, .None, "put shrinking source")
	testing.expect(t, shrink.done)
	testing.expect(t, shrink.truncated)
	if err != .None {
		return
	}
	defer put_result_destroy(&res, context.allocator)

	meta, body, gerr := object_get(f.sc, "docs/shrunk.bin", nil)
	expect_err(t, gerr, .None, "get")
	if gerr != .None {
		return
	}
	defer {
		object_meta_destroy(&meta, context.allocator)
		object_bytes_destroy(body, context.allocator)
	}
	testing.expect_value(t, res.size, u64(len(body)))
	testing.expect_value(t, res.sha256, sha256_hex(body, context.temp_allocator))
	testing.expect_value(t, res.etag, md5_hex(body, context.temp_allocator))
	testing.expect(t, res.size < u64(len(original)))
	testing.expect_value(t, string(body), string(original[:len(body)])) // only bytes that were really read
}
