#+build darwin
package objectfs

// Native filesystem tests. Offline and local only. Every test owns an isolated tree
// `.raven/objectfs-fixtures/<name>/{store,io,outside}` below the current directory (run from
// the repository root). Fixtures that need symlinks, FIFOs or permission changes use plain
// path-based libc calls; the code under test never does.

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:thread"

foreign import tlibc "system:System.framework"

@(default_calling_convention = "c")
foreign tlibc {
	@(link_name = "symlink")
	t_symlink :: proc(target: cstring, path: cstring) -> c.int ---
	@(link_name = "mkfifo")
	t_mkfifo :: proc(path: cstring, mode: u16) -> c.int ---
	@(link_name = "chmod")
	t_chmod :: proc(path: cstring, mode: u16) -> c.int ---
	@(link_name = "rename")
	t_rename :: proc(from: cstring, to: cstring) -> c.int ---
	@(link_name = "open")
	t_open :: proc(path: cstring, flags: c.int, #c_vararg args: ..any) -> c.int ---
}

T_O_TRUNC :: c.int(0x400)
FIXTURE_ROOT :: "objectfs-fixtures" // distinct from the -out:.raven/objectfs-tests binary
BUCKET :: "bukko-library"

Fixture :: struct {
	t:     ^testing.T,
	name:  string,
	base:  Trusted_Dir,
	io:    Trusted_Dir,
	store: ^Store,
	sc:    Scope,
}

// Pin the configured Raven directory once. Store-relative paths still
// reject every symlink below the trusted base. OS probes use the cwd.
fx_path :: proc(f: ^Fixture, rel: string) -> string {
	return fmt.tprintf(".raven/%s", fx_rel(f, rel))
}

fx_rel :: proc(f: ^Fixture, rel: string) -> string {
	return fmt.tprintf("%s/%s/%s", FIXTURE_ROOT, f.name, rel)
}

fx_cstr :: proc(f: ^Fixture, rel: string) -> cstring {
	return strings.clone_to_cstring(fx_path(f, rel), context.temp_allocator)
}

remove_tree_at :: proc(parent: c.int, name: string) {
	st, e := lstat_at(parent, name)
	if e != .None {
		return
	}
	buf: [MAX_KEY_BYTES + 8]u8
	cs, ok := to_c(buf[:], name)
	if !ok {
		return
	}
	if is_dir(st) {
		child, ce := open_dir_at(parent, name)
		if ce == .None {
			nc := Names_Ctx {
				names     = make([dynamic]string, context.temp_allocator),
				allocator = context.temp_allocator,
			}
			each_entry(child, &nc, collect_name)
			for n in nc.names {
				remove_tree_at(child, n)
			}
			sys_close(child)
		}
		sys_unlinkat(parent, cs, AT_REMOVEDIR)
	} else {
		sys_unlinkat(parent, cs, 0)
	}
}

reset_tree :: proc(base: Trusted_Dir, rel: string) {
	segs: Segments
	if !split_rel(rel, &segs) || segs.n == 0 {
		return
	}
	pfd, e := walk_dirs(base.fd, segs.items[:segs.n - 1], false)
	if e != .None {
		return
	}
	remove_tree_at(pfd, segs.items[segs.n - 1])
	sys_close(pfd)
}

mkdirs :: proc(base: Trusted_Dir, rel: string) -> bool {
	segs: Segments
	if !split_rel(rel, &segs) {
		return false
	}
	fd, e := walk_dirs(base.fd, segs.items[:segs.n], true)
	if e != .None {
		return false
	}
	sys_close(fd)
	return true
}

fixture_open_store :: proc(f: ^Fixture, read_only: bool) -> Error {
	err: Error
	f.store, err = store_open(f.base, fx_rel(f, "store"), BUCKET, read_only)
	if err == .None {
		f.sc = store_default_scope(f.store)
	}
	return err
}

fixture_begin :: proc(t: ^testing.T, name: string, read_only := false) -> (f: Fixture) {
	f.t = t
	f.name = name
	err: Error
	f.base, err = trusted_dir_open(".raven")
	testing.expect_value(t, err, Error.None)
	reset_tree(f.base, fmt.tprintf("%s/%s", FIXTURE_ROOT, name))
	for sub in ([]string{"store", "io", "outside"}) {
		testing.expect(t, mkdirs(f.base, fx_rel(&f, sub)))
	}
	f.io, err = trusted_dir_open(fx_path(&f, "io"))
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, fixture_open_store(&f, read_only), Error.None)
	return
}

fixture_reopen :: proc(f: ^Fixture, read_only: bool) {
	store_close(f.store)
	f.store = nil
	testing.expect_value(f.t, fixture_open_store(f, read_only), Error.None)
}

fixture_end :: proc(f: ^Fixture) {
	store_close(f.store)
	f.store = nil
	trusted_dir_close(&f.io)
	trusted_dir_close(&f.base)
}

write_plain :: proc(path: string, data: []u8) -> bool {
	cs := strings.clone_to_cstring(path, context.temp_allocator)
	fd := t_open(cs, O_WRONLY | O_CREAT | T_O_TRUNC, c.int(0o644))
	if fd < 0 {
		return false
	}
	defer sys_close(fd)
	off := 0
	for off < len(data) {
		n := sys_write(fd, raw_data(data[off:]), uint(len(data[off:])))
		if n <= 0 {
			return false
		}
		off += n
	}
	return true
}

read_plain :: proc(path: string) -> (data: []u8, ok: bool) {
	cs := strings.clone_to_cstring(path, context.temp_allocator)
	fd := t_open(cs, O_RDONLY)
	if fd < 0 {
		return nil, false
	}
	defer sys_close(fd)
	out := make([dynamic]u8, context.temp_allocator)
	buf: [8192]u8
	for {
		n := sys_read(fd, &buf[0], 8192)
		if n < 0 {
			return nil, false
		}
		if n == 0 {
			break
		}
		append(&out, ..buf[:n])
	}
	return out[:], true
}

file_equals :: proc(path: string, want: []u8) -> bool {
	got, ok := read_plain(path)
	return ok && slice.equal(got, want)
}

pattern :: proc(n: int, seed: int, allocator := context.temp_allocator) -> []u8 {
	out := make([]u8, n, allocator)
	for i in 0 ..< n {
		out[i] = u8((i * 7 + seed) % 251)
	}
	return out
}

Count_Ctx :: struct {
	n: int,
}

count_stage_visit :: proc(ctx: rawptr, name: string) -> bool {
	cc := cast(^Count_Ctx)ctx
	if is_reserved_name(name) {
		cc.n += 1
	}
	return false
}

// Number of staging entries in the directory `rel` below the fixture root.
count_stages :: proc(f: ^Fixture, rel: string) -> int {
	d, e := trusted_dir_open(fx_path(f, rel))
	if e != .None {
		return -1
	}
	defer trusted_dir_close(&d)
	cc := Count_Ctx{}
	each_entry(d.fd, &cc, count_stage_visit)
	return cc.n
}

expect_err :: proc(t: ^testing.T, got: Error, want: Error, what: string, loc := #caller_location) {
	testing.expectf(t, got == want, "%s: got %v, want %v", what, got, want, loc = loc)
}

expect_get :: proc(t: ^testing.T, sc: Scope, key: string, want: []u8, loc := #caller_location) -> bool {
	meta, body, err := object_get(sc, key, nil)
	if err != .None {
		testing.expectf(t, false, "get %q failed: %v", key, err, loc = loc)
		return false
	}
	defer {
		object_meta_destroy(&meta, context.allocator)
		object_bytes_destroy(body, context.allocator)
	}
	same := slice.equal(body, want)
	testing.expectf(t, same, "get %q: %d bytes differ from expected %d bytes", key, len(body), len(want), loc = loc)
	testing.expect_value(t, meta.size, u64(len(want)), loc = loc)
	return same
}

get_err :: proc(sc: Scope, key: string) -> Error {
	meta, body, err := object_get(sc, key, nil)
	if err == .None {
		object_meta_destroy(&meta, context.allocator)
		object_bytes_destroy(body, context.allocator)
	}
	return err
}

head_status :: proc(sc: Scope, key: string) -> (found: bool, err: Error) {
	meta, ok, e := object_head(sc, key)
	if ok {
		m := meta
		object_meta_destroy(&m, context.allocator)
	}
	return ok, e
}

put_err :: proc(sc: Scope, key: string, data: []u8) -> Error {
	res, err := object_put_bytes(sc, key, data, "")
	if err == .None {
		put_result_destroy(&res, context.allocator)
	}
	return err
}

list_count :: proc(t: ^testing.T, sc: Scope, prefix: string) -> int {
	ids, err := object_list_ids(sc, prefix)
	expect_err(t, err, .None, "list ids")
	defer object_ids_destroy(ids, context.allocator)
	return len(ids)
}

// ---------------------------------------------------------------------------------------
// Layout, scope, absence
// ---------------------------------------------------------------------------------------

@(test)
test_seeded_layout_and_scopes :: proc(t: ^testing.T) {
	f := fixture_begin(t, "layout")
	defer fixture_end(&f)

	// A seeded, already prefixed key is read in place: exact bytes, prefix never duplicated.
	testing.expect(t, mkdirs(f.base, fx_rel(&f, "store/bukko-library/documents/aa")))
	seeded := bs("%PDF-seeded")
	testing.expect(t, write_plain(fx_path(&f, "store/bukko-library/documents/aa/source.pdf"), seeded))
	fixture_reopen(&f, false)
	expect_get(t, f.sc, "documents/aa/source.pdf", seeded)
	ids, err := object_list_ids(f.sc, "")
	expect_err(t, err, .None, "list")
	testing.expect_value(t, len(ids), 1)
	if len(ids) == 1 {
		testing.expect_value(t, ids[0].key, "documents/aa/source.pdf")
		testing.expect_value(t, ids[0].bucket, BUCKET)
	}
	object_ids_destroy(ids, context.allocator)

	// Identical keys in two buckets are independent; deletion in one leaves the other.
	other, serr := store_scope(f.store, "other-bucket")
	expect_err(t, serr, .None, "scope")
	expect_err(t, put_err(other, "documents/aa/source.pdf", bs("other")), .None, "put other")
	expect_get(t, other, "documents/aa/source.pdf", bs("other"))
	expect_get(t, f.sc, "documents/aa/source.pdf", seeded)
	expect_err(t, object_delete(f.sc, "documents/aa/source.pdf"), .None, "delete")
	expect_err(t, get_err(f.sc, "documents/aa/source.pdf"), .Not_Found, "get after delete")
	expect_get(t, other, "documents/aa/source.pdf", bs("other"))

	// Reads against an absent bucket are absent and never create directories.
	never, _ := store_scope(f.store, "never-bucket")
	found, herr := head_status(never, "a/b")
	expect_err(t, herr, .None, "head absent bucket")
	testing.expect(t, !found)
	expect_err(t, get_err(never, "a/b"), .Not_Found, "get absent bucket")
	expect_err(t, object_delete(never, "a/b"), .None, "delete absent bucket")
	testing.expect_value(t, list_count(t, never, ""), 0)
	fd, derr := open_dir_at(f.store.root_fd, "never-bucket")
	testing.expect(t, fd < 0 && derr == .Not_Found)

	// Invalid bucket names never reach the filesystem.
	_, e1 := store_scope(f.store, "Ab")
	_, e2 := store_scope(f.store, "a..b")
	expect_err(t, e1, .Invalid_Input, "bucket Ab")
	expect_err(t, e2, .Invalid_Input, "bucket a..b")
}

@(test)
test_bytes_roundtrip_head_delete :: proc(t: ^testing.T) {
	f := fixture_begin(t, "roundtrip")
	defer fixture_end(&f)

	key := "documents/aa/source.pdf"
	res, err := object_put_bytes(f.sc, key, bs("hello"), "application/pdf")
	expect_err(t, err, .None, "put")
	defer put_result_destroy(&res, context.allocator)
	testing.expect_value(t, res.size, u64(5))
	testing.expect_value(t, res.sha256, "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
	testing.expect_value(t, res.etag, "5d41402abc4b2a76b9719d911017c592") // unquoted MD5
	testing.expect_value(t, res.content_type, "application/pdf")
	testing.expect_value(t, res.id.bucket, BUCKET)
	testing.expect_value(t, res.id.key, key)

	meta, found, herr := object_head(f.sc, key)
	expect_err(t, herr, .None, "head")
	testing.expect(t, found)
	testing.expect_value(t, meta.size, u64(5))
	testing.expect_value(t, meta.etag, res.etag)
	testing.expect_value(t, meta.content_type, "application/pdf") // inferred from the extension
	testing.expect(t, meta.last_modified > 0)
	object_meta_destroy(&meta, context.allocator)

	expect_get(t, f.sc, key, bs("hello"))
	expect_err(t, object_delete(f.sc, key), .None, "delete")
	found2, herr2 := head_status(f.sc, key)
	expect_err(t, herr2, .None, "head after delete")
	testing.expect(t, !found2)
	expect_err(t, object_delete(f.sc, key), .None, "repeated delete")
	expect_err(t, get_err(f.sc, key), .Not_Found, "get after delete")

	// Blank content type becomes the binary default; uppercase extensions are inferred.
	res2, err2 := object_put_bytes(f.sc, "documents/q/manifest.JSON", bs("{}"), "  ")
	expect_err(t, err2, .None, "put blank type")
	testing.expect_value(t, res2.content_type, DEFAULT_CONTENT_TYPE)
	put_result_destroy(&res2, context.allocator)
	m2, ok2, _ := object_head(f.sc, "documents/q/manifest.JSON")
	testing.expect(t, ok2)
	testing.expect_value(t, m2.content_type, "application/json")
	object_meta_destroy(&m2, context.allocator)

	// Overwrite is atomic replacement: later bytes win, ID unchanged.
	expect_err(t, put_err(f.sc, "documents/q/manifest.JSON", bs("{\"a\":1}")), .None, "overwrite")
	expect_get(t, f.sc, "documents/q/manifest.JSON", bs("{\"a\":1}"))
	testing.expect_value(t, count_stages(&f, "store/bukko-library/documents/q"), 0)
}

@(test)
test_validation_causes_no_mutation :: proc(t: ^testing.T) {
	f := fixture_begin(t, "validation")
	defer fixture_end(&f)

	bad_keys := []string {
		"",
		"/abs",
		"trail/",
		"a//b",
		"a/./b",
		"a/../b",
		"..",
		"a\\b",
		"a\x00b",
		"a\x01b",
		"a\xffb",
		".soko-tmp-0123456789abcdef",
		"x/.SOKO-TMP-1/y",
	}
	for k in bad_keys {
		expect_err(t, put_err(f.sc, k, bs("x")), .Invalid_Input, fmt.tprintf("put %q", k))
		expect_err(t, get_err(f.sc, k), .Invalid_Input, fmt.tprintf("get %q", k))
		expect_err(t, object_delete(f.sc, k), .Invalid_Input, fmt.tprintf("delete %q", k))
		_, found, herr := object_head(f.sc, k)
		testing.expect(t, !found)
		expect_err(t, herr, .Invalid_Input, fmt.tprintf("head %q", k))
	}
	testing.expect_value(t, list_count(t, f.sc, ""), 0)

	// 1024 bytes pass, 1025 fail, counted in bytes. A 1024-byte component also exceeds
	// the filesystem name limit, which is reported rather than silently truncated.
	long_ok := fmt.tprintf("%s/%s", strings.repeat("d", 200, context.temp_allocator), strings.repeat("e", 200, context.temp_allocator))
	expect_err(t, put_err(f.sc, long_ok, bs("x")), .None, "400 byte key")
	too_long := strings.repeat("a/", 600, context.temp_allocator)
	expect_err(t, put_err(f.sc, too_long[:1025], bs("x")), .Invalid_Input, "1025 byte key")
	name_limit := strings.repeat("n", 300, context.temp_allocator)
	err := put_err(f.sc, name_limit, bs("x"))
	testing.expect(t, err != .None && err != .Cleanup_Failed)
	testing.expect_value(t, list_count(t, f.sc, ""), 1)
}

@(test)
test_read_only_mode :: proc(t: ^testing.T) {
	f := fixture_begin(t, "readonly")
	defer fixture_end(&f)

	expect_err(t, put_err(f.sc, "docs/a.txt", bs("keep")), .None, "seed")
	fixture_reopen(&f, true)
	expect_err(t, put_err(f.sc, "docs/b.txt", bs("no")), .Read_Only, "put")
	expect_err(t, object_delete(f.sc, "docs/a.txt"), .Read_Only, "delete")
	expect_err(t, object_delete(f.sc, "docs/missing.txt"), .Read_Only, "delete missing")
	expect_get(t, f.sc, "docs/a.txt", bs("keep"))
	expect_err(t, get_err(f.sc, "docs/b.txt"), .Not_Found, "get missing")
	testing.expect_value(t, count_stages(&f, "store/bukko-library/docs"), 0)

	src := fx_path(&f, "io/src.txt")
	testing.expect(t, write_plain(src, bs("x")))
	res, err := object_put_file(f.sc, "docs/c.txt", f.io, "src.txt", "")
	expect_err(t, err, .Read_Only, "put_file")
	_ = res

	// A read-only store never creates its directories.
	_, rerr := store_open(f.base, fx_rel(&f, "nowhere"), BUCKET, true)
	expect_err(t, rerr, .Not_Found, "read-only open of a missing root")
	_, aerr := open_dir_at(f.store.root_fd, "never-bucket")
	expect_err(t, aerr, .Not_Found, "no bucket created")
}

// ---------------------------------------------------------------------------------------
// Byte and file parity, metadata
// ---------------------------------------------------------------------------------------

@(test)
test_byte_and_file_parity :: proc(t: ^testing.T) {
	f := fixture_begin(t, "parity")
	defer fixture_end(&f)

	sizes := []int{0, 1, 65535, 65536, 65537, 300000}
	for size in sizes {
		data := pattern(size, 3)
		want_sha := sha256_hex(data, context.temp_allocator)
		want_md5 := md5_hex(data, context.temp_allocator)

		kb := fmt.tprintf("p/bytes-%d.bin", size)
		kf := fmt.tprintf("p/file-%d.bin", size)
		src_name := fmt.tprintf("src-%d.bin", size)
		testing.expect(t, write_plain(fx_path(&f, fmt.tprintf("io/%s", src_name)), data))

		rb, eb := object_put_bytes(f.sc, kb, data, "application/octet-stream")
		expect_err(t, eb, .None, "put bytes")
		rf, ef := object_put_file(f.sc, kf, f.io, src_name, "application/octet-stream")
		expect_err(t, ef, .None, "put file")

		testing.expect_value(t, rb.size, u64(size))
		testing.expect_value(t, rf.size, u64(size))
		testing.expect_value(t, rb.sha256, want_sha)
		testing.expect_value(t, rf.sha256, want_sha)
		testing.expect_value(t, rb.etag, want_md5)
		testing.expect_value(t, rf.etag, want_md5)
		put_result_destroy(&rb, context.allocator)
		put_result_destroy(&rf, context.allocator)

		expect_get(t, f.sc, kb, data)
		expect_get(t, f.sc, kf, data)

		// Export equals the stored bytes and reports the source identity.
		out := fmt.tprintf("out-%d.bin", size)
		em, ee := object_export(f.sc, kf, nil, f.io, out)
		expect_err(t, ee, .None, "export")
		testing.expect_value(t, em.size, u64(size))
		testing.expect_value(t, em.etag, want_md5)
		object_meta_destroy(&em, context.allocator)
		testing.expect(t, file_equals(fx_path(&f, fmt.tprintf("io/%s", out)), data))
	}
	testing.expect_value(t, count_stages(&f, "io"), 0)
	testing.expect_value(t, count_stages(&f, "store/bukko-library/p"), 0)
}

@(test)
test_etag_boundary_at_4_mib :: proc(t: ^testing.T) {
	f := fixture_begin(t, "etag")
	defer fixture_end(&f)

	limit := int(MD5_ETAG_MAX_BYTES)
	small := pattern(limit, 11)
	big := pattern(limit + 1, 11)

	rs, es := object_put_bytes(f.sc, "e/small.bin", small, "")
	expect_err(t, es, .None, "put 4MiB")
	defer put_result_destroy(&rs, context.allocator)
	testing.expect_value(t, rs.etag, md5_hex(small, context.temp_allocator))

	rb, eb := object_put_bytes(f.sc, "e/big.bin", big, "")
	expect_err(t, eb, .None, "put 4MiB+1")
	defer put_result_destroy(&rb, context.allocator)
	testing.expect(t, rb.etag != md5_hex(big, context.temp_allocator))
	testing.expect_value(t, len(rb.etag), 32)
	for ch in transmute([]u8)rb.etag {
		testing.expect(t, (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f'))
	}

	// Independent recomputation from the stored inode's stat.
	fd, st, oerr := open_scoped_object(f.sc, "e/big.bin")
	expect_err(t, oerr, .None, "open big")
	if oerr == .None {
		// Independent of the package: the text is formatted with `fmt` and hashed with the
		// FIPS-vector-pinned sha256_hex; the tag is the first 32 hex digits.
		text := fmt.tprintf("%d:%d:%d", st.ino, st.size, u64(st.mtim.sec) * 1_000_000_000 + u64(st.mtim.nsec))
		full := sha256_hex(transmute([]u8)text, context.temp_allocator)
		testing.expect_value(t, full[:32], rb.etag)
		// and the package helper agrees with that independent value
		helper, herr := stat_etag(&st, context.temp_allocator)
		expect_err(t, herr, .None, "stat_etag")
		testing.expect_value(t, helper, rb.etag)
		sys_close(fd)
	}

	// head, get (whole and ranged) and list agree with put; size stays the full size.
	hm, found, _ := object_head(f.sc, "e/big.bin")
	testing.expect(t, found)
	testing.expect_value(t, hm.etag, rb.etag)
	testing.expect_value(t, hm.size, u64(limit + 1))
	object_meta_destroy(&hm, context.allocator)

	gm, body, gerr := object_get(f.sc, "e/big.bin", Range{0, 9})
	expect_err(t, gerr, .None, "ranged get")
	testing.expect_value(t, gm.etag, rb.etag)
	testing.expect_value(t, gm.size, u64(limit + 1))
	testing.expect_value(t, len(body), 10)
	object_meta_destroy(&gm, context.allocator)
	object_bytes_destroy(body, context.allocator)

	page, lerr := object_list(f.sc, List_Request{prefix = "e/"})
	expect_err(t, lerr, .None, "list")
	testing.expect_value(t, len(page.entries), 2)
	for en in page.entries {
		if en.key == "e/big.bin" {
			testing.expect_value(t, en.meta.etag, rb.etag)
		} else {
			testing.expect_value(t, en.meta.etag, rs.etag)
		}
	}
	list_page_destroy(&page, context.allocator)
}

// ---------------------------------------------------------------------------------------
// Ranges and streaming
// ---------------------------------------------------------------------------------------

Collect :: struct {
	data:      [dynamic]u8,
	max_chunk: int,
	calls:     int,
	abort_at:  int,
}

collect_sink :: proc(user: rawptr, chunk: []u8) -> bool {
	cl := cast(^Collect)user
	cl.calls += 1
	cl.max_chunk = max(cl.max_chunk, len(chunk))
	append(&cl.data, ..chunk)
	if cl.abort_at > 0 && cl.calls >= cl.abort_at {
		return false
	}
	return true
}

@(test)
test_ranges :: proc(t: ^testing.T) {
	f := fixture_begin(t, "ranges")
	defer fixture_end(&f)

	digits := bs("0123456789")
	expect_err(t, put_err(f.sc, "r/digits.txt", digits), .None, "put")
	expect_err(t, put_err(f.sc, "r/empty.bin", nil), .None, "put empty")

	Case :: struct {
		r:    Range,
		want: string,
		err:  Error,
	}
	cases := []Case {
		{Range{0, 0}, "0", .None},
		{Range{9, 9}, "9", .None},
		{Range{3, 5}, "345", .None},
		{Range{3, 100}, "3456789", .None},
		{Range{0, max(u64)}, "0123456789", .None},
		{Range{9, max(u64)}, "9", .None},
		{Range{10, 10}, "", .Range_Not_Satisfiable},
		{Range{10, max(u64)}, "", .Range_Not_Satisfiable},
		{Range{5, 4}, "", .Range_Not_Satisfiable},
		{Range{max(u64), max(u64)}, "", .Range_Not_Satisfiable},
	}
	for cs in cases {
		meta, body, err := object_get(f.sc, "r/digits.txt", cs.r)
		expect_err(t, err, cs.err, fmt.tprintf("range [%d,%d]", cs.r.start, cs.r.end))
		if err == .None {
			testing.expect_value(t, string(body), cs.want)
			testing.expect_value(t, meta.size, u64(10)) // full-object metadata
			object_meta_destroy(&meta, context.allocator)
			object_bytes_destroy(body, context.allocator)
		}
	}

	// Empty objects: unrestricted reads succeed, every range is unsatisfiable.
	expect_get(t, f.sc, "r/empty.bin", nil)
	_, _, rerr := object_get(f.sc, "r/empty.bin", Range{0, 0})
	expect_err(t, rerr, .Range_Not_Satisfiable, "range on empty")

	// Streamed output selects the same bytes.
	cl := Collect {
		data = make([dynamic]u8, context.temp_allocator),
	}
	sm, serr := object_stream(f.sc, "r/digits.txt", Range{2, 6}, collect_sink, &cl)
	expect_err(t, serr, .None, "stream")
	testing.expect_value(t, string(cl.data[:]), "23456")
	testing.expect_value(t, sm.size, u64(10))
	object_meta_destroy(&sm, context.allocator)
	_, uerr := object_stream(f.sc, "r/digits.txt", Range{10, 12}, collect_sink, &cl)
	expect_err(t, uerr, .Range_Not_Satisfiable, "stream unsatisfiable")

	// Export of a range writes exactly that slice; an unsatisfiable range exports nothing.
	em, eerr := object_export(f.sc, "r/digits.txt", Range{4, 99}, f.io, "slice.txt")
	expect_err(t, eerr, .None, "export range")
	testing.expect_value(t, em.size, u64(10))
	object_meta_destroy(&em, context.allocator)
	testing.expect(t, file_equals(fx_path(&f, "io/slice.txt"), bs("456789")))
	_, xerr := object_export(f.sc, "r/digits.txt", Range{20, 30}, f.io, "never/slice.txt")
	expect_err(t, xerr, .Range_Not_Satisfiable, "export unsatisfiable")
	_, nerr := open_dir_at(f.io.fd, "never")
	expect_err(t, nerr, .Not_Found, "no export parent created")
	testing.expect_value(t, count_stages(&f, "io"), 0)
}

@(test)
test_streaming_is_bounded_and_abortable :: proc(t: ^testing.T) {
	f := fixture_begin(t, "stream")
	defer fixture_end(&f)

	data := pattern(300000, 5)
	expect_err(t, put_err(f.sc, "s/big.bin", data), .None, "put")

	cl := Collect {
		data = make([dynamic]u8, context.temp_allocator),
	}
	m, err := object_stream(f.sc, "s/big.bin", nil, collect_sink, &cl)
	expect_err(t, err, .None, "stream")
	object_meta_destroy(&m, context.allocator)
	testing.expect(t, slice.equal(cl.data[:], data))
	testing.expect(t, cl.max_chunk <= TRANSFER_CHUNK)
	testing.expect(t, cl.calls >= 5)

	ab := Collect {
		data     = make([dynamic]u8, context.temp_allocator),
		abort_at = 2,
	}
	_, aerr := object_stream(f.sc, "s/big.bin", nil, collect_sink, &ab)
	expect_err(t, aerr, .Aborted, "abort")
	testing.expect_value(t, ab.calls, 2)
	expect_get(t, f.sc, "s/big.bin", data) // the object is unaffected
}

// ---------------------------------------------------------------------------------------
// Pagination
// ---------------------------------------------------------------------------------------

@(test)
test_pagination_over_1105_keys :: proc(t: ^testing.T) {
	f := fixture_begin(t, "pagination")
	defer fixture_end(&f)

	for i in 0 ..< 1105 {
		expect_err(t, put_err(f.sc, fmt.tprintf("documents/h/pages/%06d.png", i), bs("x")), .None, "put page")
	}
	expect_err(t, put_err(f.sc, "attachments/z.png", bs("y")), .None, "put unrelated")

	// Foreign entries are not objects: staging names, links, names that are not managed keys.
	pages_dir := "store/bukko-library/documents/h/pages"
	testing.expect(t, write_plain(fx_path(&f, fmt.tprintf("%s/.soko-tmp-0123456789abcdef", pages_dir)), bs("stage")))
	testing.expect(t, write_plain(fx_path(&f, fmt.tprintf("%s/back\\slash", pages_dir)), bs("bad")))
	testing.expect_value(t, t_symlink("000000.png", fx_cstr(&f, fmt.tprintf("%s/link.png", pages_dir))), c.int(0))
	testing.expect(t, mkdirs(f.base, fx_rel(&f, "store/bukko-library/documents/h/.soko-tmp-subtree")))
	testing.expect(t, write_plain(fx_path(&f, "store/bukko-library/documents/h/.soko-tmp-subtree/hidden.png"), bs("h")))

	testing.expect_value(t, list_count(t, f.sc, "documents/h/"), 1105)
	testing.expect_value(t, list_count(t, f.sc, ""), 1106)
	testing.expect_value(t, list_count(t, f.sc, "nope/"), 0)
	testing.expect_value(t, list_count(t, f.sc, "documents/h/pages/0000"), 100)
	testing.expect_value(t, list_count(t, f.sc, "documents/h"), 1105) // partial, no trailing slash
	testing.expect_value(t, list_count(t, f.sc, "documents/h/pages/000000.png"), 1)
	testing.expect_value(t, list_count(t, f.sc, "att"), 1)

	// Default pages: 1000 then 105, strict progress, terminal token absent.
	first, e1 := object_list(f.sc, List_Request{prefix = "documents/h/"})
	expect_err(t, e1, .None, "page 1")
	testing.expect_value(t, len(first.entries), 1000)
	testing.expect(t, first.truncated)
	testing.expect_value(t, first.next_token, "documents/h/pages/000999.png")
	token := strings.clone(first.next_token, context.temp_allocator)
	list_page_destroy(&first, context.allocator)

	// A deleted cursor does not disturb progress.
	expect_err(t, object_delete(f.sc, token), .None, "delete cursor")
	second, e2 := object_list(f.sc, List_Request{prefix = "documents/h/", continuation_token = token})
	expect_err(t, e2, .None, "page 2")
	testing.expect_value(t, len(second.entries), 105)
	testing.expect(t, !second.truncated)
	testing.expect_value(t, second.next_token, "")
	if len(second.entries) > 0 {
		testing.expect(t, strings.compare(second.entries[0].key, token) > 0)
		testing.expect_value(t, second.entries[0].key, "documents/h/pages/001000.png")
	}
	list_page_destroy(&second, context.allocator)

	// start_after is the fallback when the token is empty; the token wins when both exist.
	sa, e3 := object_list(f.sc, List_Request{prefix = "documents/h/", start_after = "documents/h/pages/001103.png"})
	expect_err(t, e3, .None, "start_after")
	testing.expect_value(t, len(sa.entries), 1)
	list_page_destroy(&sa, context.allocator)
	both, e4 := object_list(f.sc, List_Request{prefix = "documents/h/", start_after = "documents/h/pages/000001.png", continuation_token = "documents/h/pages/001103.png"})
	expect_err(t, e4, .None, "token wins")
	testing.expect_value(t, len(both.entries), 1)
	list_page_destroy(&both, context.allocator)

	// Limits 0, 1, 1000, 1001, and an exact final page.
	Limit_Case :: struct {
		limit:     u32,
		want:      int,
		truncated: bool,
	}
	lcases := []Limit_Case{{0, 0, false}, {1, 1, true}, {1000, 1000, true}, {1001, 1000, true}, {max(u32), 1000, true}}
	for lc in lcases {
		pg, le := object_list(f.sc, List_Request{prefix = "documents/h/", max_keys = lc.limit})
		expect_err(t, le, .None, "limit page")
		testing.expect_value(t, len(pg.entries), lc.want)
		testing.expect_value(t, pg.truncated, lc.truncated)
		list_page_destroy(&pg, context.allocator)
	}
	exact, e5 := object_list(f.sc, List_Request{prefix = "documents/h/pages/0010", max_keys = u32(100)})
	expect_err(t, e5, .None, "exact final page")
	testing.expect_value(t, len(exact.entries), 100)
	testing.expect(t, !exact.truncated)
	list_page_destroy(&exact, context.allocator)

	// Manual drain with a small limit yields every key exactly once, in byte order.
	seen := 0
	cursor := ""
	prev := ""
	for {
		pg, le := object_list(f.sc, List_Request{prefix = "documents/h/pages/00110", continuation_token = cursor, max_keys = u32(3)})
		expect_err(t, le, .None, "drain")
		for en in pg.entries {
			testing.expect(t, strings.compare(en.key, prev) > 0)
			prev = strings.clone(en.key, context.temp_allocator)
			seen += 1
		}
		more := pg.truncated
		cursor = strings.clone(pg.next_token, context.temp_allocator)
		list_page_destroy(&pg, context.allocator)
		if !more {
			break
		}
	}
	testing.expect_value(t, seen, 5) // 001100 .. 001104; foreign names are excluded
}

// ---------------------------------------------------------------------------------------
// Confinement
// ---------------------------------------------------------------------------------------

@(test)
test_symlinks_and_special_files_are_rejected :: proc(t: ^testing.T) {
	f := fixture_begin(t, "confinement")
	defer fixture_end(&f)

	secret := bs("SECRET")
	testing.expect(t, write_plain(fx_path(&f, "outside/secret.txt"), secret))
	expect_err(t, put_err(f.sc, "docs/real.txt", bs("real")), .None, "seed")

	bucket_dir := "store/bukko-library"
	// leaf link, parent link, dangling link, FIFO
	testing.expect_value(t, t_symlink("../../../outside/secret.txt", fx_cstr(&f, fmt.tprintf("%s/docs/leaf.txt", bucket_dir))), c.int(0))
	testing.expect_value(t, t_symlink("../../outside", fx_cstr(&f, fmt.tprintf("%s/linkdir", bucket_dir))), c.int(0))
	testing.expect_value(t, t_symlink("nonexistent", fx_cstr(&f, fmt.tprintf("%s/docs/dangling", bucket_dir))), c.int(0))
	testing.expect_value(t, t_mkfifo(fx_cstr(&f, fmt.tprintf("%s/docs/fifo", bucket_dir)), 0o600), c.int(0))

	for key in ([]string{"docs/leaf.txt", "docs/dangling", "docs/fifo", "linkdir/secret.txt"}) {
		expect_err(t, get_err(f.sc, key), .Access_Denied, fmt.tprintf("get %q", key))
		_, found, herr := object_head(f.sc, key)
		testing.expect(t, !found)
		expect_err(t, herr, .Access_Denied, fmt.tprintf("head %q", key))
		expect_err(t, object_delete(f.sc, key), .Access_Denied, fmt.tprintf("delete %q", key))
		expect_err(t, put_err(f.sc, key, bs("overwrite")), .Access_Denied, fmt.tprintf("put %q", key))
	}
	expect_err(t, put_err(f.sc, "linkdir/new.txt", bs("escape")), .Access_Denied, "put through linked parent")
	_, ok := read_plain(fx_path(&f, "outside/new.txt"))
	testing.expect(t, !ok)
	testing.expect(t, file_equals(fx_path(&f, "outside/secret.txt"), secret))
	testing.expect_value(t, count_stages(&f, "outside"), 0)
	testing.expect_value(t, count_stages(&f, "store/bukko-library/docs"), 0)

	// Listing skips unsafe entries and does not follow the linked directory.
	ids, lerr := object_list_ids(f.sc, "")
	expect_err(t, lerr, .None, "list")
	testing.expect_value(t, len(ids), 1)
	if len(ids) == 1 {
		testing.expect_value(t, ids[0].key, "docs/real.txt")
	}
	object_ids_destroy(ids, context.allocator)

	// A linked bucket is refused for reads and writes.
	testing.expect_value(t, t_symlink("../outside", fx_cstr(&f, "store/linked-bucket")), c.int(0))
	lb, _ := store_scope(f.store, "linked-bucket")
	expect_err(t, put_err(lb, "a/b.txt", bs("x")), .Access_Denied, "put linked bucket")
	expect_err(t, get_err(lb, "secret.txt"), .Access_Denied, "get linked bucket")
	_, lbe := object_list(lb, List_Request{})
	expect_err(t, lbe, .Access_Denied, "list linked bucket")
	testing.expect(t, file_equals(fx_path(&f, "outside/secret.txt"), secret))

	// A linked root, or a linked root ancestor, is refused at open.
	testing.expect_value(t, t_symlink("outside", fx_cstr(&f, "linkroot")), c.int(0))
	_, rerr := store_open(f.base, fx_rel(&f, "linkroot"), BUCKET)
	expect_err(t, rerr, .Access_Denied, "linked root")
	_, aerr := store_open(f.base, fx_rel(&f, "linkroot/sub"), BUCKET)
	expect_err(t, aerr, .Access_Denied, "linked root ancestor")
	_, ok2 := read_plain(fx_path(&f, "outside/sub"))
	testing.expect(t, !ok2)
}

@(test)
test_import_and_export_confinement :: proc(t: ^testing.T) {
	f := fixture_begin(t, "iolinks")
	defer fixture_end(&f)

	secret := bs("SECRET")
	testing.expect(t, write_plain(fx_path(&f, "outside/secret.txt"), secret))
	testing.expect_value(t, t_symlink("../outside/secret.txt", fx_cstr(&f, "io/link.bin")), c.int(0))
	testing.expect_value(t, t_symlink("../outside", fx_cstr(&f, "io/linkdir")), c.int(0))
	testing.expect_value(t, t_symlink("../outside/secret.txt", fx_cstr(&f, "io/destlink")), c.int(0))
	testing.expect_value(t, t_mkfifo(fx_cstr(&f, "io/fifo"), 0o600), c.int(0))
	testing.expect(t, mkdirs(f.base, fx_rel(&f, "io/adir")))
	expect_err(t, put_err(f.sc, "docs/a.txt", bs("object")), .None, "seed")

	// Imports: linked file, linked directory, FIFO (must not block), missing, directory.
	for src in ([]string{"link.bin", "linkdir/secret.txt", "fifo"}) {
		_, err := object_put_file(f.sc, "docs/imp.txt", f.io, src, "")
		expect_err(t, err, .Access_Denied, fmt.tprintf("import %q", src))
	}
	_, merr := object_put_file(f.sc, "docs/imp.txt", f.io, "missing.bin", "")
	expect_err(t, merr, .Not_Found, "import missing")
	_, derr := object_put_file(f.sc, "docs/imp.txt", f.io, "adir", "")
	expect_err(t, derr, .Invalid_Input, "import directory is a bad source, not an absent object")
	_, ierr := object_put_file(f.sc, "docs/imp.txt", f.io, "../escape", "")
	expect_err(t, ierr, .Invalid_Input, "import traversal")
	_, aerr := object_put_file(f.sc, "docs/imp.txt", f.io, "/etc/hosts", "")
	expect_err(t, aerr, .Invalid_Input, "import absolute")
	expect_err(t, get_err(f.sc, "docs/imp.txt"), .Not_Found, "nothing stored")

	// Exports: linked directory, linked destination leaf, directory at destination.
	for dest in ([]string{"linkdir/out.bin", "destlink", "adir"}) {
		_, err := object_export(f.sc, "docs/a.txt", nil, f.io, dest)
		expect_err(t, err, .Access_Denied, fmt.tprintf("export %q", dest))
	}
	_, texp := object_export(f.sc, "docs/a.txt", nil, f.io, "../escape.txt")
	expect_err(t, texp, .Invalid_Input, "export traversal")
	_, rexp := object_export(f.sc, "docs/a.txt", nil, f.io, ".soko-tmp-0123456789abcdef")
	expect_err(t, rexp, .Invalid_Input, "export reserved name")
	_, ok := read_plain(fx_path(&f, "outside/out.bin"))
	testing.expect(t, !ok)
	testing.expect(t, file_equals(fx_path(&f, "outside/secret.txt"), secret))
	testing.expect_value(t, count_stages(&f, "io"), 0)
	testing.expect_value(t, count_stages(&f, "outside"), 0)
	testing.expect_value(t, count_stages(&f, "io/adir"), 0)
}

@(test)
test_denied_parent_is_not_absence :: proc(t: ^testing.T) {
	f := fixture_begin(t, "denied")
	defer fixture_end(&f)

	expect_err(t, put_err(f.sc, "locked/f.txt", bs("x")), .None, "seed")
	locked := fx_cstr(&f, "store/bukko-library/locked")
	testing.expect_value(t, t_chmod(locked, 0), c.int(0))
	defer t_chmod(locked, 0o755)

	probe := get_err(f.sc, "locked/f.txt")
	if probe == .None {
		return // running with privileges that bypass permissions: nothing to observe
	}
	expect_err(t, probe, .Access_Denied, "get in denied parent")
	_, found, herr := object_head(f.sc, "locked/f.txt")
	testing.expect(t, !found)
	expect_err(t, herr, .Access_Denied, "head in denied parent")
	expect_err(t, put_err(f.sc, "locked/g.txt", bs("y")), .Access_Denied, "put in denied parent")
	expect_err(t, object_delete(f.sc, "locked/f.txt"), .Access_Denied, "delete in denied parent")
	_, lerr := object_list(f.sc, List_Request{})
	expect_err(t, lerr, .Access_Denied, "list propagates directory failures")
}

@(test)
test_case_alias_never_replaces_another_id :: proc(t: ^testing.T) {
	f := fixture_begin(t, "alias")
	defer fixture_end(&f)

	expect_err(t, put_err(f.sc, "aa/File.txt", bs("one")), .None, "first")
	err := put_err(f.sc, "aa/file.txt", bs("two"))
	// Case-sensitive volume: a distinct ID. Case-insensitive volume: rejected, never merged.
	testing.expect(t, err == .None || err == .Alias_Conflict)
	expect_get(t, f.sc, "aa/File.txt", bs("one"))
	if err == .None {
		expect_get(t, f.sc, "aa/file.txt", bs("two"))
	}
	// An alternate spelling never reads or deletes another ID's bytes.
	alias := get_err(f.sc, "aa/FILE.TXT")
	testing.expect(t, alias == .Not_Found || alias == .Alias_Conflict)
	del := object_delete(f.sc, "aa/FILE.TXT")
	testing.expect(t, del == .None || del == .Alias_Conflict)
	expect_get(t, f.sc, "aa/File.txt", bs("one"))
	// Directory aliases are refused or distinct as well.
	derr := put_err(f.sc, "AA/other.txt", bs("three"))
	testing.expect(t, derr == .None || derr == .Alias_Conflict)
	expect_get(t, f.sc, "aa/File.txt", bs("one"))
}

// ---------------------------------------------------------------------------------------
// Atomicity and recovery
// ---------------------------------------------------------------------------------------

@(test)
test_failed_puts_keep_old_bytes_and_clean_up :: proc(t: ^testing.T) {
	f := fixture_begin(t, "faults")
	defer fixture_end(&f)

	old := bs("old-bytes")
	expect_err(t, put_err(f.sc, "docs/a.txt", old), .None, "seed")
	data := pattern(200000, 9)
	docs := "store/bukko-library/docs"

	points := []Fault_Point{.Write, .Sync, .Close, .Rename}
	for p in points {
		f.store.fault = Fault {
			point     = p,
			remaining = 1,
		}
		expect_err(t, put_err(f.sc, "docs/a.txt", data), .Io, fmt.tprintf("put fault %v", p))
		f.store.fault = {}
		expect_get(t, f.sc, "docs/a.txt", old)
		testing.expect_value(t, count_stages(&f, "store/bukko-library/docs"), 0)
	}

	// A failure on the second chunk write still leaves nothing behind.
	f.store.fault = Fault {
		point     = .Write,
		remaining = 1,
		skip      = 1,
	}
	expect_err(t, put_err(f.sc, "docs/a.txt", data), .Io, "second chunk")
	f.store.fault = {}
	testing.expect_value(t, count_stages(&f, docs), 0)
	expect_get(t, f.sc, "docs/a.txt", old)

	// Zero write progress is a failure, not a hang.
	f.store.fault = Fault {
		zero_write_once = true,
	}
	expect_err(t, put_err(f.sc, "docs/a.txt", data), .Io, "zero progress")
	f.store.fault = {}
	testing.expect_value(t, count_stages(&f, "store/bukko-library/docs"), 0)

	// Short writes and interrupted calls are retried; the result is byte exact.
	f.store.fault = Fault {
		short_write_max = 7,
		eintr_writes    = 3,
	}
	big := pattern(70000, 4)
	res, err := object_put_bytes(f.sc, "docs/short.bin", big, "")
	f.store.fault = {}
	expect_err(t, err, .None, "short writes")
	testing.expect_value(t, res.sha256, sha256_hex(big, context.temp_allocator))
	put_result_destroy(&res, context.allocator)
	expect_get(t, f.sc, "docs/short.bin", big)

	// A source read failure leaves nothing behind.
	testing.expect(t, write_plain(fx_path(&f, "io/src.bin"), data))
	f.store.fault = Fault {
		point     = .Read,
		remaining = 1,
	}
	_, ferr := object_put_file(f.sc, "docs/a.txt", f.io, "src.bin", "")
	f.store.fault = {}
	expect_err(t, ferr, .Io, "source read failure")
	expect_get(t, f.sc, "docs/a.txt", old)
	testing.expect_value(t, count_stages(&f, "store/bukko-library/docs"), 0)
}

@(test)
test_cleanup_denial_is_reported_and_stage_stays_hidden :: proc(t: ^testing.T) {
	f := fixture_begin(t, "cleanup")
	defer fixture_end(&f)

	expect_err(t, put_err(f.sc, "docs/a.txt", bs("old")), .None, "seed")
	f.store.fault = Fault {
		point        = .Write,
		remaining    = 1,
		deny_cleanup = 1,
	}
	primary: Error
	_, err := object_put_bytes(f.sc, "docs/a.txt", bs("new"), "", context.allocator, &primary)
	f.store.fault = {}
	expect_err(t, err, .Cleanup_Failed, "cleanup failure is reported")
	testing.expect_value(t, primary, Error.Io)
	testing.expect_value(t, count_stages(&f, "store/bukko-library/docs"), 1)
	expect_get(t, f.sc, "docs/a.txt", bs("old"))
	testing.expect_value(t, list_count(t, f.sc, ""), 1) // the remnant is hidden from listings

	// The next operation succeeds and never sweeps another writer's stage.
	expect_err(t, put_err(f.sc, "docs/a.txt", bs("new")), .None, "retry")
	expect_get(t, f.sc, "docs/a.txt", bs("new"))
	testing.expect_value(t, count_stages(&f, "store/bukko-library/docs"), 1)
}

@(test)
test_stage_collision_is_retried_without_touching_the_other_file :: proc(t: ^testing.T) {
	f := fixture_begin(t, "collision")
	defer fixture_end(&f)

	expect_err(t, put_err(f.sc, "docs/seed.txt", bs("seed")), .None, "seed")
	other := "store/bukko-library/docs/.soko-tmp-0123456789abcdef"
	testing.expect(t, write_plain(fx_path(&f, other), bs("OTHER")))
	f.store.fault = Fault {
		collide_name  = ".soko-tmp-0123456789abcdef",
		collide_times = 2,
	}
	expect_err(t, put_err(f.sc, "docs/b.txt", bs("bee")), .None, "put after collisions")
	f.store.fault = {}
	expect_get(t, f.sc, "docs/b.txt", bs("bee"))
	testing.expect(t, file_equals(fx_path(&f, other), bs("OTHER")))
	testing.expect_value(t, count_stages(&f, "store/bukko-library/docs"), 1)
}

@(test)
test_failed_exports_preserve_existing_destination :: proc(t: ^testing.T) {
	f := fixture_begin(t, "exportfaults")
	defer fixture_end(&f)

	data := pattern(150000, 2)
	expect_err(t, put_err(f.sc, "docs/a.bin", data), .None, "seed")
	testing.expect(t, mkdirs(f.base, fx_rel(&f, "io/nested")))
	keep := bs("keep-me")
	testing.expect(t, write_plain(fx_path(&f, "io/nested/out.bin"), keep))

	for p in ([]Fault_Point{.Write, .Read, .Sync, .Close, .Rename}) {
		f.store.fault = Fault {
			point     = p,
			remaining = 1,
		}
		_, err := object_export(f.sc, "docs/a.bin", nil, f.io, "nested/out.bin")
		f.store.fault = {}
		expect_err(t, err, .Io, fmt.tprintf("export fault %v", p))
		testing.expect(t, file_equals(fx_path(&f, "io/nested/out.bin"), keep))
		testing.expect_value(t, count_stages(&f, "io/nested"), 0)
	}

	// A missing object fails before any destination parent is prepared.
	_, merr := object_export(f.sc, "docs/missing.bin", nil, f.io, "fresh/dir/out.bin")
	expect_err(t, merr, .Not_Found, "missing source")
	_, ferr := open_dir_at(f.io.fd, "fresh")
	expect_err(t, ferr, .Not_Found, "no parent created")

	// Success replaces atomically, including nested missing parents.
	em, err := object_export(f.sc, "docs/a.bin", nil, f.io, "nested/out.bin")
	expect_err(t, err, .None, "export")
	object_meta_destroy(&em, context.allocator)
	testing.expect(t, file_equals(fx_path(&f, "io/nested/out.bin"), data))
	em2, err2 := object_export(f.sc, "docs/a.bin", nil, f.io, "x/y/z/out.bin")
	expect_err(t, err2, .None, "export nested")
	object_meta_destroy(&em2, context.allocator)
	testing.expect(t, file_equals(fx_path(&f, "io/x/y/z/out.bin"), data))
}

// The import path is swapped for a different file after the first chunk is read. The copy
// uses one source handle, so the stored bytes, size and digest all describe the original.
Source_Swap_Ctx :: struct {
	from, to: cstring,
	swapped:  bool,
}

swap_source :: proc(user: rawptr) {
	c := cast(^Source_Swap_Ctx)user
	if !c.swapped {
		c.swapped = true
		t_rename(c.from, c.to)
	}
}

@(test)
test_import_uses_a_single_source_handle :: proc(t: ^testing.T) {
	f := fixture_begin(t, "swap")
	defer fixture_end(&f)

	original := pattern(300000, 1)
	replacement := pattern(123456, 77)
	testing.expect(t, write_plain(fx_path(&f, "io/src.bin"), original))
	testing.expect(t, write_plain(fx_path(&f, "io/other.bin"), replacement))
	swap := Source_Swap_Ctx {
		from = fx_cstr(&f, "io/other.bin"),
		to   = fx_cstr(&f, "io/src.bin"),
	}
	f.store.fault = Fault {
		on_source_chunk = swap_source,
		user            = &swap,
	}
	res, err := object_put_file(f.sc, "docs/swapped.bin", f.io, "src.bin", "")
	f.store.fault = {}
	expect_err(t, err, .None, "put_file")
	testing.expect(t, swap.swapped)
	testing.expect_value(t, res.size, u64(len(original)))
	testing.expect_value(t, res.sha256, sha256_hex(original, context.temp_allocator))
	put_result_destroy(&res, context.allocator)
	expect_get(t, f.sc, "docs/swapped.bin", original)
	testing.expect(t, file_equals(fx_path(&f, "io/src.bin"), replacement))
}

// ---------------------------------------------------------------------------------------
// Concurrency and lifetime
// ---------------------------------------------------------------------------------------

Put_Job :: struct {
	sc:   Scope,
	key:  string,
	data: []u8,
	err:  Error,
}

put_worker :: proc(th: ^thread.Thread) {
	context = runtime.default_context()
	job := cast(^Put_Job)th.data
	a := runtime.heap_allocator()
	res, err := object_put_bytes(job.sc, job.key, job.data, "image/png", a)
	job.err = err
	if err == .None {
		put_result_destroy(&res, a)
	}
}

@(test)
test_24_concurrent_puts_share_a_new_parent :: proc(t: ^testing.T) {
	f := fixture_begin(t, "concurrent")
	defer fixture_end(&f)

	N :: 24
	jobs: [N]Put_Job
	threads: [N]^thread.Thread
	for i in 0 ..< N {
		jobs[i] = Put_Job {
			sc   = f.sc,
			key  = fmt.tprintf("documents/newhash/pages/%06d_abc.png", i),
			data = pattern(64, i),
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
		expect_err(t, jobs[i].err, .None, fmt.tprintf("worker %d", i))
		expect_get(t, f.sc, jobs[i].key, jobs[i].data)
	}
	testing.expect_value(t, list_count(t, f.sc, "documents/newhash/"), N)
	testing.expect_value(t, count_stages(&f, "store/bukko-library/documents/newhash/pages"), 0)
}

Rw_Job :: struct {
	sc:         Scope,
	a, b:       []u8,
	key:        string,
	iterations: int,
	failures:   int, // operations that returned an error
	torn:       int, // reads that matched neither complete version
}

writer_worker :: proc(th: ^thread.Thread) {
	context = runtime.default_context()
	job := cast(^Rw_Job)th.data
	al := runtime.heap_allocator()
	for i in 0 ..< job.iterations {
		data := job.a if i % 2 == 0 else job.b
		res, err := object_put_bytes(job.sc, job.key, data, "", al)
		if err != .None {
			job.failures += 1
		} else {
			put_result_destroy(&res, al)
		}
	}
}

reader_worker :: proc(th: ^thread.Thread) {
	context = runtime.default_context()
	job := cast(^Rw_Job)th.data
	al := runtime.heap_allocator()
	for _ in 0 ..< job.iterations {
		meta, body, err := object_get(job.sc, job.key, nil, al)
		if err != .None {
			job.failures += 1
			continue
		}
		if !slice.equal(body, job.a) && !slice.equal(body, job.b) {
			job.torn += 1
		}
		object_meta_destroy(&meta, al)
		object_bytes_destroy(body, al)
	}
}

@(test)
test_concurrent_replacement_never_exposes_partial_files :: proc(t: ^testing.T) {
	f := fixture_begin(t, "replace")
	defer fixture_end(&f)

	a := pattern(150000, 1)
	b := pattern(180000, 2)
	expect_err(t, put_err(f.sc, "docs/shared.bin", a), .None, "seed")
	wj := Rw_Job {
		sc         = f.sc,
		a          = a,
		b          = b,
		key        = "docs/shared.bin",
		iterations = 60,
	}
	rj := wj
	rj.iterations = 150
	wt := thread.create(writer_worker)
	rt := thread.create(reader_worker)
	wt.data = &wj
	rt.data = &rj
	thread.start(wt)
	thread.start(rt)
	thread.join(wt)
	thread.join(rt)
	thread.destroy(wt)
	thread.destroy(rt)
	testing.expect_value(t, wj.failures, 0)
	testing.expect_value(t, rj.failures, 0)
	testing.expect_value(t, rj.torn, 0)
	testing.expect_value(t, count_stages(&f, "store/bukko-library/docs"), 0)
}

@(test)
test_results_outlive_the_store :: proc(t: ^testing.T) {
	f := fixture_begin(t, "lifetime")
	defer fixture_end(&f)

	res, err := object_put_bytes(f.sc, "docs/a.txt", bs("abc"), "text/plain")
	expect_err(t, err, .None, "put")
	meta, body, gerr := object_get(f.sc, "docs/a.txt", nil)
	expect_err(t, gerr, .None, "get")
	page, lerr := object_list(f.sc, List_Request{})
	expect_err(t, lerr, .None, "list")
	ids, ierr := object_list_ids(f.sc, "")
	expect_err(t, ierr, .None, "ids")

	// Close the store; every returned value stays valid and is released afterwards.
	store_close(f.store)
	f.store = nil
	testing.expect_value(t, res.id.key, "docs/a.txt")
	testing.expect_value(t, string(body), "abc")
	testing.expect_value(t, meta.content_type, "text/plain; charset=utf-8")
	testing.expect_value(t, len(page.entries), 1)
	testing.expect_value(t, len(ids), 1)
	put_result_destroy(&res, context.allocator)
	object_meta_destroy(&meta, context.allocator)
	object_bytes_destroy(body, context.allocator)
	list_page_destroy(&page, context.allocator)
	object_ids_destroy(ids, context.allocator)

	// Repeated failed operations do not leak (the test allocator reports leaks on exit).
	testing.expect_value(t, fixture_open_store(&f, false), Error.None)
	for _ in 0 ..< 50 {
		expect_err(t, get_err(f.sc, "docs/missing.txt"), .Not_Found, "missing")
		expect_err(t, put_err(f.sc, "../bad", bs("x")), .Invalid_Input, "invalid")
		_, _, rerr := object_get(f.sc, "docs/a.txt", Range{50, 60})
		expect_err(t, rerr, .Range_Not_Satisfiable, "range")
	}
}

@(test)
test_export_cleanup_failure_keeps_destination :: proc(t: ^testing.T) {
	f := fixture_begin(t, "export-cleanup")
	defer fixture_end(&f)
	expect_err(t, put_err(f.sc, "docs/source", bs("new")), .None, "seed")
	dest := fx_path(&f, "io/existing")
	testing.expect(t, write_plain(dest, bs("old")))
	f.store.fault = Fault{point = .Rename, remaining = 1, deny_cleanup = 1}
	primary: Error
	_, err := object_export(f.sc, "docs/source", nil, f.io, "existing", context.allocator, &primary)
	f.store.fault = {}
	expect_err(t, err, .Cleanup_Failed, "export stage removal failed")
	testing.expect_value(t, primary, Error.Io)
	testing.expect(t, file_equals(dest, bs("old")))
	testing.expect_value(t, count_stages(&f, "io"), 1)
}
