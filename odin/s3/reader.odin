package s3

// A reader of one version of one object. It joins ranges that lie close together (reader_plan.odin),
// fetches the joined ranges with the workers of part_group.odin, and can keep the end of the object.
// ./replay_reader runs traces of specs/reader.qnt through this code.

import "core:mem"
import "core:strings"
import "parts"
import "spans"

// Read_Range is one wanted piece: `length` bytes from `offset`.
Read_Range :: spans.Want

DEFAULT_READ_GAP :: u64(64 << 10)
DEFAULT_READ_SPAN :: u64(8 << 20)
DEFAULT_READ_EXTRA :: u64(256 << 10)
DEFAULT_READ_BYTES :: u64(64 << 20)

Reader_Options :: struct {
	gap:         Maybe(u64), // most unasked bytes between two joined ranges; nil: default. 0: only ranges that touch
	max_span:    Maybe(u64), // most bytes of a joined request; a single range may be longer
	max_extra:   Maybe(u64), // most unasked bytes in one request
	max_bytes:   u64, // most bytes that one call fetches, unasked ones included; zero: default
	workers:     int, // most requests at the same time; zero: DEFAULT_DOWNLOAD_WORKERS
	cancel:      Upload_Cancel, // called only on the thread that called the reader
	cancel_user: rawptr, // lifetime: borrowed from the caller until reader_close
}

// Reader begins as {} or closed. Only meta and size are for the caller, who does not change them.
// Several threads may call read_range and read_ranges at once if the hooks and the allocator of the
// client allow it; prefetch_tail and reader_close need the reader alone.
Reader :: struct {
	meta:      Object_Meta, // of the HEAD, owned
	size:      u64, // of the object
	client:    ^Client, // lifetime: the caller's, until reader_close; nil: not open
	target:    Target, // owned
	if_match:  string, // the quoted tag, owned
	limits:    spans.Limits,
	max_bytes: u64,
	workers:   int,
	cancel:    Upload_Cancel,
	user:      rawptr, // lifetime: Reader_Options.cancel_user
	tail:      []u8, // the last len(tail) bytes of the object, owned
}

// Ranges is the answer of read_ranges. The slices of `data` are views, one for each range in the
// order of the call; they can share bytes, so nobody may write to them. ranges_destroy ends them all.
Ranges :: struct {
	data:      [][]u8,
	answers:   [][]u8, // owned, as is data itself
	allocator: mem.Allocator,
}

ranges_destroy :: proc(r: ^Ranges) {
	answers_destroy(r.answers, r.allocator)
	delete(r.data, r.allocator)
	r^ = {}
}

@(private = "file")
answers_destroy :: proc(answers: [][]u8, allocator: mem.Allocator) {
	for a in answers { delete(a, allocator) }
	delete(answers, allocator)
}

@(private = "file")
reader_fail :: proc(c: ^Client, fail: ^Failure, e: Error) -> Error {
	return set_fail(c, fail, .Get_Object, e, 0, "", "", 0)
}

// reader_open sends one HEAD and pins the object that it finds. The client must outlive the reader
// and stay where it is. An object without a length or without a strong ETag is Invalid_Response.
reader_open :: proc(
	r: ^Reader, c: ^Client, bucket, key: string, opts: Reader_Options = {}, fail: ^Failure = nil,
) -> Error {
	r^ = {}
	if e := authorize(c, .Get_Object, fail); e != .None { return e }
	n := Reader{
		client = c, cancel = opts.cancel, user = opts.cancel_user,
		max_bytes = opts.max_bytes if opts.max_bytes > 0 else DEFAULT_READ_BYTES,
		workers = opts.workers if opts.workers != 0 else DEFAULT_DOWNLOAD_WORKERS,
		limits = {
			gap = opts.gap.? or_else DEFAULT_READ_GAP,
			span = opts.max_span.? or_else DEFAULT_READ_SPAN,
			extra = opts.max_extra.? or_else DEFAULT_READ_EXTRA,
		},
	}
	// A length up to max_bytes goes into make, which takes an int.
	if n.workers < 1 || n.workers > MAX_DOWNLOAD_WORKERS || n.max_bytes > u64(max(int)) {
		return reader_fail(c, fail, .Invalid_Input)
	}
	if cancel_requested(c.cancel) || (n.cancel != nil && n.cancel(n.user)) { return download_cancel_failure(c, fail, 0, 0, 0) }

	opened := false
	defer if !opened { reader_close(&n) } // a local: success moves it into r
	e: Error
	n.target, e = build_target(c.parts, c.addressing, bucket, key, nil, c.allocator)
	if e != .None { return reader_fail(c, fail, e) }
	head: Run_Info
	n.meta, e = head_object_info(c, bucket, key, nil, fail, &head, nil)
	if e != .None { return e }
	if !n.meta.has_length || !n.meta.has_etag || n.meta.etag_weak {
		return set_fail(c, fail, .Head_Object, .Invalid_Response, n.meta.status, "", "", head.attempts, head.retries)
	}
	n.size = n.meta.length
	ae: mem.Allocator_Error
	n.if_match, ae = strings.concatenate({"\"", n.meta.etag, "\""}, c.allocator)
	if ae != nil { return reader_fail(c, fail, .Allocation) }
	r^ = n
	opened = true
	return .None
}

// reader_close ends the reader and every view of its tail. It may be called after a failed
// reader_open, and again.
reader_close :: proc(r: ^Reader) {
	if r.client != nil {
		a := r.client.allocator
		object_meta_destroy(&r.meta, a)
		target_destroy(&r.target, a)
		delete(r.if_match, a)
		delete(r.tail, a)
	}
	r^ = {}
}

// reader_ready is the first check of every call.
@(private = "file")
reader_ready :: proc(r: ^Reader, fail: ^Failure) -> Error {
	if r.client == nil { // and with it no allocator, which an empty code and id do not need
		if fail != nil {
			failure_destroy(fail)
			fail.err, fail.operation = .Invalid_Input, .Get_Object
		}
		return .Invalid_Input
	}
	if e := authorize(r.client, .Get_Object, fail); e != .None { return e }
	if cancel_requested(r.client.cancel) { return download_cancel_failure(r.client, fail, 0, 0, 0) }
	return .None
}

@(private = "file")
Reader_Group :: struct {
	using workers: Part_Group, // the first field: the hook gets its address
	list:    []spans.Span, // lifetime: the plan of the call, until all threads join
	answers: [][]u8, // one for each span. A worker writes only into those that it has claimed
}
#assert(offset_of(Reader_Group, workers) == 0)

@(private = "file")
reader_put :: proc(user: rawptr, at: u64, data: []u8) -> bool {
	answer := (^[]u8)(user)^ // lifetime: reader_fetch owns it until all threads join
	return copy(answer[at:], data) == len(data)
}

@(private = "file")
reader_work :: proc(workers: ^Part_Group, index: u64) -> (u64, Part_Failure) {
	group := (^Reader_Group)(workers) // lifetime: its first field; reader_fetch owns the group
	s := group.list[index]
	part := parts.Part{first = s.first, last = s.last, length = spans.bytes(s)}
	return 1, fetch_part(group, index, part, {user = &group.answers[index], put = reader_put})
}

// reader_fetch sends one request for each span and returns the answers in the same order, or none.
// The spans together are at most max_bytes long. All memory is taken and released on this thread.
@(private = "file")
reader_fetch :: proc(r: ^Reader, list: []spans.Span, fail: ^Failure) -> ([][]u8, Error) {
	c := r.client
	if len(list) == 0 { return nil, .None }
	answers, ae := make([][]u8, len(list), c.allocator)
	if ae != nil { return nil, reader_fail(c, fail, .Allocation) }
	whole := false
	defer if !whole { answers_destroy(answers, c.allocator) }
	for s, i in list {
		answers[i], ae = make([]u8, int(spans.bytes(s)), c.allocator)
		if ae != nil { return nil, reader_fail(c, fail, .Allocation) }
	}
	pieces := u64(len(list))
	// lifetime: r, list and answers outlive the workers, which join_part_workers joins.
	group := Reader_Group{
		workers = {
			client = c, target = r.target, tag = r.meta.etag, if_match = r.if_match, total = r.size,
			pieces = pieces, work = reader_work,
		},
		list = list, answers = answers,
	}
	join_part_workers(&group, {workers = r.workers, cancel = r.cancel, cancel_user = r.user, may_borrow = true})
	// The spans differ in length, so the group counts requests: one for each.
	if e := part_group_end(&group, {first = 0, length = pieces, size = 1}, fail); e != .None { return nil, e }
	whole = true
	return answers, .None
}

// read_ranges gets every range from the pinned object, or nothing. Ranges that lie close together
// share a request, and each request is repeated on its own. The ranges may come in any order, overlap
// and repeat; an empty one costs nothing. One that does not end in the object is Invalid_Range.
// If more than max_bytes had to be fetched, the call is refused with Limit before it sends anything.
// Precondition_Failed: the object was replaced; open a new reader.
read_ranges :: proc(r: ^Reader, wants: []Read_Range, fail: ^Failure = nil) -> (Ranges, Error) {
	if e := reader_ready(r, fail); e != .None { return {}, e }
	c := r.client
	for w in wants { if !spans.inside(w, r.size) { return {}, reader_fail(c, fail, .Invalid_Range) } }
	plan, pe := read_plan(wants, r.limits, r.max_bytes, c.allocator)
	if pe != .None { return {}, reader_fail(c, fail, pe) }
	defer read_plan_destroy(&plan)
	data, ae := make([][]u8, len(wants), c.allocator)
	if ae != nil { return {}, reader_fail(c, fail, .Allocation) }
	answers, e := reader_fetch(r, plan.list[:plan.count], fail)
	if e != .None {
		delete(data, c.allocator)
		return {}, e
	}
	for w, i in wants {
		if w.length == 0 { continue }
		at := plan.places[i]
		data[i] = answers[at.span][at.at:][:w.length]
	}
	return Ranges{data = data, answers = answers, allocator = c.allocator}, .None
}

// reader_one fetches one range, which is not empty and ends in the object.
@(private = "file")
reader_one :: proc(r: ^Reader, w: Read_Range, fail: ^Failure) -> ([]u8, Error) {
	room := spans.Room{limit = r.max_bytes}
	list := [1]spans.Span{spans.single(w)}
	if !spans.take(&room, list[0]) { return nil, reader_fail(r.client, fail, .Limit) }
	answers, e := reader_fetch(r, list[:], fail)
	if e != .None { return nil, e }
	data := answers[0] // moved to the caller
	delete(answers, r.client.allocator)
	return data, .None
}

// read_range gets one range. The bytes belong to the caller, who deletes them with the allocator of
// the client. A range that lies in the tail kept by prefetch_tail is copied from there.
read_range :: proc(r: ^Reader, offset, length: u64, fail: ^Failure = nil) -> ([]u8, Error) {
	if e := reader_ready(r, fail); e != .None { return nil, e }
	w := Read_Range{offset = offset, length = length}
	if !spans.inside(w, r.size) { return nil, reader_fail(r.client, fail, .Invalid_Range) }
	if length == 0 { return nil, .None }
	first := r.size - u64(len(r.tail)) // of the tail
	if offset < first { return reader_one(r, w, fail) }
	data, ae := make([]u8, int(length), r.client.allocator) // not longer than the tail
	if ae != nil { return nil, reader_fail(r.client, fail, .Allocation) }
	copy(data, r.tail[offset - first:])
	return data, .None
}

// prefetch_tail keeps the last bytes of the object, `length` of them or all, and returns a view of
// them that is valid until the next prefetch_tail or reader_close. If the kept tail is long enough,
// nothing is sent. After an error the kept tail and its views are as they were.
prefetch_tail :: proc(r: ^Reader, length: u64, fail: ^Failure = nil) -> ([]u8, Error) {
	if e := reader_ready(r, fail); e != .None { return nil, e }
	n := min(length, r.size)
	kept := u64(len(r.tail))
	if n <= kept { return r.tail[kept - n:], .None }
	data, e := reader_one(r, {offset = r.size - n, length = n}, fail)
	if e != .None { return nil, e }
	delete(r.tail, r.client.allocator)
	r.tail = data
	return data, .None
}
