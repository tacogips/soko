#+build darwin
package objectfs

import "base:runtime"
import "core:c"
import "core:sync"
import "../publish"

// ---------------------------------------------------------------------------------------
// Delete
// ---------------------------------------------------------------------------------------

// Idempotent. Only a checked regular leaf is unlinked; a directory at the key counts as absent
// and is left alone; links and special files are Access_Denied.
object_delete :: proc(sc: Scope, key: string, state: ^Write_State = nil) -> Error {
	if state != nil { state^ = .Unchanged }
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
		if state != nil { state^ = .Published }
		return .None
	}
	if e != .None {
		return e
	}
	pfd, e2 := walk_dirs(bfd, segs.items[:segs.n - 1], false)
	sys_close(bfd)
	if e2 == .Not_Found {
		if state != nil { state^ = .Published }
		return .None
	}
	if e2 != .None {
		return e2
	}
	defer sys_close(pfd)
	name := segs.items[segs.n - 1]

	pub := publish.begin_remove(s.durable)
	for pub.op != .Stop {
		step_err := Error.Io
		switch pub.op {
		case .Unlink: step_err = unlink_leaf(s, pfd, name)
		case .Sync_Parent: step_err = durable_sync(s.fault.sync, s.fault.user, pfd)
		case .Sync_Data, .Close, .Sync_Ancestor, .Rename, .Stop:
		}
		publication_step(&pub, step_err)
		set_write_state(state, pub.outcome)
		if step_err != .None { return step_err }
	}
	return .None
}

@(private)
unlink_leaf :: proc(s: ^Store, pfd: c.int, name: string) -> Error {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if fault_fires(s, .Unlink) { return .Io }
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
// Put
// ---------------------------------------------------------------------------------------

// Publication status even when the enclosing call reports an error.
Write_State :: enum {Unchanged, Published, Durable}

@(private)
set_write_state :: proc(state: ^Write_State, outcome: publish.Outcome) {
	if state == nil { return }
	switch outcome {
	case .Unchanged, .Running: state^ = .Unchanged
	case .Published: state^ = .Published
	case .Durable: state^ = .Durable
	}
}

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
	state: ^Write_State,
) -> (
	res: Put_Result,
	err: Error,
) {
	s := sc.store
	if state != nil { state^ = .Unchanged }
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

	stage, serr := create_stage(s, parent, segs.n)
	if serr != .None {
		return {}, serr
	}
	res, err = write_stage(sc, key, name, data, src_fd, use_fd, content_type, allocator, &stage)
	set_write_state(state, stage.pub.outcome)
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
	publish.advance(&stage.pub, .Failed)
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

	if cerr := commit_stage(s, stage, name); cerr != .None {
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
	state: ^Write_State = nil,
) -> (
	res: Put_Result,
	err: Error,
) {
	return put_internal(sc, key, data, -1, false, content_type, allocator, primary, state)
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
	state: ^Write_State = nil,
) -> (
	res: Put_Result,
	err: Error,
) {
	if state != nil { state^ = .Unchanged }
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
	return put_internal(sc, key, nil, fd, true, content_type, allocator, primary, state)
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
	state: ^Write_State = nil,
) -> (
	meta: Object_Meta,
	err: Error,
) {
	s := sc.store
	if state != nil { state^ = .Unchanged }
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

	stage, serr := create_stage(s, parent, dsegs.n - 1)
	if serr != .None {
		return {}, serr
	}
	export_err := export_stage(s, &stage, fd, offset, length, dname, allocator)
	set_write_state(state, stage.pub.outcome)
	if export_err != .None {
		return {}, abort_stage(s, &stage, export_err, primary)
	}
	return m, .None
}

@(private)
export_stage :: proc(
	s: ^Store, stage: ^Stage, fd: c.int, offset, length: u64, dname: string, allocator: runtime.Allocator,
) -> Error {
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
	if cerr := commit_stage(s, stage, dname); cerr != .None {
		return cerr
	}
	return .None
}
