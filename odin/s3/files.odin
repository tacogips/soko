#+build darwin
package s3

import "core:c"
import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "../sigv4"

// File operations: upload snapshots and staged downloads (design.md "Ranges
// and files"). Every descriptor is closed exactly once and every owned stage
// is unlinked at most once. Cleanup paths never allocate.

SCRATCH_BYTES :: 64 * 1024
STAGE_PREFIX :: ".soko-s3-stage-"
SNAPSHOT_PREFIX :: ".soko-s3-snap-"
NAME_ATTEMPTS :: 8

@(private = "file")
random_hex16 :: proc() -> [16]u8 {
	raw: [8]u8
	sys_arc4random_buf(&raw, uint(len(raw)))
	out: [16]u8
	sigv4.hex_lower(raw[:], out[:])
	return out
}

@(private = "file")
cstr :: proc(s: string, allocator: mem.Allocator) -> (c: cstring, err: Error) {
	for b in transmute([]u8)s { if b == 0 { return nil, .Invalid_Input } }
	r, e := strings.clone_to_cstring(s, allocator)
	if e != nil { return nil, .Allocation }
	return r, .None
}

@(private = "file")
write_all_fd :: proc(fd: c.int, data: []u8) -> bool {
	rest := data
	for len(rest) > 0 {
		n := sys_write(fd, raw_data(rest), uint(len(rest)))
		if n < 0 {
			if last_errno() == EINTR { continue }
			return false
		}
		if n == 0 { return false } // zero progress fails
		rest = rest[n:]
	}
	return true
}

// ------------------------------------------------------------ snapshot

// File_Snapshot is a private, unlinked copy of a source file's bounded extent
// plus its SHA-256. The unlinked file disappears when the descriptor closes,
// so scratch is removed on every path.
File_Snapshot :: struct {
	fd:     c.int,
	length: u64,
	digest: [64]u8, // lowercase hex
}

snapshot_close :: proc(s: ^File_Snapshot) {
	if s.fd >= 0 { sys_close(s.fd) }
	s.fd = -1
}

// snapshot_file copies a regular source file (at most max_bytes) into a
// private snapshot in scratch_dir and hashes it. Short reads, oversize or
// snapshot failures are errors; nothing is left behind.
snapshot_file :: proc(
	path: string,
	max_bytes: u64,
	scratch_dir: string,
	allocator: mem.Allocator,
) -> (snap: File_Snapshot, err: Error) {
	snap.fd = -1
	cp := cstr(path, allocator) or_return
	defer delete(cp, allocator)
	src := sys_open(cp, O_RDONLY | O_CLOEXEC)
	if src < 0 { return snap, .File_Io }
	defer sys_close(src)

	st: Stat
	if sys_fstat(src, &st) != 0 { return snap, .File_Io }
	if (st.mode & S_IFMT) != S_IFREG || st.size < 0 { return snap, .File_Io }
	size := u64(st.size)
	if size > max_bytes { return snap, .Limit }
	if size > u64(max(i64)) { return snap, .Limit }

	dir := scratch_dir if len(scratch_dir) > 0 else "/tmp"
	fd: c.int = -1
	for _ in 0 ..< NAME_ATTEMPTS {
		h := random_hex16()
		name, ne := strings.concatenate({strings.trim_right(dir, "/"), "/", SNAPSHOT_PREFIX, string(h[:])}, allocator)
		if ne != nil { return snap, .Allocation }
		cn, ce := cstr(name, allocator)
		delete(name, allocator)
		if ce != .None { return snap, ce }
		fd = sys_open(cn, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, c.int(0o600))
		e := last_errno()
		unlinked := true
		if fd >= 0 { unlinked = sys_unlink(cn) == 0 } // anonymous from here on
		delete(cn, allocator)
		if fd >= 0 && !unlinked {
			// A named scratch file that cannot be removed would be left behind.
			sys_close(fd)
			return snap, .File_Io
		}
		if fd >= 0 { break }
		if e != EEXIST { return snap, .File_Io }
	}
	if fd < 0 { return snap, .File_Io }
	defer if err != .None { sys_close(fd) }

	scratch, merr := make([]u8, SCRATCH_BYTES, allocator)
	if merr != nil { return snap, .Allocation }
	defer {
		mem.zero_explicit(raw_data(scratch), len(scratch))
		delete(scratch, allocator)
	}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	copied: u64
	for copied < size {
		want := min(u64(len(scratch)), size - copied)
		n := sys_read(src, raw_data(scratch), uint(want))
		if n < 0 {
			if last_errno() == EINTR { continue }
			return snap, .File_Io
		}
		if n == 0 { return snap, .File_Io } // short read: the source shrank
		chunk := scratch[:n]
		if !write_all_fd(fd, chunk) { return snap, .File_Io }
		sha2.update(&ctx, chunk)
		copied += u64(n)
	}
	sum: [32]u8
	sha2.final(&ctx, sum[:])
	sigv4.hex_lower(sum[:], snap.digest[:])
	snap.fd = fd
	snap.length = size
	return snap, .None
}

// ------------------------------------------------------------ staging

// Stage is a uniquely named private sibling of the destination. Cleanup is
// armed only after successful creation and disarmed only on promotion. Both
// C-string paths are allocated before the stage file exists, so discard and
// promote never allocate and cannot fail under allocator exhaustion.
Stage :: struct {
	fd:        c.int,
	path_c:    cstring, // owned
	dest_c:    cstring, // owned
	armed:     bool,
	open:      bool,
	allocator: mem.Allocator,
}

@(private = "file")
split_parent :: proc(p: string) -> (dir: string, ok: bool) {
	i := strings.last_index_byte(p, '/')
	if i < 0 { return ".", len(p) > 0 }
	if i == 0 { return "/", len(p) > 1 }
	return p[:i], i + 1 < len(p)
}

// valid_dest checks a destination path without I/O or allocation: no NUL byte
// and a final component that is not empty, "." or "..".
valid_dest :: proc(dest: string) -> bool {
	for b in transmute([]u8)dest { if b == 0 { return false } }
	_, ok := split_parent(dest)
	if !ok { return false }
	i := strings.last_index_byte(dest, '/')
	name := dest[i + 1:]
	return name != "." && name != ".."
}

@(private = "file")
mkdir_all :: proc(dir: string, allocator: mem.Allocator) -> Error {
	if dir == "." || dir == "/" || len(dir) == 0 { return .None }
	for i in 1 ..= len(dir) {
		if i == len(dir) || dir[i] == '/' {
			part := dir[:i]
			cp, e := cstr(part, allocator)
			if e != .None { return e }
			r := sys_mkdir(cp, 0o755)
			en := last_errno()
			delete(cp, allocator)
			if r != 0 && en != EEXIST { return .File_Io }
		}
	}
	return .None
}

// stage_create ensures the parent exists and exclusively creates a unique
// stage beside dest. It never opens or truncates dest. Every allocation for
// the stage happens before its file exists or is released by the same call.
stage_create :: proc(dest: string, allocator: mem.Allocator) -> (s: Stage, err: Error) {
	s.fd = -1
	s.allocator = allocator
	if !valid_dest(dest) { return s, .Invalid_Input }
	dir, _ := split_parent(dest)
	dest_c := cstr(dest, allocator) or_return
	if e := mkdir_all(dir, allocator); e != .None {
		delete(dest_c, allocator)
		return s, e
	}
	// The stage sits beside dest: same directory, so rename is atomic.
	bare := dir == "." && !strings.has_prefix(dest, "./")
	sep := "" if dir == "/" else "/"
	for _ in 0 ..< NAME_ATTEMPTS {
		h := random_hex16()
		name: string
		ne: mem.Allocator_Error
		if bare {
			name, ne = strings.concatenate({STAGE_PREFIX, string(h[:])}, allocator)
		} else {
			name, ne = strings.concatenate({dir, sep, STAGE_PREFIX, string(h[:])}, allocator)
		}
		if ne != nil { delete(dest_c, allocator); return s, .Allocation }
		cn, ce := cstr(name, allocator)
		delete(name, allocator)
		if ce != .None { delete(dest_c, allocator); return s, ce }
		fd := sys_open(cn, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, c.int(0o600))
		en := last_errno()
		if fd >= 0 {
			s.fd = fd
			s.path_c = cn
			s.dest_c = dest_c
			s.armed = true
			s.open = true
			return s, .None
		}
		delete(cn, allocator)
		if en != EEXIST { delete(dest_c, allocator); return s, .File_Io }
	}
	delete(dest_c, allocator)
	return s, .File_Io
}

// stage_close closes the descriptor once.
@(private = "file")
stage_close :: proc(s: ^Stage) -> bool {
	if !s.open { return true }
	s.open = false
	return sys_close(s.fd) == 0
}

// stage_discard closes once and unlinks only the owned stage. Returns
// Cleanup_Failed when unlink failed; the caller keeps its original cause.
// It performs no allocation.
stage_discard :: proc(s: ^Stage) -> Error {
	res := Error.None
	if s.armed {
		if !stage_close(s) { res = .Cleanup_Failed }
		s.armed = false
		if sys_unlink(s.path_c) != 0 { res = .Cleanup_Failed }
	}
	stage_free(s)
	return res
}

@(private = "file")
fsync_retry :: proc(fd: c.int) -> bool {
	for {
		if sys_fsync(fd) == 0 { return true }
		if last_errno() != EINTR { return false }
	}
}

// stage_promote flushes, closes and atomically renames the stage over the
// destination. It allocates nothing. Cleanup is disarmed only on success; on
// failure the stage stays armed so the caller discards it.
stage_promote :: proc(s: ^Stage) -> Error {
	if !s.armed { return .Invalid_Input }
	if !fsync_retry(s.fd) { return .File_Io }
	if !stage_close(s) { return .File_Io }
	if sys_rename(s.path_c, s.dest_c) != 0 { return .File_Io }
	s.armed = false
	stage_free(s)
	return .None
}

@(private = "file")
stage_free :: proc(s: ^Stage) {
	if s.path_c != nil { delete(s.path_c, s.allocator) }
	if s.dest_c != nil { delete(s.dest_c, s.allocator) }
	s.path_c = nil
	s.dest_c = nil
}

// Returns an owned, exact-length copy of a regular file. A read beyond the
// original extent detects growth without increasing the allocation.
@(private)
read_bounded_file :: proc(path: string, cap_bytes: int, allocator: mem.Allocator) -> ([]u8, Error) {
	cp, path_error := cstr(path, allocator)
	if path_error != .None { return nil, path_error }
	defer delete(cp, allocator)
	fd := sys_open(cp, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
	if fd < 0 { return nil, .File_Io }
	data, err := read_bounded_fd(fd, cap_bytes, allocator)
	closed := sys_close(fd) == 0
	if err != .None { return nil, err }
	if !closed {
		delete(data, allocator)
		return nil, .File_Io
	}
	return data, .None
}

@(private = "file")
read_bounded_fd :: proc(fd: c.int, cap_bytes: int, allocator: mem.Allocator) -> ([]u8, Error) {
	st: Stat
	if sys_fstat(fd, &st) != 0 || st.mode & S_IFMT != S_IFREG || st.size < 0 { return nil, .File_Io }
	if st.size > i64(cap_bytes) { return nil, .Limit }
	data, ae := make([]u8, int(st.size), allocator)
	if ae != nil { return nil, .Allocation }
	valid := false
	defer if !valid { delete(data, allocator) }
	for offset := 0; offset < len(data); {
		n := sys_read(fd, raw_data(data[offset:]), uint(len(data)) - uint(offset))
		if n < 0 && last_errno() == EINTR { continue }
		if n <= 0 { return nil, .File_Io }
		offset += n
	}
	extra: u8
	for {
		n := sys_read(fd, &extra, 1)
		if n < 0 && last_errno() == EINTR { continue }
		if n < 0 { return nil, .File_Io }
		if n > 0 { return nil, .Limit if st.size == i64(cap_bytes) else .File_Io }
		break
	}
	valid = true
	return data, .None
}

@(private)
stage_length :: proc(stage: ^Stage) -> (u64, Error) {
	st: Stat
	if sys_fstat(stage.fd, &st) != 0 || st.size < 0 { return 0, .File_Io }
	return u64(st.size), .None
}

// The caller has checked the stage length. It owns the descriptor throughout
// the read. Invalid_Input signals cancellation.
@(private)
stage_sha256 :: proc(stage: ^Stage, length: u64, opts: ^Parallel_Options) -> ([64]u8, Error) {
	buffer: [SCRATCH_BYTES]u8
	hash: sha2.Context_256
	sha2.init_256(&hash)
	next_poll: u64
	for offset := u64(0); offset < length; {
		if offset >= next_poll {
			if download_cancelled(opts) { return {}, .Invalid_Input }
			next_poll = offset + (1 << 20)
		}
		count := min(u64(len(buffer)), length - offset, next_poll - offset)
		n := sys_pread(stage.fd, &buffer, uint(count), i64(offset))
		if n < 0 && last_errno() == EINTR { continue }
		if n <= 0 { return {}, .File_Io }
		sha2.update(&hash, buffer[:n])
		offset += u64(n)
	}
	digest: [32]u8
	sha2.final(&hash, digest[:])
	out: [64]u8
	sigv4.hex_lower(digest[:], out[:])
	return out, .None
}

// The caller owns the descriptor and has bounded offset + len(data) by max(i64).
@(private)
pwrite_all :: proc(fd: c.int, offset: u64, data: []u8) -> bool {
	written := 0
	for written < len(data) {
		rest := data[written:]
		n := sys_pwrite(fd, raw_data(rest), uint(len(rest)), i64(offset + u64(written)))
		if n < 0 && last_errno() == EINTR { continue }
		if n <= 0 { return false }
		written += n
	}
	return true
}
