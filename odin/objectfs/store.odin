#+build darwin
package objectfs

// Local directory object store for Bukko.
//
// Layout: <root>/<bucket>/<key segments>, raw file contents, no sidecars. Every filesystem
// step is directory-relative with O_NOFOLLOW; no joined path is passed to the OS.
//
// Ownership: the caller owns a Store until all operations finish and closes it once. Scopes
// and inputs are borrowed for the duration of a call. Every returned string/slice is allocated
// with the allocator passed to the call and is released with the matching *_destroy
// procedure, independent of the Store. Scratch (directory fds, stage, transfer buffer) is
// owned by the call and released on every exit path.

import "base:runtime"
import "core:c"
import "core:crypto/sha2"
import "core:strings"
import "core:sync"

Error :: enum {
	None,
	Invalid_Input,
	Not_Found,
	Read_Only,
	Access_Denied,
	Range_Not_Satisfiable,
	Alias_Conflict, // an alternate spelling of an existing entry (case/normalization alias)
	Io,
	Out_Of_Memory,
	Cleanup_Failed, // the operation failed and its own staging file could not be removed
	Aborted, // a stream sink asked to stop
	Not_Directory, // internal; never returned by a public procedure
}

// Test-only fault injection. All fields are zero in production use.
Fault_Point :: enum {
	None,
	Write,
	Read,
	Sync,
	Close,
	Rename,
	Cleanup,
}

Fault :: struct {
	point:           Fault_Point,
	remaining:       int, // number of times `point` fires
	skip:            int, // passes of `point` to let through first
	short_write_max: int, // when > 0 each write call transfers at most this many bytes
	eintr_writes:    int, // leading write attempts that behave as EINTR
	zero_write_once: bool, // one write that reports zero progress
	deny_cleanup:    int, // number of upcoming stage cleanups that fail and leave the stage in place
	collide_name:    string, // staging name (STAGE_NAME_LEN bytes) returned first
	collide_times:   int,
	on_source_chunk: proc(user: rawptr), // called after each chunk is read from a put_file source
	user:            rawptr,
}

Store :: struct {
	root_fd:        c.int,
	read_only:      bool,
	default_bucket: string,
	allocator:      runtime.Allocator,
	mu:             sync.Mutex, // serializes directory creation and commit/unlink steps
	fault_mu:       sync.Mutex, // guards the counters inside `fault` (test-only state)
	fault:          Fault,
}

Scope :: struct {
	store:  ^Store,
	bucket: string, // borrowed; must outlive the scope
}

Trusted_Dir :: struct {
	fd: c.int,
}

Object_Id :: struct {
	bucket: string,
	key:    string,
}

Object_Meta :: struct {
	size:          u64,
	etag:          string, // unquoted
	content_type:  string,
	last_modified: i64,
}

Put_Result :: struct {
	id:           Object_Id,
	size:         u64,
	etag:         string,
	sha256:       string,
	content_type: string,
}

List_Entry :: struct {
	key:  string,
	meta: Object_Meta,
}

List_Request :: struct {
	prefix:             string,
	continuation_token: string,
	start_after:        string,
	max_keys:           Maybe(u32),
}

List_Page :: struct {
	entries:    []List_Entry,
	truncated:  bool,
	next_token: string, // empty when not truncated
}

Sink :: #type proc(user: rawptr, chunk: []u8) -> bool

@(private)
Chunk_Proc :: #type proc(ctx: rawptr, chunk: []u8) -> Error

// ---------------------------------------------------------------------------------------
// Result destruction
// ---------------------------------------------------------------------------------------

object_meta_destroy :: proc(m: ^Object_Meta, allocator: runtime.Allocator) {
	delete(m.etag, allocator)
	delete(m.content_type, allocator)
	m^ = {}
}

put_result_destroy :: proc(r: ^Put_Result, allocator: runtime.Allocator) {
	delete(r.id.bucket, allocator)
	delete(r.id.key, allocator)
	delete(r.etag, allocator)
	delete(r.sha256, allocator)
	delete(r.content_type, allocator)
	r^ = {}
}

object_bytes_destroy :: proc(body: []u8, allocator: runtime.Allocator) {
	delete(body, allocator)
}

list_page_destroy :: proc(p: ^List_Page, allocator: runtime.Allocator) {
	for &e in p.entries {
		delete(e.key, allocator)
		object_meta_destroy(&e.meta, allocator)
	}
	delete(p.entries, allocator)
	delete(p.next_token, allocator)
	p^ = {}
}

object_ids_destroy :: proc(ids: []Object_Id, allocator: runtime.Allocator) {
	for id in ids {
		delete(id.bucket, allocator)
		delete(id.key, allocator)
	}
	delete(ids, allocator)
}

// ---------------------------------------------------------------------------------------
// Low level helpers
// ---------------------------------------------------------------------------------------

@(private)
to_c :: proc(buf: []u8, s: string) -> (cs: cstring, ok: bool) {
	if len(s) + 1 > len(buf) {
		return nil, false
	}
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			return nil, false
		}
	}
	copy(buf, s)
	buf[len(s)] = 0
	return cstring(raw_data(buf)), true
}

@(private)
map_errno :: proc(e: c.int) -> Error {
	switch e {
	case ENOENT, ENOTDIR:
		return .Not_Found
	case EACCES, EPERM, ELOOP, EROFS, EOPNOTSUPP, ENXIO:
		return .Access_Denied
	case ENOMEM:
		return .Out_Of_Memory
	case ENAMETOOLONG:
		return .Invalid_Input
	}
	return .Io
}

@(private)
lstat_at :: proc(parent: c.int, name: string) -> (st: Stat, err: Error) {
	buf: [MAX_KEY_BYTES + 8]u8
	cs, ok := to_c(buf[:], name)
	if !ok {
		return st, .Invalid_Input
	}
	for {
		if sys_fstatat(parent, cs, &st, AT_SYMLINK_NOFOLLOW) == 0 {
			return st, .None
		}
		e := last_errno()
		if e == EINTR {
			continue
		}
		return st, map_errno(e)
	}
}

// Opens `name` below `parent` as a directory without following links.
// Not_Found: absent. Not_Directory: a non-directory entry. Access_Denied: symlink or EACCES.
@(private)
open_dir_at :: proc(parent: c.int, name: string) -> (fd: c.int, err: Error) {
	buf: [MAX_KEY_BYTES + 8]u8
	cs, ok := to_c(buf[:], name)
	if !ok {
		return -1, .Invalid_Input
	}
	attempts := 0
	for {
		fd = sys_openat(parent, cs, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
		if fd >= 0 {
			return fd, .None
		}
		e := last_errno()
		if e == EINTR {
			continue
		}
		if e == ENOTDIR || e == ELOOP {
			st, serr := lstat_at(parent, name)
			if serr == .None {
				if is_lnk(st) {
					return -1, .Access_Denied
				}
				if is_dir(st) && attempts < 3 {
					// The entry became a directory between the failed open and the check
					// (a link was replaced concurrently): open it again.
					attempts += 1
					continue
				}
				return -1, .Not_Directory
			}
			if serr == .Not_Found {
				return -1, .Not_Found
			}
			return -1, serr
		}
		return -1, map_errno(e)
	}
}

// Fresh descriptor on the same directory, positioned at the start (new open description).
@(private)
reopen_dir :: proc(dir: c.int) -> (fd: c.int, err: Error) {
	for {
		fd = sys_openat(dir, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
		if fd >= 0 {
			return fd, .None
		}
		e := last_errno()
		if e == EINTR {
			continue
		}
		return -1, map_errno(e)
	}
}

// Calls `visit` for each directory entry name (including "." and ".."). `visit` returns true
// to stop early. Reports errors from the stream.
@(private)
Name_Visitor :: #type proc(ctx: rawptr, name: string) -> bool

@(private)
each_entry :: proc(dir: c.int, ctx: rawptr, visit: Name_Visitor) -> Error {
	d, e := reopen_dir(dir)
	if e != .None {
		return e
	}
	dp := sys_fdopendir(d)
	if dp == nil {
		sys_close(d)
		return .Io
	}
	defer sys_closedir(dp) // also closes d
	for {
		// readdir signals both end-of-stream and failure with nil; errno tells them apart, so it
		// is cleared right before each call (a visitor that allocates may leave it set).
		clear_errno()
		ent := sys_readdir(dp)
		if ent == nil {
			break
		}
		n := int(ent.namlen)
		if n > len(ent.name) {
			return .Io
		}
		if visit(ctx, string(ent.name[:n])) {
			return .None
		}
	}
	if last_errno() != 0 {
		return .Io
	}
	return .None
}

@(private)
Spell_Ctx :: struct {
	want:  string,
	found: bool,
}

@(private)
spell_visit :: proc(ctx: rawptr, name: string) -> bool {
	sc := cast(^Spell_Ctx)ctx
	if name == sc.want {
		sc.found = true
		return true
	}
	return false
}

// True when a directory entry whose bytes equal `name` exists under `parent`. A name found
// by lookup but absent here is an alternate spelling (case/normalization alias).
@(private)
spelled_exactly :: proc(parent: c.int, name: string) -> (ok: bool, err: Error) {
	sc := Spell_Ctx {
		want = name,
	}
	// A miss is rescanned once: a concurrent rename-over in the same directory can race the
	// enumeration, and only a repeated miss is treated as an alternate spelling.
	for _ in 0 ..< 2 {
		e := each_entry(parent, &sc, spell_visit)
		if e != .None {
			return false, e
		}
		if sc.found {
			return true, .None
		}
	}
	return false, .None
}

// Creates `name` (mode 0777 & ~umask). EEXIST is not an error; `created` tells the two apart.
@(private)
mkdir_at :: proc(parent: c.int, name: string) -> (created: bool, err: Error) {
	buf: [MAX_KEY_BYTES + 8]u8
	cs, ok := to_c(buf[:], name)
	if !ok {
		return false, .Invalid_Input
	}
	for {
		if sys_mkdirat(parent, cs, 0o777) == 0 {
			return true, .None
		}
		e := last_errno()
		if e == EINTR {
			continue
		}
		if e == EEXIST {
			return false, .None
		}
		return false, map_errno(e)
	}
}

// Walks `comps` below `start`, one openat(O_DIRECTORY|O_NOFOLLOW) per component, optionally
// creating missing directories with mkdirat and reopening them with the same flags. Existing
// components must be spelled exactly. Returns an owned descriptor (never `start` itself).
// Callers that create hold Store.mu.
//
// A non-directory component is Access_Denied when `create` or `required` is set (the root, the
// bucket and every component the caller needs to exist: Rust `ensure_plain_dir`), and
// Not_Found otherwise (the parent segments of a key inside a bucket: absence of the object).
@(private)
walk_dirs :: proc(start: c.int, comps: []string, create: bool, required := false) -> (fd: c.int, err: Error) {
	cur, derr := reopen_dir(start)
	if derr != .None {
		return -1, derr
	}
	for comp in comps {
		child, e := open_dir_at(cur, comp)
		created := false
		if e == .Not_Found && create {
			made, merr := mkdir_at(cur, comp)
			if merr != .None {
				sys_close(cur)
				return -1, merr
			}
			created = made
			child, e = open_dir_at(cur, comp)
		}
		if e == .Not_Directory {
			sys_close(cur)
			if create || required {
				return -1, .Access_Denied
			}
			return -1, .Not_Found
		}
		if e != .None {
			sys_close(cur)
			return -1, e
		}
		if !created {
			ok, serr := spelled_exactly(cur, comp)
			if serr != .None || !ok {
				sys_close(child)
				sys_close(cur)
				if serr != .None {
					return -1, serr
				}
				return -1, .Alias_Conflict
			}
		}
		sys_close(cur)
		cur = child
	}
	return cur, .None
}

// Opens an existing regular file for reading. The same descriptor serves metadata, hashing and
// data. Directory => Not_Found; link/special => Access_Denied; never blocks on FIFOs.
@(private)
open_object :: proc(parent: c.int, name: string, dir_err := Error.Not_Found) -> (fd: c.int, st: Stat, err: Error) {
	lst, lerr := lstat_at(parent, name)
	if lerr != .None {
		return -1, st, lerr
	}
	if is_dir(lst) {
		return -1, st, dir_err
	}
	if !is_reg(lst) {
		return -1, st, .Access_Denied
	}
	ok, serr := spelled_exactly(parent, name)
	if serr != .None {
		return -1, st, serr
	}
	if !ok {
		return -1, st, .Alias_Conflict
	}
	buf: [MAX_KEY_BYTES + 8]u8
	cs, cok := to_c(buf[:], name)
	if !cok {
		return -1, st, .Invalid_Input
	}
	for {
		fd = sys_openat(parent, cs, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
		if fd >= 0 {
			break
		}
		e := last_errno()
		if e == EINTR {
			continue
		}
		return -1, st, map_errno(e)
	}
	for sys_fstat(fd, &st) != 0 {
		e := last_errno()
		if e == EINTR {
			continue
		}
		sys_close(fd)
		return -1, st, map_errno(e)
	}
	if is_dir(st) {
		sys_close(fd)
		return -1, st, dir_err
	}
	if !is_reg(st) {
		sys_close(fd)
		return -1, st, .Access_Denied
	}
	if st.size < 0 {
		sys_close(fd) // every later u64(st.size) conversion relies on this check
		return -1, st, .Io
	}
	return fd, st, .None
}

// ---------------------------------------------------------------------------------------
// Fault injection
// ---------------------------------------------------------------------------------------

@(private)
fault_fires :: proc(s: ^Store, p: Fault_Point) -> bool {
	sync.mutex_lock(&s.fault_mu)
	defer sync.mutex_unlock(&s.fault_mu)
	f := &s.fault
	if f.point != p || f.remaining <= 0 {
		return false
	}
	if f.skip > 0 {
		f.skip -= 1
		return false
	}
	f.remaining -= 1
	return true
}

// Consumes one pending cleanup denial.
@(private)
fault_deny_cleanup :: proc(s: ^Store) -> bool {
	sync.mutex_lock(&s.fault_mu)
	defer sync.mutex_unlock(&s.fault_mu)
	if s.fault.deny_cleanup > 0 {
		s.fault.deny_cleanup -= 1
		return true
	}
	return false
}

// Consumes the leading write faults: (interrupted attempt, zero-progress write, size cap).
@(private)
fault_write_step :: proc(s: ^Store) -> (eintr: bool, zero: bool, max_n: int) {
	sync.mutex_lock(&s.fault_mu)
	defer sync.mutex_unlock(&s.fault_mu)
	max_n = s.fault.short_write_max
	if s.fault.eintr_writes > 0 {
		s.fault.eintr_writes -= 1
		return true, false, max_n
	}
	if s.fault.zero_write_once {
		s.fault.zero_write_once = false
		return false, true, max_n
	}
	return false, false, max_n
}

@(private)
fault_collide :: proc(s: ^Store, out: []u8) -> bool {
	sync.mutex_lock(&s.fault_mu)
	defer sync.mutex_unlock(&s.fault_mu)
	if s.fault.collide_times > 0 && len(s.fault.collide_name) == STAGE_NAME_LEN {
		s.fault.collide_times -= 1
		copy(out, s.fault.collide_name)
		return true
	}
	return false
}

// ---------------------------------------------------------------------------------------
// Trusted directories and store lifecycle
// ---------------------------------------------------------------------------------------

// Opens a directory the caller trusts (the only place a symlink is followed). Import and
// export locations and the root's base come from here.
trusted_dir_open :: proc(path: string) -> (d: Trusted_Dir, err: Error) {
	buf: [MAX_REL_PATH_BYTES + 8]u8
	cs, ok := to_c(buf[:], path)
	if !ok || len(path) == 0 {
		return {-1}, .Invalid_Input
	}
	for {
		fd := sys_openat(AT_FDCWD, cs, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
		if fd >= 0 {
			return {fd}, .None
		}
		e := last_errno()
		if e == EINTR {
			continue
		}
		return {-1}, map_errno(e)
	}
}

trusted_dir_close :: proc(d: ^Trusted_Dir) {
	if d.fd >= 0 {
		sys_close(d.fd)
		d.fd = -1
	}
}

// Pins `root_rel` below the trusted `base` (components are walked without following links;
// root ancestors included) and prepares the default bucket. Writable stores create missing
// directories; read-only stores require them to exist.
store_open :: proc(
	base: Trusted_Dir,
	root_rel: string,
	default_bucket: string,
	read_only := false,
	allocator := context.allocator,
) -> (
	store: ^Store,
	err: Error,
) {
	if !validate_bucket(default_bucket) {
		return nil, .Invalid_Input
	}
	segs: Segments
	if !split_rel(root_rel, &segs) {
		return nil, .Invalid_Input
	}
	rfd, e := walk_dirs(base.fd, segs.items[:segs.n], !read_only, true)
	if e != .None {
		return nil, e
	}
	bfd, e2 := walk_dirs(rfd, []string{default_bucket}, !read_only, true)
	if e2 != .None {
		sys_close(rfd)
		return nil, e2
	}
	sys_close(bfd)
	p, aerr := new(Store, allocator)
	if aerr != .None {
		sys_close(rfd)
		return nil, .Out_Of_Memory
	}
	name, cerr := clone_checked(default_bucket, allocator)
	if cerr != .None {
		free(p, allocator)
		sys_close(rfd)
		return nil, cerr
	}
	p.root_fd = rfd
	p.read_only = read_only
	p.allocator = allocator
	p.default_bucket = name
	return p, .None
}

store_close :: proc(store: ^Store) {
	if store == nil {
		return
	}
	sys_close(store.root_fd)
	a := store.allocator
	delete(store.default_bucket, a)
	free(store, a)
}

store_scope :: proc(store: ^Store, bucket: string) -> (sc: Scope, err: Error) {
	if !validate_bucket(bucket) {
		return {}, .Invalid_Input
	}
	return Scope{store = store, bucket = bucket}, .None
}

store_default_scope :: proc(store: ^Store) -> Scope {
	return Scope{store = store, bucket = store.default_bucket}
}

// ---------------------------------------------------------------------------------------
// Metadata
// ---------------------------------------------------------------------------------------

@(private)
pread_some :: proc(s: ^Store, fd: c.int, dst: []u8, pos: u64) -> (n: int, err: Error) {
	if pos > u64(max(i64)) {
		return 0, .Io
	}
	for {
		if fault_fires(s, .Read) {
			return 0, .Io
		}
		r := sys_pread(fd, raw_data(dst), uint(len(dst)), i64(pos))
		if r < 0 {
			e := last_errno()
			if e == EINTR {
				continue
			}
			return 0, map_errno(e)
		}
		return r, .None
	}
}

// Reads exactly len(dst) bytes at `pos`; short EOF is an error.
@(private)
pread_full :: proc(s: ^Store, fd: c.int, dst: []u8, pos: u64) -> Error {
	done := 0
	for done < len(dst) {
		n, e := pread_some(s, fd, dst[done:], pos + u64(done))
		if e != .None {
			return e
		}
		if n == 0 {
			return .Io
		}
		done += n
	}
	return .None
}

// Copies `s` into memory owned by the caller; allocation failure is reported, never ignored.
@(private)
clone_checked :: proc(s: string, allocator: runtime.Allocator) -> (out: string, err: Error) {
	c, aerr := strings.clone(s, allocator)
	if aerr != .None {
		return "", .Out_Of_Memory
	}
	return c, .None
}

@(private)
hex_checked :: proc(data: []u8, allocator: runtime.Allocator) -> (out: string, err: Error) {
	h, aerr := hex_lower_checked(data, allocator)
	if aerr != .None {
		return "", .Out_Of_Memory
	}
	return h, .None
}

// Stat-derived ETag of a large object. Everything but the result is on the stack.
@(private)
stat_etag :: proc(st: ^Stat, allocator: runtime.Allocator) -> (etag: string, err: Error) {
	src: [STAT_SOURCE_MAX]u8
	n := stat_etag_source_into(src[:], st.ino, u64(st.size), st.mtim.sec, st.mtim.nsec)
	sum: [32]u8
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, src[:n])
	sha2.final(&ctx, sum[:])
	full: [64]u8
	digits := HEX_DIGITS
	for b, i in sum {
		full[i * 2] = digits[b >> 4]
		full[i * 2 + 1] = digits[b & 0xf]
	}
	return clone_checked(string(full[:32]), allocator)
}

// ETag of an open regular file: MD5 of the whole object through 4 MiB, otherwise the
// stat-derived tag. Reads with pread so the descriptor offset is irrelevant.
@(private)
etag_of_open :: proc(s: ^Store, fd: c.int, st: ^Stat, allocator: runtime.Allocator) -> (etag: string, err: Error) {
	if u64(st.size) > MD5_ETAG_MAX_BYTES {
		return stat_etag(st, allocator)
	}
	buf, aerr := make([]u8, TRANSFER_CHUNK, allocator)
	if aerr != .None {
		return "", .Out_Of_Memory
	}
	defer delete(buf, allocator)
	ctx: Md5_Context
	md5_init(&ctx)
	pos: u64 = 0
	for {
		n, e := pread_some(s, fd, buf, pos)
		if e != .None {
			return "", e
		}
		if n == 0 {
			break
		}
		md5_update(&ctx, buf[:n])
		pos += u64(n)
	}
	sum := md5_final(&ctx)
	return hex_checked(sum[:], allocator)
}

@(private)
build_meta :: proc(
	s: ^Store,
	fd: c.int,
	st: ^Stat,
	content_type: string,
	allocator: runtime.Allocator,
) -> (
	meta: Object_Meta,
	err: Error,
) {
	etag, e := etag_of_open(s, fd, st, allocator)
	if e != .None {
		return {}, e
	}
	ct, cerr := clone_checked(content_type, allocator)
	if cerr != .None {
		delete(etag, allocator)
		return {}, cerr
	}
	meta.size = u64(st.size)
	meta.etag = etag
	meta.content_type = ct
	meta.last_modified = last_modified_seconds(st.mtim.sec)
	return meta, .None
}

// ---------------------------------------------------------------------------------------
// Read operations
// ---------------------------------------------------------------------------------------

// Opens a scoped object for reading. Not_Found covers an absent bucket, parent or leaf.
@(private)
open_scoped_object :: proc(sc: Scope, key: string) -> (fd: c.int, st: Stat, err: Error) {
	segs: Segments
	if validate_key(key, &segs) != .None {
		return -1, st, .Invalid_Input
	}
	s := sc.store
	bfd, e := walk_dirs(s.root_fd, []string{sc.bucket}, false, true)
	if e != .None {
		return -1, st, e
	}
	pfd, e2 := walk_dirs(bfd, segs.items[:segs.n - 1], false)
	sys_close(bfd)
	if e2 != .None {
		return -1, st, e2
	}
	defer sys_close(pfd)
	return open_object(pfd, segs.items[segs.n - 1])
}

// Metadata of an object, or found == false when the bucket or object is absent.
object_head :: proc(sc: Scope, key: string, allocator := context.allocator) -> (meta: Object_Meta, found: bool, err: Error) {
	fd, st, e := open_scoped_object(sc, key)
	if e == .Not_Found {
		return {}, false, .None
	}
	if e != .None {
		return {}, false, e
	}
	defer sys_close(fd)
	m, merr := build_meta(sc.store, fd, &st, guess_content_type(key), allocator)
	if merr != .None {
		return {}, false, merr
	}
	return m, true, .None
}

// Whole object or an inclusive range. A missing bucket/object is Not_Found. Metadata always
// describes the full object. Free with object_meta_destroy and object_bytes_destroy.
object_get :: proc(
	sc: Scope,
	key: string,
	rng: Maybe(Range),
	allocator := context.allocator,
) -> (
	meta: Object_Meta,
	body: []u8,
	err: Error,
) {
	fd, st, e := open_scoped_object(sc, key)
	if e != .None {
		return {}, nil, e
	}
	defer sys_close(fd)
	s := sc.store
	size := u64(st.size)
	offset: u64 = 0
	length := size
	if r, has := rng.?; has {
		ok: bool
		offset, length, ok = range_select(size, r)
		if !ok {
			return {}, nil, .Range_Not_Satisfiable
		}
	}
	if length > u64(max(int)) {
		return {}, nil, .Out_Of_Memory
	}
	// Hash small objects (whole object) before the ranged read.
	m, merr := build_meta(s, fd, &st, guess_content_type(key), allocator)
	if merr != .None {
		return {}, nil, merr
	}
	buf: []u8
	if length > 0 {
		aerr: runtime.Allocator_Error
		buf, aerr = make([]u8, int(length), allocator)
		if aerr != .None {
			object_meta_destroy(&m, allocator)
			return {}, nil, .Out_Of_Memory
		}
		if rerr := pread_full(s, fd, buf, offset); rerr != .None {
			delete(buf, allocator)
			object_meta_destroy(&m, allocator)
			return {}, nil, rerr
		}
	}
	return m, buf, .None
}

@(private)
stream_range :: proc(s: ^Store, fd: c.int, offset: u64, length: u64, buf: []u8, ctx: rawptr, cb: Chunk_Proc) -> Error {
	pos := offset
	remaining := length
	for remaining > 0 {
		want := min(u64(len(buf)), remaining)
		n, e := pread_some(s, fd, buf[:int(want)], pos)
		if e != .None {
			return e
		}
		if n == 0 {
			return .Io // short EOF
		}
		if ce := cb(ctx, buf[:n]); ce != .None {
			return ce
		}
		pos += u64(n)
		remaining -= u64(n)
	}
	return .None
}

@(private)
Stream_Ctx :: struct {
	sink: Sink,
	user: rawptr,
}

@(private)
stream_chunk :: proc(ctx: rawptr, chunk: []u8) -> Error {
	sc := cast(^Stream_Ctx)ctx
	if !sc.sink(sc.user, chunk) {
		return .Aborted
	}
	return .None
}

// Streams the selected bytes in chunks of at most 64 KiB to `sink` (return false to abort).
// Returns the full-object metadata.
object_stream :: proc(
	sc: Scope,
	key: string,
	rng: Maybe(Range),
	sink: Sink,
	user: rawptr,
	allocator := context.allocator,
) -> (
	meta: Object_Meta,
	err: Error,
) {
	fd, st, e := open_scoped_object(sc, key)
	if e != .None {
		return {}, e
	}
	defer sys_close(fd)
	s := sc.store
	size := u64(st.size)
	offset: u64 = 0
	length := size
	if r, has := rng.?; has {
		ok: bool
		offset, length, ok = range_select(size, r)
		if !ok {
			return {}, .Range_Not_Satisfiable
		}
	}
	m, merr := build_meta(s, fd, &st, guess_content_type(key), allocator)
	if merr != .None {
		return {}, merr
	}
	buf, aerr := make([]u8, TRANSFER_CHUNK, allocator)
	if aerr != .None {
		object_meta_destroy(&m, allocator)
		return {}, .Out_Of_Memory
	}
	defer delete(buf, allocator)
	ctx := Stream_Ctx {
		sink = sink,
		user = user,
	}
	if serr := stream_range(s, fd, offset, length, buf, &ctx, stream_chunk); serr != .None {
		object_meta_destroy(&m, allocator)
		return {}, serr
	}
	return m, .None
}

@(private)
Remnant_Ctx :: struct {
	n: int,
}

@(private)
remnant_visit :: proc(ctx: rawptr, name: string) -> bool {
	rc := cast(^Remnant_Ctx)ctx
	if is_reserved_name(name) {
		rc.n += 1
	}
	return false
}

// Diagnostics for replay and operators: the number of hidden staging entries (`.soko-tmp-*`,
// left behind only when Cleanup_Failed was reported) directly inside the bucket directory.
// An absent bucket has none; a denied or non-directory bucket is an error.
object_bucket_remnants :: proc(sc: Scope) -> (n: int, err: Error) {
	bfd, e := walk_dirs(sc.store.root_fd, []string{sc.bucket}, false, true)
	if e == .Not_Found {
		return 0, .None
	}
	if e != .None {
		return 0, e
	}
	defer sys_close(bfd)
	rc := Remnant_Ctx{}
	if ee := each_entry(bfd, &rc, remnant_visit); ee != .None {
		return 0, ee
	}
	return rc.n, .None
}

// ---------------------------------------------------------------------------------------
// Delete
// ---------------------------------------------------------------------------------------

// Idempotent. Only a checked regular leaf is unlinked; a directory at the key counts as absent
// and is left alone; links and special files are Access_Denied.
object_delete :: proc(sc: Scope, key: string) -> Error {
	s := sc.store
	if s.read_only {
		return .Read_Only
	}
	segs: Segments
	if validate_key(key, &segs) != .None {
		return .Invalid_Input
	}
	bfd, e := walk_dirs(s.root_fd, []string{sc.bucket}, false, true)
	if e == .Not_Found {
		return .None
	}
	if e != .None {
		return e
	}
	pfd, e2 := walk_dirs(bfd, segs.items[:segs.n - 1], false)
	sys_close(bfd)
	if e2 == .Not_Found {
		return .None
	}
	if e2 != .None {
		return e2
	}
	defer sys_close(pfd)
	name := segs.items[segs.n - 1]

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	st, le := lstat_at(pfd, name)
	if le == .Not_Found {
		return .None
	}
	if le != .None {
		return le
	}
	if is_dir(st) {
		return .None
	}
	if !is_reg(st) {
		return .Access_Denied
	}
	ok, serr := spelled_exactly(pfd, name)
	if serr != .None {
		return serr
	}
	if !ok {
		return .Alias_Conflict
	}
	buf: [MAX_KEY_BYTES + 8]u8
	cs, cok := to_c(buf[:], name)
	if !cok {
		return .Invalid_Input
	}
	for {
		if sys_unlinkat(pfd, cs, 0) == 0 {
			return .None
		}
		ue := last_errno()
		if ue == EINTR {
			continue
		}
		if ue == ENOENT {
			return .None
		}
		return map_errno(ue)
	}
}

// ---------------------------------------------------------------------------------------
// Staging and publication
// ---------------------------------------------------------------------------------------

@(private)
Stage :: struct {
	fd:     c.int,
	parent: c.int,
	name:   [STAGE_NAME_LEN + 1]u8, // NUL terminated
	armed:  bool, // true while this operation owns an uncommitted staging file
}

@(private)
stage_cstr :: proc(st: ^Stage) -> cstring {
	return cstring(&st.name[0])
}

// Exclusive, no-follow creation of `.soko-tmp-<16 hex>` mode 0600 beside the destination.
// Collisions are retried with fresh randomness and the colliding file is never touched.
@(private)
create_stage :: proc(s: ^Store, parent: c.int) -> (st: Stage, err: Error) {
	st.fd = -1
	st.parent = parent
	for _ in 0 ..< 64 {
		if fault_collide(s, st.name[:STAGE_NAME_LEN]) {
			// the injected name was used
		} else {
			rnd: [8]u8
			sys_arc4random_buf(&rnd[0], 8)
			copy(st.name[:len(STAGE_PREFIX)], STAGE_PREFIX)
			digits := HEX_DIGITS
			for b, i in rnd {
				st.name[len(STAGE_PREFIX) + i * 2] = digits[b >> 4]
				st.name[len(STAGE_PREFIX) + i * 2 + 1] = digits[b & 0xf]
			}
		}
		st.name[STAGE_NAME_LEN] = 0
		fd := sys_openat(parent, stage_cstr(&st), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, c.int(0o600))
		if fd >= 0 {
			st.fd = fd
			st.armed = true
			return st, .None
		}
		e := last_errno()
		if e == EEXIST || e == EINTR {
			continue
		}
		return st, map_errno(e)
	}
	return st, .Io
}

// Removes this operation's own stage via its parent descriptor and disarms it.
@(private)
cleanup_stage :: proc(s: ^Store, st: ^Stage) -> Error {
	if !st.armed {
		return .None
	}
	if st.fd >= 0 {
		sys_close(st.fd)
		st.fd = -1
	}
	if fault_deny_cleanup(s) {
		return .Cleanup_Failed // injected denial: the stage stays behind and is reported
	}
	for {
		if sys_unlinkat(st.parent, stage_cstr(st), 0) == 0 {
			break
		}
		e := last_errno()
		if e == EINTR {
			continue
		}
		if e == ENOENT {
			break
		}
		return .Cleanup_Failed
	}
	st.armed = false
	return .None
}

// Writes all of `data`, handling EINTR and short writes; zero progress is a failure.
@(private)
write_all :: proc(s: ^Store, fd: c.int, data: []u8) -> Error {
	off := 0
	for off < len(data) {
		n := len(data) - off
		eintr, zero, max_n := fault_write_step(s)
		if max_n > 0 && n > max_n {
			n = max_n
		}
		if eintr {
			continue // behaves as an interrupted call that is retried
		}
		if zero {
			return .Io // zero progress
		}
		if fault_fires(s, .Write) {
			return .Io
		}
		w := sys_write(fd, raw_data(data[off:]), uint(n))
		if w < 0 {
			e := last_errno()
			if e == EINTR {
				continue
			}
			return map_errno(e)
		}
		if w == 0 {
			return .Io
		}
		off += w
	}
	return .None
}

// Syncs and closes the staged descriptor, returning its final stat (taken from the staged
// inode before it is published).
@(private)
finish_stage :: proc(s: ^Store, st: ^Stage, out: ^Stat) -> Error {
	if fault_fires(s, .Sync) {
		return .Io
	}
	for sys_fsync(st.fd) != 0 {
		if e := last_errno(); e != EINTR {
			return map_errno(e)
		}
	}
	for sys_fstat(st.fd, out) != 0 {
		if e := last_errno(); e != EINTR {
			return map_errno(e)
		}
	}
	if out.size < 0 {
		return .Io
	}
	fd := st.fd
	st.fd = -1
	closed := sys_close(fd) == 0
	if fault_fires(s, .Close) || !closed {
		return .Io
	}
	return .None
}

// Leaf pre-check for a write: absent or an exactly spelled regular file.
@(private)
check_write_leaf :: proc(parent: c.int, name: string) -> Error {
	st, e := lstat_at(parent, name)
	if e == .Not_Found {
		return .None
	}
	if e != .None {
		return e
	}
	if !is_reg(st) {
		return .Access_Denied
	}
	ok, serr := spelled_exactly(parent, name)
	if serr != .None {
		return serr
	}
	if !ok {
		return .Alias_Conflict
	}
	return .None
}

// Rechecks the destination under the mutation lock and publishes with one same-parent
// renameat. On success the stage is disarmed.
@(private)
commit_stage :: proc(s: ^Store, st: ^Stage, parent: c.int, name: string) -> Error {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if e := check_write_leaf(parent, name); e != .None {
		return e
	}
	if fault_fires(s, .Rename) {
		return .Io
	}
	buf: [MAX_KEY_BYTES + 8]u8
	cs, ok := to_c(buf[:], name)
	if !ok {
		return .Invalid_Input
	}
	for {
		if sys_renameat(parent, stage_cstr(st), parent, cs) == 0 {
			st.armed = false
			return .None
		}
		e := last_errno()
		if e == EINTR {
			continue
		}
		return map_errno(e)
	}
}

// Creates missing parents (under the lock) and returns the owned parent descriptor.
@(private)
prepare_parent :: proc(s: ^Store, start: c.int, bucket: string, comps: []string) -> (fd: c.int, err: Error) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	cur := start
	owned := false
	if len(bucket) > 0 {
		b, e := walk_dirs(start, []string{bucket}, true)
		if e != .None {
			return -1, e
		}
		cur = b
		owned = true
	}
	p, e2 := walk_dirs(cur, comps, true)
	if owned {
		sys_close(cur)
	}
	if e2 != .None {
		return -1, e2
	}
	return p, .None
}

// ---------------------------------------------------------------------------------------
// Put
// ---------------------------------------------------------------------------------------

// Shared by byte and file puts: stage, copy once, sync, publish.
@(private)
put_internal :: proc(
	sc: Scope,
	key: string,
	data: []u8,
	src_fd: c.int,
	use_fd: bool,
	content_type: string,
	allocator: runtime.Allocator,
	primary: ^Error,
) -> (
	res: Put_Result,
	err: Error,
) {
	s := sc.store
	if primary != nil {
		primary^ = .None
	}
	if s.read_only {
		return {}, .Read_Only
	}
	segs: Segments
	if validate_key(key, &segs) != .None {
		return {}, .Invalid_Input
	}
	name := segs.items[segs.n - 1]

	parent, perr := prepare_parent(s, s.root_fd, sc.bucket, segs.items[:segs.n - 1])
	if perr != .None {
		return {}, perr
	}
	defer sys_close(parent)

	if lerr := check_write_leaf(parent, name); lerr != .None {
		return {}, lerr
	}

	stage, serr := create_stage(s, parent)
	if serr != .None {
		return {}, serr
	}
	res, err = write_stage(sc, key, name, data, src_fd, use_fd, content_type, allocator, &stage)
	if err != .None {
		put_result_destroy(&res, allocator)
		return {}, abort_stage(s, &stage, err, primary)
	}
	return res, .None
}

// Resolve cleanup before returning. A deferred assignment cannot change a
// previously evaluated return value. When the stage cannot be removed the call reports
// Cleanup_Failed and stores its own primary error through the caller supplied `primary`
// (per-call state: concurrent callers on one Store never share it).
@(private)
abort_stage :: proc(s: ^Store, stage: ^Stage, cause: Error, primary: ^Error) -> Error {
	if cleanup_stage(s, stage) != .None {
		if primary != nil {
			primary^ = cause
		}
		return .Cleanup_Failed
	}
	return cause
}

@(private)
write_stage :: proc(
	sc: Scope, key, name: string, data: []u8, src_fd: c.int, use_fd: bool,
	content_type: string, allocator: runtime.Allocator, stage: ^Stage,
) -> (res: Put_Result, err: Error) {
	s := sc.store
	parent := stage.parent
	buf: []u8
	if use_fd {
		aerr: runtime.Allocator_Error
		buf, aerr = make([]u8, TRANSFER_CHUNK, allocator)
		if aerr != .None {
			return {}, .Out_Of_Memory
		}
	}
	defer delete(buf, allocator)

	dg: Digests
	digests_init(&dg)
	if use_fd {
		for {
			if fault_fires(s, .Read) {
				return {}, .Io
			}
			n := sys_read(src_fd, raw_data(buf), uint(len(buf)))
			if n < 0 {
				e := last_errno()
				if e == EINTR {
					continue
				}
				return {}, map_errno(e)
			}
			if n == 0 {
				break
			}
			if s.fault.on_source_chunk != nil {
				s.fault.on_source_chunk(s.fault.user)
			}
			if werr := write_all(s, stage.fd, buf[:n]); werr != .None {
				return {}, werr
			}
			if !digests_update(&dg, buf[:n]) {
				return {}, .Io
			}
		}
	} else {
		off := 0
		for off < len(data) {
			end := min(off + TRANSFER_CHUNK, len(data))
			chunk := data[off:end]
			if werr := write_all(s, stage.fd, chunk); werr != .None {
				return {}, werr
			}
			if !digests_update(&dg, chunk) {
				return {}, .Io
			}
			off = end
		}
	}

	sst: Stat
	if ferr := finish_stage(s, stage, &sst); ferr != .None {
		return {}, ferr
	}
	if u64(sst.size) != dg.size {
		return {}, .Io
	}

	// Prepare every owned result before the publication point. Any allocation failure fails
	// the operation here, so nothing is published with missing metadata; the caller releases
	// the partial result and the stage.
	sums := digests_final(&dg)
	res.size = dg.size
	perr: Error
	if res.id.bucket, perr = clone_checked(sc.bucket, allocator); perr != .None {
		return res, perr
	}
	if res.id.key, perr = clone_checked(key, allocator); perr != .None {
		return res, perr
	}
	if res.sha256, perr = hex_checked(sums.sha[:], allocator); perr != .None {
		return res, perr
	}
	if res.content_type, perr = clone_checked(effective_content_type(content_type), allocator); perr != .None {
		return res, perr
	}
	if dg.size <= MD5_ETAG_MAX_BYTES {
		res.etag, perr = hex_checked(sums.md5[:], allocator)
	} else {
		res.etag, perr = stat_etag(&sst, allocator)
	}
	if perr != .None {
		return res, perr
	}

	if cerr := commit_stage(s, stage, parent, name); cerr != .None {
		return res, cerr
	}
	return res, .None
}

// Stores `data` under `key`. The ETag is the whole-object MD5 up to 4 MiB.
//
// `primary` (optional, owned by the caller, one per call) receives the error that caused the
// failure when the call returns Cleanup_Failed, i.e. when the operation's own staging file could
// not be removed; otherwise it is set to None. The same holds for object_put_file and
// object_export. It is never shared through the Store, so concurrent callers cannot clobber it.
object_put_bytes :: proc(
	sc: Scope,
	key: string,
	data: []u8,
	content_type: string,
	allocator := context.allocator,
	primary: ^Error = nil,
) -> (
	res: Put_Result,
	err: Error,
) {
	return put_internal(sc, key, data, -1, false, content_type, allocator, primary)
}

// Stores the regular file at `src_rel` below the trusted `src_dir`, streamed in 64 KiB chunks
// from one open source handle. Size and SHA-256 describe exactly the bytes copied.
object_put_file :: proc(
	sc: Scope,
	key: string,
	src_dir: Trusted_Dir,
	src_rel: string,
	content_type: string,
	allocator := context.allocator,
	primary: ^Error = nil,
) -> (
	res: Put_Result,
	err: Error,
) {
	if primary != nil {
		primary^ = .None
	}
	if sc.store.read_only {
		return {}, .Read_Only
	}
	kseg: Segments
	if validate_key(key, &kseg) != .None {
		return {}, .Invalid_Input
	}
	segs: Segments
	if !split_rel(src_rel, &segs) || segs.n == 0 {
		return {}, .Invalid_Input
	}
	pfd, e := walk_dirs(src_dir.fd, segs.items[:segs.n - 1], false)
	if e != .None {
		return {}, e
	}
	// A directory is a bad import source (Rust: "source path is not a regular file"), not an
	// absent object.
	fd, _, oerr := open_object(pfd, segs.items[segs.n - 1], .Invalid_Input)
	sys_close(pfd)
	if oerr != .None {
		return {}, oerr
	}
	defer sys_close(fd)
	return put_internal(sc, key, nil, fd, true, content_type, allocator, primary)
}

// ---------------------------------------------------------------------------------------
// Export
// ---------------------------------------------------------------------------------------

@(private)
Export_Ctx :: struct {
	s:  ^Store,
	fd: c.int,
}

@(private)
export_chunk :: proc(ctx: rawptr, chunk: []u8) -> Error {
	ec := cast(^Export_Ctx)ctx
	return write_all(ec.s, ec.fd, chunk)
}

// Copies the object (or the selected range) to `dest_rel` below the trusted `dest_dir`:
// missing parents are created, bytes are staged beside the destination and published with
// one rename. Returns the full-object metadata of the source.
object_export :: proc(
	sc: Scope,
	key: string,
	rng: Maybe(Range),
	dest_dir: Trusted_Dir,
	dest_rel: string,
	allocator := context.allocator,
	primary: ^Error = nil,
) -> (
	meta: Object_Meta,
	err: Error,
) {
	s := sc.store
	if primary != nil {
		primary^ = .None
	}
	dsegs: Segments
	if !split_rel(dest_rel, &dsegs) || dsegs.n == 0 {
		return {}, .Invalid_Input
	}
	dname := dsegs.items[dsegs.n - 1]
	if is_reserved_name(dname) {
		return {}, .Invalid_Input
	}

	fd, st, e := open_scoped_object(sc, key)
	if e != .None {
		return {}, e
	}
	defer sys_close(fd)
	size := u64(st.size)
	offset: u64 = 0
	length := size
	if r, has := rng.?; has {
		ok: bool
		offset, length, ok = range_select(size, r)
		if !ok {
			return {}, .Range_Not_Satisfiable
		}
	}
	// The export reports the source identity.
	m, merr := build_meta(s, fd, &st, guess_content_type(key), allocator)
	if merr != .None {
		return {}, merr
	}
	defer if err != .None {
		object_meta_destroy(&m, allocator)
	}

	parent, perr := prepare_parent(s, dest_dir.fd, "", dsegs.items[:dsegs.n - 1])
	if perr != .None {
		return {}, perr
	}
	defer sys_close(parent)
	if lerr := check_write_leaf(parent, dname); lerr != .None {
		return {}, lerr
	}

	stage, serr := create_stage(s, parent)
	if serr != .None {
		return {}, serr
	}
	if export_err := export_stage(s, &stage, fd, offset, length, dname, allocator); export_err != .None {
		return {}, abort_stage(s, &stage, export_err, primary)
	}
	return m, .None
}

@(private)
export_stage :: proc(
	s: ^Store, stage: ^Stage, fd: c.int, offset, length: u64, dname: string, allocator: runtime.Allocator,
) -> Error {
	parent := stage.parent
	buf, aerr := make([]u8, TRANSFER_CHUNK, allocator)
	if aerr != .None {
		return .Out_Of_Memory
	}
	defer delete(buf, allocator)
	ec := Export_Ctx {
		s  = s,
		fd = stage.fd,
	}
	if cerr := stream_range(s, fd, offset, length, buf, &ec, export_chunk); cerr != .None {
		return cerr
	}
	sst: Stat
	if ferr := finish_stage(s, stage, &sst); ferr != .None {
		return ferr
	}
	if u64(sst.size) != length {
		return .Io
	}
	if cerr := commit_stage(s, stage, parent, dname); cerr != .None {
		return cerr
	}
	return .None
}
