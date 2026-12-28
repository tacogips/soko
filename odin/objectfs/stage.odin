#+build darwin
package objectfs

import "core:c"
import "core:sync"
import "../publish"
import "../publish/disk"

// ---------------------------------------------------------------------------------------
// Staging and publication
// ---------------------------------------------------------------------------------------

@(private)
Stage :: struct {
	fd:     c.int,
	parent: c.int,
	name:   [STAGE_NAME_LEN + 1]u8, // NUL terminated
	pub: publish.State,
	levels: int,
	armed:  bool, // true while this operation owns an uncommitted staging file
}

@(private)
stage_cstr :: proc(st: ^Stage) -> cstring {
	return cstring(&st.name[0])
}

// Exclusive, no-follow creation of `.soko-tmp-<16 hex>` mode 0600 beside the destination.
// Collisions are retried with fresh randomness and the colliding file is never touched.
@(private)
create_stage :: proc(s: ^Store, parent: c.int, levels: int) -> (st: Stage, err: Error) {
	st.fd = -1
	st.parent = parent
	st.levels = levels
	st.pub = publish.begin_replace(s.durable)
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
	for st.pub.op == .Sync_Data || st.pub.op == .Close {
		e := Error.None
		if st.pub.op == .Sync_Data {
			e = sync_stage_data(s, st, out)
		} else {
			fd := st.fd
			st.fd = -1
			closed := sys_close(fd) == 0
			if fault_fires(s, .Close) || !closed { e = .Io }
		}
		if publication_step(&st.pub, e) != .None { return e }
	}
	return .None
}

@(private)
sync_stage_data :: proc(s: ^Store, st: ^Stage, out: ^Stat) -> Error {
	if fault_fires(s, .Sync) {
		return .Io
	}
	if s.durable {
		if e := durable_sync(s.fault.sync, s.fault.user, st.fd); e != .None { return e }
	} else {
		for sys_fsync(st.fd) != 0 {
			if e := last_errno(); e != EINTR { return map_errno(e) }
		}
	}
	for sys_fstat(st.fd, out) != 0 {
		if e := last_errno(); e != EINTR { return map_errno(e) }
	}
	return .Io if out.size < 0 else .None
}

@(private)
publication_step :: proc(st: ^publish.State, err: Error) -> Error {
	publish.advance(st, .Ok if err == .None else .Failed)
	return err
}

@(private)
durable_sync :: proc(call: disk.Sync_Proc, user: rawptr, fd: c.int) -> Error {
	e := call(user, fd) if call != nil else disk.sync_full(fd)
	return map_errno(e) if e != 0 else .None
}

@(private)
sync_open_dirs :: proc(bucket: c.int, levels: int, fault: Fault) -> Error {
	if e := durable_sync(fault.sync, fault.user, bucket); e != .None { return e }
	climb, e := disk.climb_begin(bucket)
	if e != 0 { return map_errno(e) }
	for _ in 0 ..< levels {
		step, ce := disk.climb_up(&climb)
		if step != .Up {
			disk.climb_end(&climb)
			return map_errno(ce) if ce != 0 else .Io
		}
		if se := durable_sync(fault.sync, fault.user, climb.fd); se != .None {
			disk.climb_end(&climb)
			return se
		}
	}
	ce := disk.climb_end(&climb)
	return map_errno(ce) if ce != 0 else .None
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
commit_stage :: proc(s: ^Store, st: ^Stage, name: string) -> Error {
	climb: disk.Climb
	defer disk.climb_end(&climb)
	for st.pub.op != .Stop {
		e := Error.None
		switch st.pub.op {
		case .Sync_Ancestor:
			if climb.level == st.levels {
				ce := disk.climb_end(&climb)
				if ce != 0 { return publication_step(&st.pub, map_errno(ce)) }
				publish.advance(&st.pub, .Last)
				continue
			}
			e = sync_ancestor(s, st.parent, &climb)
		case .Rename:
			e = rename_stage(s, st, st.parent, name)
		case .Sync_Parent:
			e = durable_sync(s.fault.sync, s.fault.user, st.parent)
		case .Sync_Data, .Close, .Unlink, .Stop:
			e = .Io
		}
		if publication_step(&st.pub, e) != .None { return e }
	}
	return .None
}

@(private)
sync_ancestor :: proc(s: ^Store, parent: c.int, climb: ^disk.Climb) -> Error {
	if !climb.active {
		start, e := disk.climb_begin(parent)
		if e != 0 { return map_errno(e) }
		climb^ = start
	}
	step, e := disk.climb_up(climb)
	if e != 0 { return map_errno(e) }
	if step != .Up { return .Io }
	return durable_sync(s.fault.sync, s.fault.user, climb.fd)
}

@(private)
rename_stage :: proc(s: ^Store, st: ^Stage, parent: c.int, name: string) -> Error {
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
