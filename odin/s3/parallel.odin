package s3

import "core:c"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "../../vendor/odin-http-client/odin/http"
import "../sigv4"

Parallel_Result :: struct {
	meta: Object_Meta, // owned by the client allocator
	downloaded: u64,
	parts: u64, // zero: single GET
	verified: bool, // expected SHA-256 was supplied and agreed
	durable: bool,
}

parallel_result_destroy :: proc(r: ^Parallel_Result, allocator: mem.Allocator) {
	object_meta_destroy(&r.meta, allocator)
	r^ = {}
}

// Downloads a pinned representation to a private stage. The caller must keep
// the client, callback state and inputs alive until return. The client allocator
// and HTTP, clock and sleep hooks must support concurrent use.
download_file_parallel :: proc(
	c: ^Client, bucket, key, dest: string, opts: Parallel_Options = {}, fail: ^Failure = nil,
) -> (Parallel_Result, Error) {
	return download_parallel_limits(c, bucket, key, dest, opts, MIN_PART_SIZE, fail)
}

@(private)
download_parallel_limits :: proc(
	c: ^Client, bucket, key, dest: string, opts: Parallel_Options, min_part: u64, fail: ^Failure,
) -> (Parallel_Result, Error) {
	if e := authorize(c, .Get_Object, fail); e != .None { return {}, e }
	o, e := resolve_parallel_options(opts, min_part)
	if e != .None || !valid_dest(dest) {
		return {}, set_fail(c, fail, .Get_Object, .Invalid_Input, 0, "", "", 0)
	}
	if condition, has := o.if_none_match.?; has && !condition_ok(condition) {
		return {}, set_fail(c, fail, .Get_Object, .Invalid_Header, 0, "", "", 0)
	}
	if download_cancelled(&o) { return {}, download_cancel_failure(c, fail, 0, 0, 0) }
	head: Run_Info
	meta, head_error := head_object_info(c, bucket, key, o.if_none_match, fail, &head)
	if head_error != .None { return {}, head_error }
	published := false
	defer if !published { object_meta_destroy(&meta, c.allocator) }

	if !meta.has_length || !meta.has_etag || meta.etag_weak {
		return {}, set_fail(c, fail, .Get_Object, .Invalid_Response, meta.status, "", "", head.attempts, head.retries)
	}
	length := meta.length
	if (o.max_bytes > 0 && length > o.max_bytes) || length > u64(max(i64)) {
		return {}, set_fail(c, fail, .Get_Object, .Limit, 0, "", "", 0)
	}
	if download_cancelled(&o) { return {}, download_cancel_failure(c, fail, meta.status, 0, 0) }

	parts: u64
	durable := false
	if use_parts(length, o) {
		parts = part_count(length, o.part_size)
		e = download_parts(c, bucket, key, dest, &meta, &o, parts, &durable, fail)
	} else {
		e = download_single(c, bucket, key, dest, &meta, 0, length, false, &o, o.durable, &durable, fail)
	}
	if e != .None { return {}, e }
	published = true
	return {meta = meta, downloaded = length, parts = parts, verified = o.expected_sha256 != nil, durable = durable}, .None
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
) -> Error {
	got, e := stage_length(stage)
	if e == .None && got != length { e = .Invalid_Response }
	if e != .None { return set_fail(c, fail, .Get_Object, e, status, "", "", attempts, retries) }
	if expected, has := opts.expected_sha256.?; has {
		digest, hash_error := stage_sha256(stage, length, opts)
		if hash_error == .Invalid_Input { return download_cancel_failure(c, fail, status, attempts, retries) }
		if hash_error != .None { return set_fail(c, fail, .Get_Object, hash_error, status, "", "", attempts, retries) }
		if string(digest[:]) != expected {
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
	length, part_size, parts: u64,
	mutex: sync.Mutex,
	stop: bool, // atomic
	next, completed, received: u64, // guarded by mutex
	failure: Part_Failure, // guarded by mutex until join
}

@(private)
Part_Sink :: struct {
	group: ^Download_Group, // lifetime: download_parts owns the group until all threads join
	bounds: Resolved_Range,
	written: u64,
	accepted: bool,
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
	bounds := sink.bounds
	expect := Chunk_Expectation{first = bounds.first, last = bounds.last, has_total = true, total = group.length}
	if _, e := validate_range_head(status, headers, expect); e != .None {
		gate.reason = e
		return {action = .Reject}
	}
	sink.accepted = true
	return {action = .Stream, limit = bounds.length, expected = bounds.length, stream = download_part_chunk}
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
	if !sink.accepted || u64(len(data)) > sink.bounds.length - sink.written {
		gate.reason = .Invalid_Response
		return .Stop
	}
	if !pwrite_all(group.fd, sink.bounds.first + sink.written, data) {
		gate.reason = .File_Io
		return .Stop
	}
	sink.written += u64(len(data))
	return .Continue
}

@(private = "file")
record_part_failure :: proc(group: ^Download_Group, failure: Part_Failure) {
	sync.mutex_lock(&group.mutex)
	defer sync.mutex_unlock(&group.mutex)
	if sync.atomic_load(&group.stop) { return }
	group.failure = failure
	sync.atomic_store(&group.stop, true)
}

@(private = "file")
claim_part :: proc(group: ^Download_Group) -> (u64, bool) {
	sync.mutex_lock(&group.mutex)
	defer sync.mutex_unlock(&group.mutex)
	if sync.atomic_load(&group.stop) || group.next == group.parts { return 0, false }
	index := group.next
	group.next += 1
	return index, true
}

@(private = "file")
fetch_part :: proc(group: ^Download_Group, index: u64) -> Part_Failure {
	client := group.client
	bounds := part_bounds(group.length, group.part_size, index)
	range_spec := Range_Spec{kind = .Closed, first = bounds.first, last = bounds.last}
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
		sink := Part_Sink{group = group, bounds = bounds}
		gate := Gate{op = .Get_Object, part = &sink}
		spec := Request_Spec{
			op = .Get_Object, method = .GET, target = group.target, extra = extra[:],
			digest = EMPTY_SHA256_HEX, gate = &gate, max_response = bounds.length,
		}
		response, e := attempt_once(client, &spec, &result.info)
		result.attempts += 1
		if e == .None {
			if !sink.accepted || sink.written != bounds.length || response.count != bounds.length { e = .Invalid_Response }
			http.response_destroy(&response)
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
		out := fetch_part(group, index)
		if out.err != .None {
			record_part_failure(group, out)
			return
		}
		count := part_bounds(group.length, group.part_size, index).length
		sync.mutex_lock(&group.mutex)
		group.completed += 1
		group.received += count
		sync.mutex_unlock(&group.mutex)
	}
}

@(private = "file")
join_download_workers :: proc(group: ^Download_Group, opts: ^Parallel_Options) {
	workers: [MAX_DOWNLOAD_WORKERS]^thread.Thread
	started := 0
	for _ in 0 ..< int(min(u64(opts.workers), group.parts)) {
		if sync.atomic_load(&group.stop) { break }
		if download_cancelled(opts) {
			record_part_failure(group, {err = .Invalid_Input, cancelled = true})
			break
		}
		// lifetime: the coordinator retains group, stage, client and both
		// header strings until it has destroyed every started handle.
		handle := thread.create_and_start_with_poly_data(Download_Job{group}, download_worker)
		if handle == nil { break }
		workers[started] = handle
		started += 1
	}
	if started == 0 { record_part_failure(group, {err = .Allocation}) }
	for handle in workers[:started] {
		for !thread.is_done(handle) {
			if !sync.atomic_load(&group.stop) && download_cancelled(opts) {
				record_part_failure(group, {err = .Invalid_Input, cancelled = true})
			}
			time.sleep(5 * time.Millisecond)
		}
		thread.destroy(handle)
	}
}

@(private = "file")
download_parts :: proc(
	c: ^Client, bucket, key, dest: string, meta: ^Object_Meta, opts: ^Parallel_Options, parts: u64, flushed: ^bool, fail: ^Failure,
) -> Error {
	target, e := build_target(c.parts, c.addressing, bucket, key, nil, c.allocator)
	if e != .None { return set_fail(c, fail, .Get_Object, e, 0, "", "", 0) }
	defer target_destroy(&target, c.allocator)
	tag, tag_error := strings.concatenate({"\"", meta.etag, "\""}, c.allocator)
	if tag_error != nil { return set_fail(c, fail, .Get_Object, .Allocation, 0, "", "", 0) }
	defer delete(tag, c.allocator)
	stage, stage_error := stage_create(dest, c.allocator, opts.durable, c.stage_fault)
	if stage_error != .None { return set_fail(c, fail, .Get_Object, stage_error, 0, "", "", 0) }
	defer if stage.armed {
		if stage_discard(&stage) != .None && fail != nil { fail.cleanup_failed = true }
	}

	// lifetime: target, tag, metadata and stage are borrowed from this call.
	group := Download_Group{
		client = c, target = target, tag = meta.etag, if_match = tag, fd = stage.fd,
		length = meta.length, part_size = opts.part_size, parts = parts,
	}
	join_download_workers(&group, opts)

	rec := group.failure
	if rec.cancelled { return download_cancel_failure(c, fail, 0, 0, 0) }
	if rec.err != .None {
		info := &rec.info // lifetime: this call owns the copied failure details.
		e = set_fail(c, fail, .Get_Object, rec.err, info.status,
			string(info.code[:info.code_n]), string(info.rid[:info.rid_n]), rec.attempts, rec.retries)
		if fail != nil { fail.part_number = rec.number }
		return e
	}
	if group.completed != parts || group.received != meta.length {
		return set_fail(c, fail, .Get_Object, .Invalid_Response, 0, "", "", 0)
	}
	e = verify_download_stage(&stage, meta.length, opts, c, fail, 206, 0, 0)
	if e != .None { return e }
	return promote_download(c, &stage, fail, 206, 0, 0, flushed)
}
