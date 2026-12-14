#+build darwin
package s3

import "core:c"
import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "../sigv4"

// File operations: upload snapshots and staged downloads (design.md "Ranges
// and files"). Every descriptor is closed exactly once and every owned stage
// is unlinked at most once.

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
		name := strings.concatenate({strings.trim_right(dir, "/"), "/", SNAPSHOT_PREFIX, string(h[:])}, allocator)
		cn, ce := cstr(name, allocator)
		if ce != .None { delete(name, allocator); return snap, ce }
		fd = sys_open(cn, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, c.int(0o600))
		e := last_errno()
		if fd >= 0 { sys_unlink(cn) } // anonymous from here on
		delete(cn, allocator)
		delete(name, allocator)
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
// armed only after successful creation and disarmed only on promotion.
Stage :: struct {
	fd:        c.int,
	path:      string, // owned
	dest:      string, // owned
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
// stage beside dest. It never opens or truncates dest.
stage_create :: proc(dest: string, allocator: mem.Allocator) -> (s: Stage, err: Error) {
	s.fd = -1
	s.allocator = allocator
	dir, ok := split_parent(dest)
	if !ok { return s, .Invalid_Input }
	if e := mkdir_all(dir, allocator); e != .None { return s, e }
	for _ in 0 ..< NAME_ATTEMPTS {
		h := random_hex16()
		prefix := "" if dir == "." && !strings.has_prefix(dest, "./") else strings.concatenate({dir, "/"}, allocator)
		name := strings.concatenate({prefix, STAGE_PREFIX, string(h[:])}, allocator)
		if len(prefix) > 0 { delete(prefix, allocator) }
		cn, ce := cstr(name, allocator)
		if ce != .None { delete(name, allocator); return s, ce }
		fd := sys_open(cn, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, c.int(0o600))
		en := last_errno()
		delete(cn, allocator)
		if fd >= 0 {
			d, de := strings.clone(dest, allocator)
			if de != nil {
				sys_close(fd)
				cn2, _ := cstr(name, allocator)
				sys_unlink(cn2)
				delete(cn2, allocator)
				delete(name, allocator)
				return s, .Allocation
			}
			s.fd = fd
			s.path = name
			s.dest = d
			s.armed = true
			s.open = true
			return s, .None
		}
		delete(name, allocator)
		if en != EEXIST { return s, .File_Io }
	}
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
stage_discard :: proc(s: ^Stage) -> Error {
	if !s.armed {
		stage_free(s)
		return .None
	}
	stage_close(s)
	s.armed = false
	res := Error.None
	cp, ce := cstr(s.path, s.allocator)
	if ce != .None {
		res = .Cleanup_Failed
	} else {
		if sys_unlink(cp) != 0 { res = .Cleanup_Failed }
		delete(cp, s.allocator)
	}
	stage_free(s)
	return res
}

// stage_promote flushes, closes and atomically renames the stage over the
// destination. Cleanup is disarmed only on success.
stage_promote :: proc(s: ^Stage) -> Error {
	if !s.armed { return .Invalid_Input }
	if sys_fsync(s.fd) != 0 { return .File_Io }
	if !stage_close(s) { return .File_Io }
	from, e1 := cstr(s.path, s.allocator)
	if e1 != .None { return e1 }
	defer delete(from, s.allocator)
	to, e2 := cstr(s.dest, s.allocator)
	if e2 != .None { return e2 }
	defer delete(to, s.allocator)
	if sys_rename(from, to) != 0 { return .File_Io }
	s.armed = false
	stage_free(s)
	return .None
}

@(private = "file")
stage_free :: proc(s: ^Stage) {
	if len(s.path) > 0 { delete(s.path, s.allocator) }
	if len(s.dest) > 0 { delete(s.dest, s.allocator) }
	s.path = ""
	s.dest = ""
}
