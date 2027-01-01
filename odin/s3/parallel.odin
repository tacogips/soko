package s3

import "core:c"
import "core:mem"
import "core:strings"
import "core:sync"
import "../sigv4"
import "checksum"
import "parts"

Parallel_Result :: struct {
	meta: Object_Meta, // of the whole object, owned by the client allocator
	downloaded: u64, // length of the file: the object, or the wanted range
	parts: u64, // zero: single GET
	verified: bool, // expected SHA-256 was supplied and agreed
	durable: bool,
	restarts: int, // rounds that followed the first one
	reused: u64, // bytes that `resume` took from an earlier call or round
	leftover: bool, // published, but a file of `resume` could not be removed
	checksum: Checksum_Seen, // what the option of the same name compared
}

parallel_result_destroy :: proc(r: ^Parallel_Result, allocator: mem.Allocator) {
	object_meta_destroy(&r.meta, allocator)
	r^ = {}
}

// Downloads a pinned representation, or the bytes of opts.range, to a private stage. The caller must keep
// the client, callback state and inputs alive until return. The client allocator
// and HTTP, clock and sleep hooks must support concurrent use.
download_file_parallel :: proc(
	c: ^Client, bucket, key, dest: string, opts: Parallel_Options = {}, fail: ^Failure = nil,
) -> (Parallel_Result, Error) {
	return download_parallel_limits(c, bucket, key, dest, opts, MIN_PART_SIZE, fail)
}

// download_parallel_round is one round of download_parallel_limits (restart.odin), which has
// resolved and checked the options. Every worker has been joined when it returns. kept changes only
// if the round took the files of `resume`: it says whether they still hold parts. The meter belongs to
// the whole call, so a new round cannot make the reported progress fall.
@(private)
download_parallel_round :: proc(
	c: ^Client, bucket, key, dest: string, o: ^Parallel_Options, fail: ^Failure, kept: ^bool, meter: ^Meter,
) -> (Parallel_Result, Error) {
	if download_cancelled(c, o) { return {}, download_cancel_failure(c, fail, 0, 0, 0) }
	head: Run_Info
	sum := Stage_Checksum{asked = o.checksum && o.range == nil}
	meta, head_error := head_object_info(c, bucket, key, o.if_none_match, fail, &head, &sum.stated if sum.asked else nil)
	if head_error != .None { return {}, head_error }
	published := false
	defer if !published { object_meta_destroy(&meta, c.allocator) }

	if !meta.has_length || !meta.has_etag || meta.etag_weak {
		return {}, set_fail(c, fail, .Get_Object, .Invalid_Response, meta.status, "", "", head.attempts, head.retries)
	}
	first, length := u64(0), meta.length // the wanted bytes
	wanted, ranged := o.range.?
	if ranged {
		resolved, range_error := resolve_range(wanted, meta.length)
		if range_error != .None { return {}, set_fail(c, fail, .Get_Object, range_error, 0, "", "", 0) }
		first, length = resolved.first, resolved.length
	}
	if (o.max_bytes > 0 && length > o.max_bytes) || length > u64(max(i64)) {
		return {}, set_fail(c, fail, .Get_Object, .Limit, 0, "", "", 0)
	}
	if download_cancelled(c, o) { return {}, download_cancel_failure(c, fail, meta.status, 0, 0) }

	res := Parallel_Result{downloaded = length, verified = o.expected_sha256 != nil}
	e: Error
	if use_parts(length, o^) {
		span := parts.Span{first = first, length = length, size = o.part_size}
		res.parts = parts.count(span)
		e = download_parts(c, bucket, key, dest, &meta, o, &sum, span, &res, kept, meter, fail)
	} else {
		e = download_single(c, bucket, key, dest, &meta, first, length, ranged, o, &sum, o.durable, &res.durable, fail)
		if e == .None { meter_report(meter, length, length, length) }
	}
	if e != .None { return {}, e }
	published = true
	res.meta = meta
	res.checksum = sum.seen
	return res, .None
}

@(private)
download_cancelled :: proc(c: ^Client, o: ^Parallel_Options) -> bool {
	if c != nil && cancel_requested(c.cancel) { return true }
	return o != nil && o.cancel != nil && o.cancel(o.cancel_user)
}

@(private)
download_cancel_failure :: proc(c: ^Client, fail: ^Failure, status, attempts, retries: int) -> Error {
	e := set_fail(c, fail, .Get_Object, .Invalid_Input, status, "", "", attempts, retries)
	if fail != nil { fail.cancelled = true }
	return e
}

// Stage_Checksum is one round of a download with `checksum`: what the HEAD stated, and what became of it.
@(private)
Stage_Checksum :: struct {
	asked:  bool, // else the rest stays zero
	stated: Stated,
	seen:   Checksum_Seen,
}

// Shared by both download paths. No work on the stage remains after this
// check except publication. The caller keeps responsibility for discarding it.
// opts is nil for a call without them. The file is hashed once, for both values.
@(private)
verify_download_stage :: proc(
	stage: ^Stage, length: u64, opts: ^Parallel_Options, sum: ^Stage_Checksum, c: ^Client, fail: ^Failure,
	status, attempts, retries: int, mismatch: ^bool = nil,
) -> Error {
	got, e := stage_length(stage)
	if e == .None && got != length { e = .Invalid_Response }
	if e != .None { return set_fail(c, fail, .Get_Object, e, status, "", "", attempts, retries) }
	expected, has := "", false
	if opts != nil { expected, has = opts.expected_sha256.? }
	digest: [64]u8
	if has || sum.stated.said == .Whole {
		hash_error: Error
		digest, hash_error = stage_sha256(stage, length, opts, c.cancel)
		if hash_error == .Invalid_Input { return download_cancel_failure(c, fail, status, attempts, retries) }
		if hash_error != .None { return set_fail(c, fail, .Get_Object, hash_error, status, "", "", attempts, retries) }
	}
	verdict := checksum.Verdict.None_Sent
	right := true
	if sum.asked {
		verdict = checksum.judge(sum.stated.said, digest == sigv4.digest_hex(sum.stated.digest))
		sum.seen, right = checksum_seen(verdict)
	}
	differs := has && string(digest[:]) != expected || verdict == .Differs
	if differs || !right {
		if mismatch != nil { mismatch^ = differs }
		e = set_fail(c, fail, .Get_Object, .Invalid_Response, status, "", "", attempts, retries)
		if fail != nil { fail.digest_mismatch = differs }
		return e
	}
	if download_cancelled(c, opts) { return download_cancel_failure(c, fail, status, attempts, retries) }
	return .None
}

@(private = "file")
Download_Group :: struct {
	using workers: Part_Group, // the first field: the hooks get its address
	fd: c.int, // lifetime: download_parts owns the stage until all threads join
	span: parts.Span, // the wanted bytes
	files: Part_Files, // of `resume`
	meter: ^Meter, // lifetime: owned by download_parallel_limits; used on the calling thread only
	reused: u64, // atomic: bytes that were not fetched
}
#assert(offset_of(Download_Group, workers) == 0)

// Download_Part stores one piece in the stage. It lives in the frame of the worker.
@(private = "file")
Download_Part :: struct {
	group: ^Download_Group, // lifetime: download_parts owns the group until all threads join
	index: u64,
	offset: u64, // in the file, which is not the place in the object when a range is wanted
	hash: Entry_Hash, // of the bytes written in this attempt, only with `resume`
}

@(private = "file")
download_put :: proc(user: rawptr, at: u64, data: []u8) -> bool {
	piece := (^Download_Part)(user) // lifetime: download_work owns it for the exchange
	group := piece.group
	if group.files.active && at == 0 { entry_init(&piece.hash, group.files.identity, piece.index) }
	if !pwrite_all(group.fd, piece.offset + at, data) { return false }
	if group.files.active { entry_update(&piece.hash, data) }
	return true
}

@(private = "file")
download_work :: proc(workers: ^Part_Group, index: u64) -> (u64, Part_Failure) {
	group := (^Download_Group)(workers) // lifetime: its first field; download_parts owns the group
	part := parts.part(group.span, index)
	if reuse_part(group.files, group.fd, index, part, &group.stop) {
		sync.atomic_add(&group.reused, part.length)
		return part.length, {}
	}
	piece := Download_Part{group = group, index = index, offset = part.offset}
	out := fetch_part(group, index, part, {user = &piece, put = download_put})
	if out.err == .None && group.files.active { record_part(group.files, index, &piece.hash) }
	return part.length, out
}

@(private = "file")
report_received :: proc(workers: ^Part_Group) {
	group := (^Download_Group)(workers) // lifetime: its first field; download_parts owns the group
	sync.mutex_lock(&group.mutex)
	received, stopped := group.state.received, group.state.stopped
	sync.mutex_unlock(&group.mutex)
	if stopped { return }
	meter_report(group.meter, received, group.span.length, group.span.length) // not under the mutex
}

// download_parts makes or takes the files, runs the workers and publishes. It owns the files until
// every worker has been joined.
@(private = "file")
download_parts :: proc(
	c: ^Client, bucket, key, dest: string, meta: ^Object_Meta, opts: ^Parallel_Options, sum: ^Stage_Checksum,
	span: parts.Span, res: ^Parallel_Result, kept: ^bool, meter: ^Meter, fail: ^Failure,
) -> Error {
	target, e := build_target(c.parts, c.addressing, bucket, key, nil, c.allocator)
	if e != .None { return set_fail(c, fail, .Get_Object, e, 0, "", "", 0) }
	defer target_destroy(&target, c.allocator)
	tag, tag_error := strings.concatenate({"\"", meta.etag, "\""}, c.allocator)
	if tag_error != nil { return set_fail(c, fail, .Get_Object, .Allocation, 0, "", "", 0) }
	defer delete(tag, c.allocator)
	files: Resume
	stage: Stage
	stage_error: Error
	if opts.resume { files, stage, stage_error = resume_open(dest, span.length, c.allocator, opts.durable, c.stage_fault) }
	if stage_error == .None && !files.active {
		stage, stage_error = stage_create(dest, c.allocator, opts.durable, c.stage_fault)
	}
	if stage_error != .None { return set_fail(c, fail, .Get_Object, stage_error, 0, "", "", 0) }

	// lifetime: target, tag, metadata, files and stage are borrowed from this call.
	group := Download_Group{
		workers = {
			client = c, target = target, tag = meta.etag, if_match = tag, total = meta.length,
			pieces = res.parts, work = download_work,
		},
		fd = stage.fd, span = span, meter = meter,
	}
	if files.active {
		group.files = {active = true, table_fd = files.table_fd, fault = c.stage_fault, identity = download_identity({
			endpoint = c.endpoint, addressing = c.addressing, bucket = bucket, key = key, etag = meta.etag,
			total = meta.length, first = span.first, length = span.length, size = span.size,
		})}
	}
	mismatch := false
	e = run_parts(&group, &files, &stage, opts, sum, res, &mismatch, fail)
	clean := true
	if files.active {
		kept^, clean = resume_end(&files, &stage, mismatch)
	} else if stage.armed {
		clean = stage_discard(&stage) == .None
	}
	if !clean {
		if e == .None { res.leftover = true } else if fail != nil { fail.cleanup_failed = true }
	}
	return e
}

// run_parts returns when every worker has been joined. The caller ends the stage.
@(private = "file")
run_parts :: proc(
	group: ^Download_Group, files: ^Resume, stage: ^Stage, opts: ^Parallel_Options, sum: ^Stage_Checksum, res: ^Parallel_Result,
	mismatch: ^bool, fail: ^Failure,
) -> Error {
	c := group.client
	join_part_workers(group, {
		workers = opts.workers, cancel = opts.cancel, cancel_user = opts.cancel_user,
		tick = report_received if group.meter.call != nil else nil,
	})
	res.reused = sync.atomic_load(&group.reused) // every worker has been joined
	if e := part_group_end(group, group.span, fail); e != .None { return e }
	if e := verify_download_stage(stage, group.span.length, opts, sum, c, fail, 206, 0, 0, mismatch); e != .None { return e }
	// Somebody removed or replaced the files by hand: what would be renamed is not what was filled.
	if files.active && !resume_ours(files, stage) { return set_fail(c, fail, .Get_Object, .File_Io, 206, "", "", 0) }
	return promote_download(c, stage, fail, 206, 0, 0, &res.durable)
}
