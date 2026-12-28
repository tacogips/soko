#+build darwin
package s3

import "core:c"
import "core:mem"
import "core:strings"
import posix "core:sys/posix"
import "../publish"
import "../publish/disk"

// ------------------------------------------------------------ staging

// Stage is a uniquely named private sibling of the destination. Cleanup is
// armed after creation and disarmed on rename or discard. Both
// C-string paths are allocated before the stage file exists, so discard and
// promote never allocate and cannot fail under allocator exhaustion.
Stage_Fault_Point :: enum {None, Close, Rename, Unlink, Sync}

// Test hooks borrowed for the synchronous stage lifetime, called on its owner thread.
Stage_Fault :: struct {
	point: Stage_Fault_Point,
	remaining, skip: int,
	deny_cleanup: bool,
	sync: disk.Sync_Proc,
	on_stage: proc(user: rawptr, stage: ^Stage),
	on_lock: proc(user: rawptr), // the table of a download with `resume` is open and not locked yet
	on_table: proc(user: rawptr, fd: c.int), // the table is locked, and the data file is open
	on_reuse: proc(user: rawptr, index, done: u64), // on a worker, before each block read from the data file
	user: rawptr,
}

Stage :: struct {
	fd:        c.int,
	path_c:    cstring, // owned
	dest_c:    cstring, // owned
	armed:     bool,
	open:      bool,
	allocator: mem.Allocator,
	pub: publish.State,
	parent_fd: c.int,
	climb: disk.Climb,
	fault: ^Stage_Fault,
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

// stage_prepare checks dest and ensures that its parent exists. The stage has no file yet; end it
// with stage_release. On an error nothing is held.
@(private)
stage_prepare :: proc(dest: string, allocator: mem.Allocator, durable: bool, fault: ^Stage_Fault) -> (Stage, Error) {
	s := Stage{fd = -1, allocator = allocator, parent_fd = -1, pub = publish.begin_replace(durable), fault = fault}
	if !valid_dest(dest) { return s, .Invalid_Input }
	dir, _ := split_parent(dest)
	dest_c, dest_error := cstr(dest, allocator)
	if dest_error != .None { return s, dest_error }
	s.dest_c = dest_c
	ready := false
	defer if !ready { stage_free(&s) }
	if e := mkdir_all(dir, allocator); e != .None { return {}, e }
	if durable {
		dir_c, e := cstr(dir, allocator)
		if e != .None { return {}, e }
		s.parent_fd, e = stage_open_parent(dir_c)
		delete(dir_c, allocator)
		if e != .None { return {}, e }
	}
	ready = true
	return s, .None
}

// stage_sibling returns the owned path of a file beside dest, which is valid.
@(private)
stage_sibling :: proc(dest, prefix, suffix: string, allocator: mem.Allocator) -> (cstring, Error) {
	dir, _ := split_parent(dest)
	bare := dir == "." && !strings.has_prefix(dest, "./")
	sep := "" if dir == "/" || bare else "/"
	name, ne := strings.concatenate({"" if bare else dir, sep, prefix, suffix}, allocator)
	if ne != nil { return nil, .Allocation }
	defer delete(name, allocator)
	return cstr(name, allocator)
}

// stage_create ensures the parent exists and exclusively creates a unique
// stage beside dest. It never opens or truncates dest. Every allocation for
// the stage happens before its file exists or is released by the same call.
stage_create :: proc(
	dest: string, allocator: mem.Allocator, durable := false, fault: ^Stage_Fault = nil,
) -> (Stage, Error) {
	s, prepare_error := stage_prepare(dest, allocator, durable, fault)
	if prepare_error != .None { return s, prepare_error }
	created := false
	defer if !created { stage_free(&s) }
	for _ in 0 ..< NAME_ATTEMPTS {
		h := random_hex16()
		cn, ce := stage_sibling(dest, STAGE_PREFIX, string(h[:]), allocator)
		if ce != .None { return {}, ce }
		flags := O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC
		fd: c.int
		if durable {
			fd = c.int(posix.openat(posix.FD(s.parent_fd), stage_leaf(cn), transmute(posix.O_Flags)flags, {.IRUSR, .IWUSR}))
		} else {
			fd = sys_open(cn, flags, c.int(0o600))
		}
		en := last_errno()
		if fd >= 0 {
			s.fd = fd
			s.path_c = cn
			s.armed = true
			s.open = true
			if fault != nil && fault.on_stage != nil { fault.on_stage(fault.user, &s) }
			created = true
			return s, .None
		}
		delete(cn, allocator)
		if en != EEXIST { return {}, .File_Io }
	}
	return {}, .File_Io
}

@(private = "file")
stage_open_parent :: proc(path: cstring) -> (c.int, Error) {
	for {
		fd := posix.open(path, {.DIRECTORY, .CLOEXEC})
		if fd >= 0 { return c.int(fd), .None }
		if posix.get_errno() != .EINTR { return -1, .File_Io }
	}
}

@(private)
stage_leaf :: proc(path: cstring) -> cstring {
	text := string(path)
	i := strings.last_index_byte(text, '/') + 1
	return cstring(raw_data(text[i:]))
}

@(private = "file")
stage_fault_fires :: proc(f: ^Stage_Fault, point: Stage_Fault_Point) -> bool {
	if f == nil || f.point != point || f.remaining <= 0 { return false }
	if f.skip > 0 {
		f.skip -= 1
		return false
	}
	f.remaining -= 1
	return true
}

// stage_close closes the descriptor once.
@(private = "file")
stage_close :: proc(s: ^Stage) -> bool {
	if !s.open { return true }
	s.open = false
	closed := sys_close(s.fd) == 0
	return !stage_fault_fires(s.fault, .Close) && closed
}

// stage_discard closes once and unlinks only the owned stage. Returns
// Cleanup_Failed when unlink failed; the caller keeps its original cause.
// It performs no allocation.
stage_discard :: proc(s: ^Stage) -> Error {
	res := Error.None
	if s.armed {
		if !stage_close(s) { res = .Cleanup_Failed }
		s.armed = false
		if !stage_unlink(s) { res = .Cleanup_Failed }
	}
	if !stage_free(s) { res = .Cleanup_Failed }
	return res
}

// stage_release closes the stage and leaves its file, if there is one, where it is.
@(private)
stage_release :: proc(s: ^Stage) {
	stage_close(s)
	s.armed = false
	stage_free(s)
}

@(private = "file")
fsync_retry :: proc(fd: c.int) -> bool {
	for {
		if sys_fsync(fd) == 0 { return true }
		if last_errno() != EINTR { return false }
	}
}

@(private = "file")
stage_unlink :: proc(s: ^Stage) -> bool {
	if stage_fault_fires(s.fault, .Unlink) || (s.fault != nil && s.fault.deny_cleanup) { return false }
	if !s.pub.durable { return sys_unlink(s.path_c) == 0 }
	for {
		if posix.unlinkat(posix.FD(s.parent_fd), stage_leaf(s.path_c), {}) == .OK { return true }
		if posix.get_errno() != .EINTR { return false }
	}
}

@(private = "file")
stage_rename :: proc(s: ^Stage) -> bool {
	if stage_fault_fires(s.fault, .Rename) { return false }
	if !s.pub.durable { return sys_rename(s.path_c, s.dest_c) == 0 }
	fd := posix.FD(s.parent_fd)
	for {
		if posix.renameat(fd, stage_leaf(s.path_c), fd, stage_leaf(s.dest_c)) == .OK { return true }
		if posix.get_errno() != .EINTR { return false }
	}
}

@(private = "file")
stage_sync :: proc(s: ^Stage, fd: c.int) -> bool {
	if s.fault != nil && s.fault.sync != nil { return s.fault.sync(s.fault.user, fd) == 0 }
	return disk.sync_full(fd) == 0
}

@(private = "file")
stage_sync_ancestor :: proc(s: ^Stage) -> publish.Result {
	if !s.climb.active {
		start, e := disk.climb_begin(s.parent_fd)
		if e != 0 { return .Failed }
		s.climb = start
	}
	step, _ := disk.climb_up(&s.climb)
	switch step {
	case .Up: return .Ok if stage_sync(s, s.climb.fd) else .Failed
	case .Boundary: return .Last if disk.climb_end(&s.climb) == 0 else .Failed
	case .Failed: return .Failed
	}
	return .Failed
}

// Performs exactly one operation and records its reported result. On a
// pre-rename failure the caller still owns the armed stage.
stage_step :: proc(s: ^Stage) -> (publish.Op, publish.Result) {
	op := s.pub.op
	result := publish.Result.Failed
	switch op {
	case .Sync_Data:
		if !stage_fault_fires(s.fault, .Sync) {
			ok := stage_sync(s, s.fd) if s.pub.durable else fsync_retry(s.fd)
			if ok { result = .Ok }
		}
	case .Close:
		if stage_close(s) { result = .Ok }
	case .Sync_Ancestor:
		result = stage_sync_ancestor(s)
	case .Rename:
		if stage_rename(s) {
			s.armed = false
			result = .Ok
		}
	case .Sync_Parent:
		synced := stage_sync(s, s.parent_fd)
		closed := sys_close(s.parent_fd) == 0
		s.parent_fd = -1
		if synced && closed { result = .Ok }
	case .Unlink, .Stop:
		return op, .Failed
	}
	publish.advance(&s.pub, result)
	if s.pub.op == .Stop && !s.armed { stage_free(s) }
	return op, result
}

stage_promote :: proc(s: ^Stage) -> Error {
	if !s.armed || s.pub.op == .Stop { return .Invalid_Input }
	for s.pub.op != .Stop {
		_, result := stage_step(s)
		if result == .Failed { return .File_Io }
	}
	return .None
}

@(private = "file")
stage_free :: proc(s: ^Stage) -> bool {
	ok := disk.climb_end(&s.climb) == 0
	if s.pub.durable && s.parent_fd >= 0 {
		if sys_close(s.parent_fd) != 0 { ok = false }
		s.parent_fd = -1
	}
	if s.path_c != nil { delete(s.path_c, s.allocator) }
	if s.dest_c != nil { delete(s.dest_c, s.allocator) }
	s.path_c = nil
	s.dest_c = nil
	return ok
}
