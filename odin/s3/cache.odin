#+build darwin
package s3

// A small cache of whole answers in a directory. Every call asks the server; the stored bytes are
// given only after a 304 to a request that named their strong ETag. The decision is `after_get` of the
// proved package ./partial. ./replay_cache runs traces of specs/cache.qnt through this code.

import "core:c"
import "core:mem"
import "core:strings"
import posix "core:sys/posix"
import "partial"

DEFAULT_CACHE_ENTRY :: u64(64 << 20)

Cache_Options :: struct {
	scope:     string, // separates callers that share a directory; part of the name of every entry
	max_entry: u64, // most body bytes of an entry; zero: DEFAULT_CACHE_ENTRY. Above max(int)/2: Invalid_Input
}

// Cache is private. After cache_open it is only read, so several threads may use it at once; the
// clients that they use need an allocator that allows this. cache_close needs it alone.
Cache :: struct {
	open:      bool,
	dir:       string, // owned
	scope:     string, // owned
	max_entry: u64,
	allocator: mem.Allocator,
}

Cache_Trouble :: enum u8 {
	None,
	Damaged, // an entry was not whole, or not the one of its name
	Read_Failed,
	Write_Failed,
	Cleanup_Failed, // a file that was begun could not be removed; cache_clear removes it
}

Cached_Options :: struct {
	range:     Maybe(Range_Spec),
	max_bytes: u64, // zero selects the client response cap
}

Cached_Result :: struct {
	using got: Get_Result, // owned by the client allocator
	hit:       bool, // the bytes came from the directory
	stored:    bool, // this call wrote an entry
	trouble:   Cache_Trouble, // the last thing that went wrong with the cache; the bytes are right
}

cached_result_destroy :: proc(r: ^Cached_Result, allocator: mem.Allocator) {
	get_result_destroy(&r.got, allocator)
	r^ = {}
}

// cache_open takes a directory of this user, and makes it (0700) if it is not there. One that is a
// link, belongs to somebody else or can be written by others is Invalid_Input: its files are trusted.
cache_open :: proc(k: ^Cache, dir: string, opts: Cache_Options = {}, allocator := context.allocator) -> Error {
	k^ = {}
	if len(dir) == 0 || opts.max_entry > u64(max(int) / 2) { return .Invalid_Input }
	path := strings.trim_right(dir, "/") // a link with a slash behind it would be followed
	if path == "" { path = "/" }
	path_c := cstr(path, allocator) or_return
	defer delete(path_c, allocator)
	if i := strings.last_index_byte(path, '/'); i > 0 { mkdir_all(path[:i], allocator) or_return }
	if sys_mkdir(path_c, 0o700) != 0 && last_errno() != EEXIST { return .File_Io }
	st: posix.stat_t
	if posix.lstat(path_c, &st) != .OK { return .File_Io }
	if !posix.S_ISDIR(st.st_mode) || st.st_uid != posix.geteuid() || st.st_mode & {.IWGRP, .IWOTH} != {} { return .Invalid_Input }

	n := Cache{open = true, max_entry = opts.max_entry if opts.max_entry > 0 else DEFAULT_CACHE_ENTRY, allocator = allocator}
	n.dir = dup(path, allocator) or_return
	scope, e := dup(opts.scope, allocator)
	if e != .None {
		cache_close(&n)
		return e
	}
	n.scope = scope
	k^ = n
	return .None
}

// cache_close removes no file. It may be called after a failed cache_open, and twice.
cache_close :: proc(k: ^Cache) {
	free_str(k.dir, k.allocator)
	free_str(k.scope, k.allocator)
	k^ = {}
}

@(private = "file")
Leaf :: [ENTRY_LEAF + 1]u8 // with the zero byte; the name of a stage is shorter

// is_ours says whether a file name has the form of an entry or of a stage.
@(private = "file")
is_ours :: proc(name: string) -> bool {
	digits: string
	switch {
	case len(name) == ENTRY_LEAF && strings.has_prefix(name, CACHE_PREFIX): digits = name[len(CACHE_PREFIX):]
	case len(name) == len(STAGE_PREFIX) + 16 && strings.has_prefix(name, STAGE_PREFIX): digits = name[len(STAGE_PREFIX):]
	case: return false
	}
	for ch in transmute([]u8)digits {
		if (ch < '0' || ch > '9') && (ch < 'a' || ch > 'f') { return false }
	}
	return true
}

// cache_clear removes every entry and every forgotten stage, and nothing else. It goes on after a
// failure and then returns File_Io.
cache_clear :: proc(k: ^Cache) -> (removed: int, err: Error) {
	if !k.open { return 0, .Invalid_Input }
	path_c := cstr(k.dir, k.allocator) or_return
	defer delete(path_c, k.allocator)
	fd := posix.open(path_c, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 { return 0, .None if posix.get_errno() == .ENOENT else .File_Io }
	stream := posix.fdopendir(fd)
	if stream == nil {
		sys_close(c.int(fd))
		return 0, .File_Io
	}
	defer posix.closedir(stream) // and with it fd

	// All names first: removing files while a directory is read can hide others.
	leaves, ae := make([dynamic]Leaf, 0, 16, k.allocator)
	if ae != nil { return 0, .Allocation }
	defer delete(leaves)
	for {
		posix.set_errno(.NONE)
		entry := posix.readdir(stream)
		if entry == nil {
			if posix.get_errno() != .NONE { err = .File_Io }
			break
		}
		name := string(cstring(&entry.d_name[0]))
		if !is_ours(name) { continue }
		leaf: Leaf
		copy(leaf[:ENTRY_LEAF], name)
		if _, e := append(&leaves, leaf); e != nil { return 0, .Allocation }
	}
	for &leaf in leaves {
		for {
			if posix.unlinkat(fd, cstring(&leaf[0]), {}) == .OK {
				removed += 1
				break
			}
			reason := posix.get_errno()
			if reason == .EINTR { continue }
			if reason != .ENOENT { err = .File_Io } // else somebody else was faster
			break
		}
	}
	return removed, err
}

// cache_path returns the owned path of an entry.
@(private = "file")
cache_path :: proc(k: ^Cache, digest: Digest, allocator: mem.Allocator) -> (string, Error) {
	leaf := entry_leaf(digest)
	path, e := strings.concatenate({k.dir, "" if k.dir == "/" else "/", string(leaf[:])}, allocator)
	return path, .None if e == nil else .Allocation
}

// get_object_cached is get_object_bytes with a cache directory. It always asks the server, and gives
// the stored bytes only if the server says that they are still those of the object. Nothing that goes
// wrong with the directory makes the call fail: `trouble` says what it was. `meta` of a hit is that of
// the answer that brought the bytes.
get_object_cached :: proc(
	c: ^Client,
	k: ^Cache,
	bucket, key: string,
	opts: Cached_Options = {},
	fail: ^Failure = nil,
) -> (res: Cached_Result, err: Error) {
	if e := authorize(c, .Get_Object, fail); e != .None { return {}, e }
	if !k.open { return {}, set_fail(c, fail, .Get_Object, .Invalid_Input, 0, "", "", 0) }

	digest := entry_digest({
		endpoint = c.endpoint, addressing = c.addressing, auth = c.auth, access_key = c.access_key, token = c.token,
		scope = k.scope, bucket = bucket, key = key, range = opts.range,
	})
	trouble: Cache_Trouble
	old: Stored
	defer entry_drop(&old, c.allocator)
	path, pe := cache_path(k, digest, c.allocator)
	defer free_str(path, c.allocator)
	if pe != .None { trouble = .Read_Failed }
	if path != "" {
		most := min(k.max_entry, c.max_resp)
		if opts.max_bytes > 0 { most = min(most, opts.max_bytes) }
		path_c, ce := cstr(path, c.allocator)
		if ce == .None {
			old, trouble = entry_read(path_c, digest, most, c.allocator)
			delete(path_c, c.allocator)
		} else {
			trouble = .Read_Failed
		}
	}

	wish := Get_Options{range = opts.range, max_bytes = opts.max_bytes}
	if old.found { wish.if_none_match = old.quoted }
	other: bool
	got, e := get_bytes(c, bucket, key, wish, fail, &other)
	next := partial.after_get(e == .None, e == .Not_Modified, old.found, other)
	if next == .Ask_Plain {
		entry_drop(&old, c.allocator)
		if fail != nil { failure_destroy(fail) }
		wish.if_none_match = nil
		got, e = get_bytes(c, bucket, key, wish, fail, nil)
		next = partial.after_get(e == .None, e == .Not_Modified, false, false)
	}
	switch next {
	case .Give_Stored:
		if fail != nil { failure_destroy(fail) }
		res = Cached_Result{got = old.got, hit = true, trouble = trouble}
		old.got = {} // moved
		return res, .None
	case .Give_New:
		entry_drop(&old, c.allocator)
		stored: bool
		if path != "" {
			write_trouble: Cache_Trouble
			stored, write_trouble = entry_write(path, digest, &got, k.max_entry, c.allocator, c.stage_fault)
			if write_trouble != .None { trouble = write_trouble }
		}
		return Cached_Result{got = got, stored = stored, trouble = trouble}, .None
	case .Ask_Plain, .Fail:
	}
	return {}, e
}
