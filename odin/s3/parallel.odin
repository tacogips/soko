package s3

import "core:c"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "../../vendor/odin-http-client/odin/http"
import "../sigv4"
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
	if download_cancelled(o) { return {}, download_cancel_failure(c, fail, 0, 0, 0) }
	head: Run_Info
	meta, head_error := head_object_info(c, bucket, key, o.if_none_match, fail, &head)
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
	if download_cancelled(o) { return {}, download_cancel_failure(c, fail, meta.status, 0, 0) }

	res := Parallel_Result{downloaded = length, verified = o.expected_sha256 != nil}
	e: Error
	if use_parts(length, o^) {
		span := parts.Span{first = first, length = length, size = o.part_size}
		res.parts = parts.count(span)
		e = download_parts(c, bucket, key, dest, &meta, o, span, &res, kept, meter, fail)
	} else {
		e = download_single(c, bucket, key, dest, &meta, first, length, ranged, o, o.durable, &res.durable, fail)
		if e == .None { meter_report(meter, length, length, length) }
	}
	if e != .None { return {}, e }
	published = true
	res.meta = meta
	return res, .None
}

@(private)
download_cancelled :: proc(o: ^Parallel_Options) -> bool {
	return o != nil && o.cancel != nil && o.cancel(o.cancel_user)
}

@(private)
download_cancel_failure :: proc(c: ^Client, fail: ^Failure, status, attempts, retries: int) -> Error {
	e := set_fail(c, fail, .Get_Object, .Invalid_Input, status, "", "", attempts, retries)
	if fail != nil { fail.cancelled = true }
	return e
}

// Shared by both download paths. No work on the stage remains after this
// check except publication. The caller keeps responsibility for discarding it.
@(private)
verify_download_stage :: proc(
	stage: ^Stage, length: u64, opts: ^Parallel_Options, c: ^Client, fail: ^Failure, status, attempts, retries: int,
	mismatch: ^bool = nil,
) -> Error {
	got, e := stage_length(stage)
	if e == .None && got != length { e = .Invalid_Response }
	if e != .None { return set_fail(c, fail, .Get_Object, e, status, "", "", attempts, retries) }
	if expected, has := opts.expected_sha256.?; has {
		digest, hash_error := stage_sha256(stage, length, opts)
		if hash_error == .Invalid_Input { return download_cancel_failure(c, fail, status, attempts, retries) }
		if hash_error != .None { return set_fail(c, fail, .Get_Object, hash_error, status, "", "", attempts, retries) }
		if string(digest[:]) != expected {
			if mismatch != nil { mismatch^ = true }
			e = set_fail(c, fail, .Get_Object, .Invalid_Response, status, "", "", attempts, retries)
			if fail != nil { fail.digest_mismatch = true }
			return e
		}
	}
	if download_cancelled(opts) { return download_cancel_failure(c, fail, status, attempts, retries) }
	return .None
}

@(private = "file")
Part_Failure :: struct {
	err: Error,
	info: Attempt_Info,
	number: u64,
	attempts: int,
	retries: int,
	cancelled: bool,
}

@(private = "file")
Download_Group :: struct {
	client: ^Client, // lifetime: borrowed from the caller until all threads join
	target: Target, // lifetime: download_parts owns the target until all threads join
	tag: string, // lifetime: borrowed from the caller's HEAD metadata
	if_match: string, // lifetime: download_parts owns the quoted tag until all threads join
	fd: c.int, // lifetime: download_parts owns the stage until all threads join
	span: parts.Span, // the wanted bytes
	pieces: u64, // parts.count(span)
	total: u64, // length of the whole object
	files: Part_Files, // of `resume`
	mutex: sync.Mutex,
	stop: bool, // atomic; set under mutex together with failure
	state: parts.State, // guarded by mutex until join
	failure: Part_Failure, // guarded by mutex until join
	reused: u64, // bytes that were not fetched; guarded by mutex until join
}

@(private)
Part_Sink :: struct {
	group: ^Download_Group, // lifetime: download_parts owns the group until all threads join
	part: parts.Part,
	written: u64,
	accepted: bool,
	hash: Entry_Hash, // of the bytes written in this attempt, only with `resume`
}

@(private)
part_decide :: proc(gate: ^Gate, status: int, headers: []Header_Pair) -> http.Decision {
	sink := gate.part
	group := sink.group
	if sync.atomic_load(&group.stop) {
		gate.reason = .Invalid_Input
		return {action = .Reject}
	}
	if status != 206 {
		gate.reason = .Invalid_Response
		return {action = .Reject}
	}

	raw_tag, _ := header_first(headers, "etag")
	tag, valid := parse_etag(trim_ows(raw_tag))
	if header_count(headers, "etag") != 1 || !valid || !strong_eq(tag, ETag{false, group.tag}) {
		gate.reason = .Precondition_Failed
		return {action = .Reject}
	}
	part := sink.part
	expect := Chunk_Expectation{first = part.first, last = part.last, has_total = true, total = group.total}
	if _, e := validate_range_head(status, headers, expect); e != .None {
		gate.reason = e
		return {action = .Reject}
	}
	sink.accepted = true
	return {action = .Stream, limit = part.length, expected = part.length, stream = download_part_chunk}
}

@(private = "file")
download_part_chunk :: proc(user: rawptr, data: []u8) -> http.Stream_Action {
	// lifetime: the synchronous exchange borrows the worker's gate and sink.
	gate := (^Gate)(user)
	sink := gate.part
	group := sink.group
	if sync.atomic_load(&group.stop) {
		gate.reason = .Invalid_Input
		return .Stop
	}
	if !sink.accepted || u64(len(data)) > sink.part.length - sink.written {
		gate.reason = .Invalid_Response
		return .Stop
	}
	// The place in the file, which is not the place in the object when a range is wanted.
	if !pwrite_all(group.fd, sink.part.offset + sink.written, data) {
		gate.reason = .File_Io
		return .Stop
	}
	if group.files.active { entry_update(&sink.hash, data) }
	sink.written += u64(len(data))
	return .Continue
}

// give_up sends Fail for a part that the caller holds, or Stop. Only the event that stops the
// download has its cause recorded.
@(private = "file")
give_up :: proc(group: ^Download_Group, event: parts.Event, failure: Part_Failure) {
	sync.mutex_lock(&group.mutex)
	defer sync.mutex_unlock(&group.mutex)
	if !parts.advance(&group.state, group.pieces, event, 0) { return }
	group.failure = failure
	sync.atomic_store(&group.stop, true)
}

@(private = "file")
claim_part :: proc(group: ^Download_Group) -> (u64, bool) {
	sync.mutex_lock(&group.mutex)
	defer sync.mutex_unlock(&group.mutex)
	index := group.state.next
	return index, parts.advance(&group.state, group.pieces, .Claim, 0)
}

@(private = "file")
finish_part :: proc(group: ^Download_Group, length: u64, reused: bool) {
	sync.mutex_lock(&group.mutex)
	defer sync.mutex_unlock(&group.mutex)
	parts.advance(&group.state, group.pieces, .Finish, length)
	if reused { group.reused += length }
}

@(private = "file")
fetch_part :: proc(group: ^Download_Group, index: u64) -> Part_Failure {
	client := group.client
	part := parts.part(group.span, index)
	range_spec := Range_Spec{kind = .Closed, first = part.first, last = part.last}
	buffer: sigv4.Buf
	sigv4.buf_init(&buffer, client.allocator)
	defer sigv4.buf_destroy(&buffer)
	format_range_header(&buffer, range_spec)
	result := Part_Failure{number = index + 1}
	if buffer.err != .None {
		result.err = .Allocation
		return result
	}
	extra := [?]sigv4.Header{{"if-match", group.if_match}, {"range", string(buffer.data[:])}}
	budget := retry_budget_init(client.retries)
	for !sync.atomic_load(&group.stop) {
		// lifetime: the attempt borrows the worker's stack sink, gate and headers.
		sink := Part_Sink{group = group, part = part}
		if group.files.active { entry_init(&sink.hash, group.files.identity, index) }
		gate := Gate{op = .Get_Object, part = &sink}
		spec := Request_Spec{
			op = .Get_Object, method = .GET, target = group.target, extra = extra[:],
			digest = EMPTY_SHA256_HEX, gate = &gate, max_response = part.length,
		}
		response, e := attempt_once(client, &spec, &result.info)
		result.attempts += 1
		if e == .None {
			if !sink.accepted || sink.written != part.length || response.count != part.length { e = .Invalid_Response }
			http.response_destroy(&response)
			if e == .None && group.files.active { record_part(group.files, index, &sink.hash) }
			result.err = e
			return result
		}
		// A known change or missing/refused range wins even if its error
		// body was cut or carried a retryable service code.
		switch result.info.status {
		case 412, 404, 416:
			result.err = map_status(.Get_Object, result.info.status, string(result.info.code[:result.info.code_n]))
			return result
		}
		result.err = e
		code := string(result.info.code[:result.info.code_n])
		wait, repeat := retry_next(&budget, result.info.kind, result.info.status, code, true)
		if !repeat { return result }
		for ms := wait; ms > 0 && !sync.atomic_load(&group.stop); {
			slice_ms := min(ms, u64(50))
			client_sleep(client, slice_ms)
			ms -= slice_ms
		}
		result.retries = budget.used
	}
	result.err = .Invalid_Input // first failure or cancellation is already recorded
	return result
}

@(private = "file")
Download_Job :: struct {
	group: ^Download_Group, // lifetime: download_parts owns the group and joins this worker
}

@(private = "file")
download_worker :: proc(job: Download_Job) {
	group := job.group
	for {
		index, ok := claim_part(group)
		if !ok { return }
		part := parts.part(group.span, index)
		if reuse_part(group.files, group.fd, index, part, &group.stop) {
			finish_part(group, part.length, true)
			continue
		}
		out := fetch_part(group, index)
		if out.err != .None {
			give_up(group, .Fail, out)
			return
		}
		finish_part(group, part.length, false)
	}
}

@(private = "file")
report_received :: proc(group: ^Download_Group, meter: ^Meter) {
	if meter.call == nil { return }
	sync.mutex_lock(&group.mutex)
	received, stopped := group.state.received, group.state.stopped
	sync.mutex_unlock(&group.mutex)
	if stopped { return }
	meter_report(meter, received, group.span.length, group.span.length) // not under the mutex
}

@(private = "file")
join_download_workers :: proc(group: ^Download_Group, opts: ^Parallel_Options, meter: ^Meter) {
	workers: [MAX_DOWNLOAD_WORKERS]^thread.Thread
	started := 0
	for _ in 0 ..< int(min(u64(opts.workers), group.pieces)) {
		if sync.atomic_load(&group.stop) { break }
		if download_cancelled(opts) {
			give_up(group, .Stop, {err = .Invalid_Input, cancelled = true})
			break
		}
		// lifetime: the coordinator retains group, stage, client and both
		// header strings until it has destroyed every started handle.
		handle := thread.create_and_start_with_poly_data(Download_Job{group}, download_worker)
		if handle == nil { break }
		workers[started] = handle
		started += 1
	}
	if started == 0 { give_up(group, .Stop, {err = .Allocation}) }
	for handle in workers[:started] {
		for !thread.is_done(handle) {
			report_received(group, meter)
			if !sync.atomic_load(&group.stop) && download_cancelled(opts) {
				give_up(group, .Stop, {err = .Invalid_Input, cancelled = true})
			}
			time.sleep(5 * time.Millisecond)
		}
		thread.destroy(handle)
	}
	report_received(group, meter)
}

// download_parts makes or takes the files, runs the workers and publishes. It owns the files until
// every worker has been joined.
@(private = "file")
download_parts :: proc(
	c: ^Client, bucket, key, dest: string, meta: ^Object_Meta, opts: ^Parallel_Options, span: parts.Span,
	res: ^Parallel_Result, kept: ^bool, meter: ^Meter, fail: ^Failure,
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
		client = c, target = target, tag = meta.etag, if_match = tag, fd = stage.fd,
		span = span, pieces = res.parts, total = meta.length,
	}
	if files.active {
		group.files = {active = true, table_fd = files.table_fd, fault = c.stage_fault, identity = download_identity({
			endpoint = c.endpoint, addressing = c.addressing, bucket = bucket, key = key, etag = meta.etag,
			total = meta.length, first = span.first, length = span.length, size = span.size,
		})}
	}
	mismatch := false
	e = run_parts(&group, &files, &stage, opts, res, &mismatch, meter, fail)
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
	group: ^Download_Group, files: ^Resume, stage: ^Stage, opts: ^Parallel_Options, res: ^Parallel_Result, mismatch: ^bool,
	meter: ^Meter, fail: ^Failure,
) -> Error {
	c := group.client
	join_download_workers(group, opts, meter)
	res.reused = group.reused

	rec := group.failure
	if rec.cancelled { return download_cancel_failure(c, fail, 0, 0, 0) }
	if rec.err != .None {
		info := &rec.info // lifetime: this call owns the copied failure details.
		e := set_fail(c, fail, .Get_Object, rec.err, info.status,
			string(info.code[:info.code_n]), string(info.rid[:info.rid_n]), rec.attempts, rec.retries)
		if fail != nil { fail.part_number = rec.number }
		return e
	}
	if !parts.complete(group.state, group.span) {
		return set_fail(c, fail, .Get_Object, .Invalid_Response, 0, "", "", 0)
	}
	if e := verify_download_stage(stage, group.span.length, opts, c, fail, 206, 0, 0, mismatch); e != .None { return e }
	// Somebody removed or replaced the files by hand: what would be renamed is not what was filled.
	if files.active && !resume_ours(files, stage) { return set_fail(c, fail, .Get_Object, .File_Io, 206, "", "", 0) }
	return promote_download(c, stage, fail, 206, 0, 0, &res.durable)
}
