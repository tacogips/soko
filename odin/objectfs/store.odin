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
import "../publish/disk"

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
	Unlink,
	Stat,
}

List_Step :: enum {Name, Directory, Page}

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
	sync:            disk.Sync_Proc, // borrowed, installed before operations start
	// Runs synchronously without a lock. The key is borrowed for the call.
	on_list:         proc(user: rawptr, step: List_Step, key: string),
}

Store :: struct {
	root_fd:        c.int,
	read_only:      bool,
	durable:        bool,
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
	strict:             bool, // fail if a chosen object cannot be read
}

List_Page :: struct {
	entries:    []List_Entry,
	truncated:  bool,
	next_token: string, // empty when not truncated
	omitted:    int, // chosen objects whose metadata read was denied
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
	durable := false,
) -> (^Store, Error) {
	return store_open_with_fault(base, root_rel, default_bucket, read_only, allocator, durable, {})
}

@(private)
store_open_with_fault :: proc(
	base: Trusted_Dir, root_rel, default_bucket: string, read_only: bool,
	allocator: runtime.Allocator, durable: bool, fault: Fault,
) -> (^Store, Error) {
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
	if durable && !read_only {
		e2 = sync_open_dirs(bfd, segs.n + 1, fault)
	}
	closed := sys_close(bfd) == 0
	if e2 != .None || (durable && !closed) {
		sys_close(rfd)
		return nil, e2 if e2 != .None else .Io
	}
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
	p.durable = durable
	p.fault = fault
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
