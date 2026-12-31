package s3

// The workers that fetch the pieces of one pinned object, each piece with one GET and its repeats.
// The parallel download (parallel.odin) and the pinned reader (reader.odin) use them. Which piece is
// next, and when all are there, is the proved package ./parts. ./replay_parallel runs traces of
// specs/parallel.qnt through this code, ./replay_reader those of specs/reader.qnt.

import "core:sync"
import "core:thread"
import "core:time"
import "../../vendor/odin-http-client/odin/http"
import "../sigv4"
import "parts"

@(private)
Part_Failure :: struct {
	err: Error,
	info: Attempt_Info,
	number: u64,
	attempts: int,
	retries: int,
	cancelled: bool,
}

@(private)
Part_Group :: struct {
	client: ^Client, // lifetime: borrowed from the caller until all threads join
	target: Target, // lifetime: the call that joins the threads owns the target
	tag: string, // lifetime: the opaque pinned tag, borrowed until all threads join
	if_match: string, // lifetime: the quoted tag, borrowed until all threads join
	total: u64, // length of the whole object
	pieces: u64,
	// work gets piece number index and says what counts for parts.Finish. It runs in several threads.
	work: proc(group: ^Part_Group, index: u64) -> (counted: u64, out: Part_Failure),
	mutex: sync.Mutex,
	stop: bool, // atomic; set under mutex together with failure
	cut: Cancel, // requested with stop, so that the requests of the other workers end too
	signal: ^Cancel, // lifetime: &cut, or that of the client if the calling thread does the work
	state: parts.State, // guarded by mutex until join
	failure: Part_Failure, // guarded by mutex until join
}

// Part_Store takes the bytes of one piece. An attempt begins with `at` 0, so a repeated piece is
// stored again from its first byte. False is File_Io.
@(private)
Part_Store :: struct {
	user: rawptr, // lifetime: the worker owns it until fetch_part returns
	put: proc(user: rawptr, at: u64, data: []u8) -> bool,
}

@(private)
Part_Sink :: struct {
	group: ^Part_Group, // lifetime: the call that joins the threads owns the group
	part: parts.Part,
	store: Part_Store,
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
	part := sink.part
	expect := Chunk_Expectation{first = part.first, last = part.last, has_total = true, total = group.total}
	if _, e := validate_range_head(status, headers, expect); e != .None {
		gate.reason = e
		return {action = .Reject}
	}
	sink.accepted = true
	return {action = .Stream, limit = part.length, expected = part.length, stream = part_chunk}
}

@(private = "file")
part_chunk :: proc(user: rawptr, data: []u8) -> http.Stream_Action {
	// lifetime: the synchronous exchange borrows the worker's gate and sink.
	gate := (^Gate)(user)
	sink := gate.part
	if sync.atomic_load(&sink.group.stop) {
		gate.reason = .Invalid_Input
		return .Stop
	}
	if !sink.accepted || u64(len(data)) > sink.part.length - sink.written {
		gate.reason = .Invalid_Response
		return .Stop
	}
	if !sink.store.put(sink.store.user, sink.written, data) {
		gate.reason = .File_Io
		return .Stop
	}
	sink.written += u64(len(data))
	return .Continue
}

// give_up sends Fail for a part that the caller holds, or Stop. Only the event that stops the
// group has its cause recorded.
@(private = "file")
give_up :: proc(group: ^Part_Group, event: parts.Event, failure: Part_Failure) {
	sync.mutex_lock(&group.mutex)
	defer sync.mutex_unlock(&group.mutex)
	if !parts.advance(&group.state, group.pieces, event, 0) { return }
	group.failure = failure
	sync.atomic_store(&group.stop, true)
	cancel_request(&group.cut)
}

@(private = "file")
claim_part :: proc(group: ^Part_Group) -> (u64, bool) {
	sync.mutex_lock(&group.mutex)
	defer sync.mutex_unlock(&group.mutex)
	index := group.state.next
	return index, parts.advance(&group.state, group.pieces, .Claim, 0)
}

@(private = "file")
finish_part :: proc(group: ^Part_Group, counted: u64) {
	sync.mutex_lock(&group.mutex)
	defer sync.mutex_unlock(&group.mutex)
	parts.advance(&group.state, group.pieces, .Finish, counted)
}

// fetch_part sends the request for one piece, and repeats it as the client allows. After success the
// store has got exactly the bytes of the piece in the last attempt.
@(private)
fetch_part :: proc(group: ^Part_Group, index: u64, part: parts.Part, store: Part_Store) -> Part_Failure {
	client := group.client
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
	for !sync.atomic_load(&group.stop) && !cancel_requested(group.signal) {
		// lifetime: the attempt borrows the worker's stack sink, gate and headers.
		sink := Part_Sink{group = group, part = part, store = store}
		gate := Gate{op = .Get_Object, part = &sink}
		spec := Request_Spec{
			op = .Get_Object, method = .GET, target = group.target, extra = extra[:],
			digest = EMPTY_SHA256_HEX, gate = &gate, max_response = part.length, cancel = group.signal,
		}
		response, e := attempt_once(client, &spec, &result.info)
		result.attempts += 1
		if result.info.cut { break }
		if e == .None {
			if !sink.accepted || sink.written != part.length || response.count != part.length { e = .Invalid_Response }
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
		for ms := wait; ms > 0 && !sync.atomic_load(&group.stop) && !cancel_requested(group.signal); {
			slice_ms := min(ms, u64(50))
			client_sleep(client, slice_ms, group.signal)
			ms -= slice_ms
		}
		result.retries = budget.used
	}
	// A worker thread ends here only after the group has stopped: the first cause is recorded and this
	// one is dropped. On the calling thread it is the cause.
	result.err, result.cancelled = .Invalid_Input, true
	return result
}

@(private = "file")
Part_Job :: struct {
	group: ^Part_Group, // lifetime: join_part_workers joins this worker before it returns
}

@(private = "file")
part_worker :: proc(job: Part_Job) {
	group := job.group
	for {
		index, ok := claim_part(group)
		if !ok { return }
		counted, out := group.work(group, index)
		if out.err != .None {
			give_up(group, .Fail, out)
			return
		}
		finish_part(group, counted)
	}
}

// Part_Join says how the calling thread waits. Its hooks run on that thread and under no lock.
@(private)
Part_Join :: struct {
	workers: int, // most threads, 1 to MAX_DOWNLOAD_WORKERS
	cancel: Upload_Cancel, // may be nil
	cancel_user: rawptr,
	tick: proc(group: ^Part_Group), // hears of progress; may be nil
	may_borrow: bool, // the calling thread may do the work itself if one worker is enough and there is no cancel
}

// join_cancelled asks the signal of the client, then the caller's hook. Calling thread only.
@(private = "file")
join_cancelled :: proc(group: ^Part_Group, o: Part_Join) -> bool {
	return cancel_requested(group.client.cancel) || (o.cancel != nil && o.cancel(o.cancel_user))
}

// join_part_workers returns when every piece is there or the group has stopped, and every worker
// that was started has been joined.
@(private)
join_part_workers :: proc(group: ^Part_Group, o: Part_Join) {
	count := int(min(u64(o.workers), group.pieces))
	if o.may_borrow && count == 1 && o.cancel == nil {
		group.signal = group.client.cancel
		part_worker({group})
		return
	}
	group.signal = &group.cut
	workers: [MAX_DOWNLOAD_WORKERS]^thread.Thread
	started := 0
	for _ in 0 ..< count {
		if sync.atomic_load(&group.stop) { break }
		if join_cancelled(group, o) {
			give_up(group, .Stop, {err = .Invalid_Input, cancelled = true})
			break
		}
		// lifetime: the coordinator retains group, client and what group
		// borrows until it has destroyed every started handle.
		handle := thread.create_and_start_with_poly_data(Part_Job{group}, part_worker)
		if handle == nil { break }
		workers[started] = handle
		started += 1
	}
	if started == 0 { give_up(group, .Stop, {err = .Allocation}) }
	for handle in workers[:started] {
		// With nothing to ask or to tell, destroy waits for the thread.
		for (o.cancel != nil || o.tick != nil || group.client.cancel != nil) && !thread.is_done(handle) {
			if o.tick != nil { o.tick(group) }
			if !sync.atomic_load(&group.stop) && join_cancelled(group, o) {
				give_up(group, .Stop, {err = .Invalid_Input, cancelled = true})
			}
			time.sleep(5 * time.Millisecond)
		}
		thread.destroy(handle)
	}
	if o.tick != nil { o.tick(group) }
}

// part_group_end judges a group whose workers have been joined. span says what they had to count.
@(private)
part_group_end :: proc(group: ^Part_Group, span: parts.Span, fail: ^Failure) -> Error {
	c := group.client
	rec := group.failure
	if rec.cancelled { return download_cancel_failure(c, fail, rec.info.status, rec.attempts, rec.retries) }
	if rec.err != .None {
		info := &rec.info // lifetime: this call owns the copied failure details.
		e := set_fail(c, fail, .Get_Object, rec.err, info.status,
			string(info.code[:info.code_n]), string(info.rid[:info.rid_n]), rec.attempts, rec.retries)
		if fail != nil { fail.part_number = rec.number }
		return e
	}
	if !parts.complete(group.state, span) {
		return set_fail(c, fail, .Get_Object, .Invalid_Response, 0, "", "", 0)
	}
	return .None
}
