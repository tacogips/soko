#+build darwin
package s3

// Downloads that a later call can go on with. Beside the destination lie the data file and a
// table with one entry for each part. An entry is a hash over the download, the part number and
// the bytes (partial_id.odin), and a part is used again only if the bytes read from the data file
// give the same hash. So no order of writes matters and nothing is synced before publication.
//
// Whoever holds the lock on the table owns both files. The table is never renamed and is the last
// file to go, so the lock lasts from the opening until nothing of the download is left to do.
// ./replay_resume runs traces of specs/resume.qnt through this code.

import "core:c"
import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:sync"
import posix "core:sys/posix"
import "../sigv4"
import "partial"
import "parts"

RESUME_PREFIX :: ".soko-s3-part-"
RESUME_TABLE :: ".table"

@(private = "file")
RESUME_NAME :: len(RESUME_PREFIX) + 32

@(private = "file")
File_Id :: struct {
	dev: i32,
	ino: u64,
}

@(private)
Resume :: struct {
	active:    bool, // the files are ours; otherwise nothing below is set
	dir:       c.int, // the parent directory (owned), or -1: names are paths as the caller wrote them
	table_fd:  c.int, // owned, and with it the lock
	table_c:   cstring, // owned
	table:     File_Id,
	data:      File_Id,
	fault:     ^Stage_Fault, // lifetime: borrowed from the client
	allocator: mem.Allocator,
}

@(private = "file")
resume_name :: proc(dest: string) -> [RESUME_NAME]u8 {
	leaf := dest[strings.last_index_byte(dest, '/') + 1:]
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, transmute([]u8)leaf)
	digest: Digest
	sha2.final(&h, digest[:])
	out: [RESUME_NAME]u8
	copy(out[:], RESUME_PREFIX)
	sigv4.hex_lower(digest[:16], out[len(RESUME_PREFIX):])
	return out
}

// place gives the arguments of the *at calls for a file beside the destination.
@(private = "file")
place :: proc(dir: c.int, path: cstring) -> (posix.FD, cstring) {
	if dir < 0 { return posix.AT_FDCWD, path }
	return posix.FD(dir), stage_leaf(path)
}

Named :: enum {Same, Other, Missing, Unknown}

// named says whether the path still leads to this file. A link is another file.
@(private = "file")
named :: proc(dir: c.int, path: cstring, id: File_Id) -> Named {
	at, name := place(dir, path)
	st: posix.stat_t
	for posix.fstatat(at, name, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		#partial switch posix.get_errno() {
		case .EINTR: continue
		case .ENOENT, .ENOTDIR: return .Missing
		}
		return .Unknown
	}
	return .Same if (File_Id{i32(st.st_dev), u64(st.st_ino)}) == id else .Other
}

@(private = "file")
unlink_beside :: proc(dir: c.int, path: cstring) -> bool {
	at, name := place(dir, path)
	for {
		if posix.unlinkat(at, name, {}) == .OK { return true }
		#partial switch posix.get_errno() {
		case .EINTR: continue
		case .ENOENT: return true
		}
		return false
	}
}

// remove_ours removes a file unless the path leads somewhere else by now.
@(private = "file")
remove_ours :: proc(dir: c.int, path: cstring, id: File_Id) -> bool {
	switch named(dir, path, id) {
	case .Same: return unlink_beside(dir, path)
	case .Other, .Missing: return true // nothing of ours has this name
	case .Unknown:
	}
	return false
}

@(private = "file")
Own_File :: struct {
	fd:      c.int,
	id:      File_Id,
	created: bool,
}

@(private = "file")
Own_State :: enum {
	Ours,
	Busy, // another call holds the lock
	Foreign, // not a private regular file of this user, or it cannot be opened or locked
}

// open_own opens or creates a file that nobody else can read or write, and takes its lock if asked.
// A holder that ends removes the name while it has the lock, so after the lock the name is looked at
// again. On every result but Ours nothing is open, and a file that was created is gone.
@(private = "file")
open_own :: proc(dir: c.int, path: cstring, lock: bool, fault: ^Stage_Fault = nil) -> (Own_File, Own_State) {
	at, name := place(dir, path)
	flags := O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
	for _ in 0 ..< NAME_ATTEMPTS {
		f := Own_File{fd = c.int(posix.openat(at, name, transmute(posix.O_Flags)flags))}
		if f.fd < 0 && posix.get_errno() == .ENOENT {
			f.created = true
			f.fd = c.int(posix.openat(at, name, transmute(posix.O_Flags)(flags | O_CREAT | O_EXCL), {.IRUSR, .IWUSR}))
		}
		if f.fd < 0 {
			#partial switch posix.get_errno() {
			case .EINTR, .EEXIST, .ENOENT: continue
			}
			return {}, .Foreign
		}
		if lock && fault != nil && fault.on_lock != nil { fault.on_lock(fault.user) }
		locked := !lock || sys_flock(f.fd, LOCK_EX | LOCK_NB) == 0
		if !locked && last_errno() == EWOULDBLOCK {
			sys_close(f.fd)
			return {}, .Busy
		}
		st: Stat
		known := locked && sys_fstat(f.fd, &st) == 0
		f.id = {st.dev, st.ino}
		where_now := named(dir, path, f.id)
		if known && (where_now == .Missing || where_now == .Other) { // the holder has just ended
			sys_close(f.fd)
			continue
		}
		private := st.mode & S_IFMT == S_IFREG && st.nlink == 1 && st.uid == u32(posix.geteuid()) && st.mode & 0o077 == 0
		if known && where_now == .Same && private { return f, .Ours }
		if f.created { unlink_beside(dir, path) }
		sys_close(f.fd)
		return {}, .Foreign
	}
	return {}, .Busy
}

@(private = "file")
truncate_to :: proc(fd: c.int, length: u64) -> bool {
	for {
		if posix.ftruncate(posix.FD(fd), posix.off_t(length)) == .OK { return true }
		if posix.get_errno() != .EINTR { return false }
	}
}

// resume_close ends the lock. It allocates nothing and may be called again.
@(private = "file")
resume_close :: proc(r: ^Resume) {
	if r.table_fd >= 0 { sys_close(r.table_fd) }
	if r.dir >= 0 { sys_close(r.dir) }
	if r.table_c != nil { delete(r.table_c, r.allocator) }
	r^ = {dir = -1, table_fd = -1}
}

// resume_paths names both files. Nothing is allocated after it.
@(private = "file")
resume_paths :: proc(dest: string, allocator: mem.Allocator) -> (data, table: cstring, err: Error) {
	name := resume_name(dest)
	first, e := stage_sibling(dest, string(name[:]), "", allocator)
	if e != .None { return nil, nil, e }
	second, te := stage_sibling(dest, string(name[:]), RESUME_TABLE, allocator)
	if te != .None {
		delete(first, allocator)
		return nil, nil, te
	}
	return first, second, .None
}

// resume_open takes the files of a download to dest, and gives the data file the wanted length. The
// stage is the data file: stage_promote publishes it. If the files cannot be used, active is false,
// nothing is held or left behind, and the caller goes on with stage_create.
@(private)
resume_open :: proc(
	dest: string, length: u64, allocator: mem.Allocator, durable: bool, fault: ^Stage_Fault,
) -> (Resume, Stage, Error) {
	s, e := stage_prepare(dest, allocator, durable, fault)
	if e != .None { return {}, {}, e }
	r := Resume{dir = -1, table_fd = -1, fault = fault, allocator = allocator}
	taken := false
	defer if !taken { // both are locals of this call
		resume_close(&r)
		stage_release(&s)
	}
	s.path_c, r.table_c, e = resume_paths(dest, allocator)
	if e != .None { return {}, {}, e }
	if durable {
		// The stage closes its descriptor of the parent before the table goes.
		r.dir = c.int(posix.openat(posix.FD(s.parent_fd), ".", {.DIRECTORY, .CLOEXEC}))
		if r.dir < 0 { return {}, {}, .None }
	}

	table, table_state := open_own(r.dir, r.table_c, true, fault)
	if table_state != .Ours { return {}, {}, .None }
	r.table_fd, r.table = table.fd, table.id
	data, data_state := open_own(r.dir, s.path_c, false)
	if data_state != .Ours {
		if table.created { unlink_beside(r.dir, r.table_c) }
		return {}, {}, .None
	}
	s.fd, s.open, r.data = data.fd, true, data.id
	if !truncate_to(s.fd, length) {
		if data.created { unlink_beside(r.dir, s.path_c) }
		if table.created { unlink_beside(r.dir, r.table_c) }
		return {}, {}, .None
	}
	s.armed, r.active, taken = true, true, true
	if fault != nil && fault.on_table != nil { fault.on_table(fault.user, r.table_fd) }
	if fault != nil && fault.on_stage != nil { fault.on_stage(fault.user, &s) }
	return r, s, .None
}

// resume_ours says whether both names still lead to the files that this call has filled.
@(private)
resume_ours :: proc(r: ^Resume, s: ^Stage) -> bool {
	return named(r.dir, s.path_c, r.data) == .Same && named(r.dir, r.table_c, r.table) == .Same
}

// resume_end is called once, when every worker has been joined and nothing is left to publish.
// kept: a later call can go on with the parts. clean: every file that had to go is gone.
@(private)
resume_end :: proc(r: ^Resume, s: ^Stage, mismatch: bool) -> (kept, clean: bool) {
	clean = true
	jammed := r.fault != nil && r.fault.deny_cleanup
	switch partial.leave(!s.armed, mismatch) {
	case .Both:
		kept = resume_ours(r, s)
		stage_release(s)
	case .Data: // renamed, and the stage has been released
		clean = !jammed && remove_ours(r.dir, r.table_c, r.table)
	case .None:
		truncate_to(r.table_fd, 0) // if a file cannot be removed, its parts are not found again
		clean = !jammed && remove_ours(r.dir, s.path_c, r.data)
		clean = !jammed && remove_ours(r.dir, r.table_c, r.table) && clean
		stage_release(s)
	}
	resume_close(r)
	return
}

// ------------------------------------------------------------ parts

@(private = "file")
pread_all :: proc(fd: c.int, offset: u64, out: []u8) -> bool {
	for got := 0; got < len(out); {
		rest := out[got:]
		n := sys_pread(fd, raw_data(rest), uint(len(rest)), i64(offset + u64(got)))
		if n < 0 && last_errno() == EINTR { continue }
		if n <= 0 { return false }
		got += n
	}
	return true
}

// Part_Files is what a worker needs. Workers touch only the places of the parts they have claimed.
@(private)
Part_Files :: struct {
	active:   bool,
	table_fd: c.int, // lifetime: Resume owns it until all threads join
	identity: Digest,
	fault:    ^Stage_Fault, // lifetime: borrowed from the client
}

// reuse_part says whether the data file already holds the part. It reads the bytes again and gives
// up when the download stops. Any doubt means no: the part is fetched.
@(private)
reuse_part :: proc(files: Part_Files, data_fd: c.int, index: u64, part: parts.Part, stop: ^bool) -> bool {
	if !files.active { return false }
	entry: Digest
	if !pread_all(files.table_fd, partial.entry_offset(index), entry[:]) || entry == {} { return false }
	hash: Entry_Hash
	entry_init(&hash, files.identity, index)
	buffer: [SCRATCH_BYTES]u8
	for done := u64(0); done < part.length; {
		if files.fault != nil && files.fault.on_reuse != nil { files.fault.on_reuse(files.fault.user, index, done) }
		if sync.atomic_load(stop) { return false }
		block := buffer[:min(u64(len(buffer)), part.length - done)]
		if !pread_all(data_fd, part.offset + done, block) { return false }
		entry_update(&hash, block)
		done += u64(len(block))
	}
	return entry_final(&hash) == entry
}

// record_part writes the entry of a part that was accepted whole. If that fails, a later call
// fetches the part again.
@(private)
record_part :: proc(files: Part_Files, index: u64, hash: ^Entry_Hash) {
	entry := entry_final(hash)
	pwrite_all(files.table_fd, partial.entry_offset(index), entry[:])
}

// ------------------------------------------------------------ discard

Discard_Result :: enum {
	Gone, // nothing is left, or there was nothing
	Busy, // another call uses the files
	Failed,
}

@(private)
resume_discard :: proc(dest: string, allocator: mem.Allocator) -> (Discard_Result, Error) {
	data_c, table_c, e := resume_paths(dest, allocator)
	if e != .None { return .Failed, e }
	defer {
		delete(data_c, allocator)
		delete(table_c, allocator)
	}
	NOBODY :: File_Id{}
	if named(-1, data_c, NOBODY) == .Missing && named(-1, table_c, NOBODY) == .Missing { return .Gone, .None }
	// The lock is on the table, so it is needed even if only the data file is there.
	table, state := open_own(-1, table_c, true)
	if state != .Ours { return .Busy if state == .Busy else .Failed, .None }
	defer sys_close(table.fd)
	clean := true
	if named(-1, data_c, NOBODY) != .Missing {
		data, data_state := open_own(-1, data_c, false)
		if data_state == .Ours {
			truncate_to(table.fd, 0)
			clean = remove_ours(-1, data_c, data.id)
			sys_close(data.fd)
		} else {
			clean = false
		}
	}
	clean = remove_ours(-1, table_c, table.id) && clean
	return .Gone if clean else .Failed, .None
}

// download_discard removes what a failed download_file_parallel with `resume` left for dest.
// None: nothing is left, or there was nothing. Cleanup_Failed: a call is using the files, they are
// not private files of this user, or they cannot be removed.
download_discard :: proc(dest: string, allocator := context.allocator) -> Error {
	if !valid_dest(dest) { return .Invalid_Input }
	result, e := resume_discard(dest, allocator)
	if e != .None { return e }
	return .None if result == .Gone else .Cleanup_Failed
}
