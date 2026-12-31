package s3

// A download that hands the body to the caller while it arrives. The counting of what the caller was
// given is the proved package ./delivery. ./replay_stream runs traces of specs/stream.qnt through it.

import "core:mem"
import "../../vendor/odin-http-client/odin/http"
import "delivery"

Stream_Action :: http.Stream_Action // Continue, Stop

// Stream_Head describes the object that the bytes come from.
Stream_Head :: struct {
	meta:   Object_Meta,
	first:  u64, // place of the first byte in the object
	length: Maybe(u64), // bytes to come; nil if the server states no length
	total:  Maybe(u64), // length of the whole object, if stated
}

Stream_Options :: struct {
	range:         Maybe(Range_Spec),
	if_match:      Maybe(string), // wire-form ETag; also pins a strong tag
	if_none_match: Maybe(string),
	pin_total:     Maybe(u64), // checked with a range only, as in Get_Options
	max_bytes:     u64, // zero: no limit. The response cap of the client does not apply
}

// Stream_Hooks are called on the thread that runs the transport, which is the calling thread unless a
// transport hook uses another, and under no lock. open may be nil. chunk is required.
//
// open is called once, before the first chunk, when the first byte is there; for an empty object at the
// end. head is valid until get_object_stream returns, data until chunk returns. Neither may be changed.
// Each chunk gets the next bytes, never an empty slice. Anything but Continue ends the call.
// The time spent in a hook counts against the idle timeout. context.allocator in a hook is the one that
// get_object_stream was called with.
Stream_Hooks :: struct {
	user:  rawptr, // lifetime: the caller keeps it until get_object_stream returns
	open:  proc(user: rawptr, head: ^Stream_Head) -> Stream_Action,
	chunk: proc(user: rawptr, data: []u8) -> Stream_Action,
}

Stream_Result :: struct {
	head:      Stream_Head, // meta is owned by the client allocator
	delivered: u64,
}

stream_result_destroy :: proc(r: ^Stream_Result, allocator: mem.Allocator) {
	object_meta_destroy(&r.head.meta, allocator)
	r^ = {}
}

// Stream_Sink receives one call's answers. It lives in the frame of get_object_stream.
@(private)
Stream_Sink :: struct {
	c:         ^Client, // lifetime: this and the next two outlive the synchronous exchange
	spec:      ^Request_Spec, // the one that run reads
	info:      ^Run_Info,
	hooks:     Stream_Hooks,
	allocator: mem.Allocator, // the caller's context.allocator, for the hooks
	max_bytes: u64, // never zero
	// Both belong to the accepted answer of this attempt. Without one they are empty: no piece fits, and
	// the status is 0. head is owned until success moves it into the result.
	head:      Stream_Head,
	state:     delivery.State,
}

@(private = "file")
stream_forget :: proc(sink: ^Stream_Sink) {
	object_meta_destroy(&sink.head.meta, sink.c.allocator)
	sink.head = {}
	sink.state = {}
}

// stream_attempt runs before every attempt. An earlier one can have left the head of an answer that
// broke off before its first byte.
@(private = "file")
stream_attempt :: proc(user: rawptr, attempt: int) -> Error {
	stream_forget((^Stream_Sink)(user)) // lifetime: owned by get_object_stream
	return .None
}

// stream_accept decides about an answer that fits the request. length and total are what the range
// says; for a whole object they are nil and Content-Length counts, if there is one.
@(private)
stream_accept :: proc(g: ^Gate, status: int, h: []Header_Pair, first: u64, length, total: Maybe(u64)) -> http.Decision {
	sink := g.stream
	if sink.state.told { // no transport that follows the rules asks twice in one attempt
		g.reason = .Invalid_Response
		return {action = .Reject}
	}
	stream_forget(sink)
	meta, e := parse_object_meta(status, h, year_at(sink.info.now), sink.c.allocator)
	if e != .None {
		g.reason = e
		return {action = .Reject}
	}
	sink.head = {meta = meta, first = first, length = length, total = total}
	if length == nil && meta.has_length { sink.head.length, sink.head.total = meta.length, meta.length }

	n, known := sink.head.length.?
	if known && n > sink.max_bytes {
		g.reason = .Limit
		return {action = .Reject}
	}
	limit := n if known else sink.max_bytes
	sink.state = delivery.accept(limit, known)
	return {action = .Stream, limit = limit, expected = sink.head.length, stream = stream_chunk}
}

// stream_open tells the caller about the object. It is false if the caller wants nothing more.
@(private = "file")
stream_open :: proc(sink: ^Stream_Sink) -> bool {
	if sink.hooks.open == nil || sink.hooks.open(sink.hooks.user, &sink.head) == .Continue { return true }
	delivery.stop(&sink.state)
	return false
}

@(private = "file")
stream_chunk :: proc(user: rawptr, data: []u8) -> http.Stream_Action {
	// lifetime: the synchronous exchange borrows the gate and the sink of get_object_stream.
	g := (^Gate)(user)
	sink := g.stream
	context.allocator = sink.allocator // the HTTP client has put that of the client there
	if g.reason != .None { return .Stop } // the caller stopped, or a rule was broken: the reason stays
	if len(data) == 0 { return .Continue }
	if !delivery.fits(sink.state, u64(len(data))) {
		g.reason = .Invalid_Response
		return .Stop
	}
	if delivery.tell(&sink.state) {
		// From here on the caller knows about one object, so no other answer may follow. This comes
		// before the hook, and run reads the same Request_Spec.
		sink.spec.replayable = false
		if !stream_open(sink) {
			g.reason = .Invalid_Input
			return .Stop
		}
	}
	if !delivery.give(&sink.state, u64(len(data))) { // cannot fail: the caller was told and the piece fits
		g.reason = .Invalid_Response
		return .Stop
	}
	if sink.hooks.chunk(sink.hooks.user, data) != .Continue {
		delivery.stop(&sink.state)
		g.reason = .Invalid_Input
		return .Stop
	}
	return .Continue
}

// stream_end judges an answer that the transport calls whole.
@(private = "file")
stream_end :: proc(sink: ^Stream_Sink, g: ^Gate, r: ^http.Response) -> Error {
	if g.reason != .None { return g.reason }
	if r.head.status != sink.head.meta.status { return .Invalid_Response }
	if r.count != sink.state.delivered || !delivery.whole(sink.state) { return .Invalid_Response }
	if delivery.tell(&sink.state) && !stream_open(sink) { return .Invalid_Input } // an empty object
	return .None
}

// get_object_stream gives the body of an object, or of a range of it, to hooks.chunk while it arrives.
//
// Bytes that were given are not yet a success: only the return value is. Once the caller was told about
// the object, the request is not repeated; an error then ends the call, and Failure.delivered says how
// many bytes chunk got. To go on, call again with an open range that begins at head.first + delivered
// and with if_match set to the quoted ETag that was copied in open. If the first call had a closed
// range, keep its last byte.
//
// A hook that stops the call ends it with Invalid_Input and Failure.cancelled. After an error the
// result is empty. On success release it with stream_result_destroy and the client allocator.
get_object_stream :: proc(
	c: ^Client, bucket, key: string, hooks: Stream_Hooks, opts: Stream_Options = {}, fail: ^Failure = nil,
) -> (Stream_Result, Error) {
	if e := authorize(c, .Get_Object, fail); e != .None { return {}, e }
	if hooks.chunk == nil { return {}, set_fail(c, fail, .Get_Object, .Invalid_Input, 0, "", "", 0) }

	limit := opts.max_bytes if opts.max_bytes > 0 else max(u64)
	info: Run_Info
	// lifetime: this frame owns the parts, the gate, the sink and the request until run has returned.
	sink := Stream_Sink{c = c, info = &info, hooks = hooks, allocator = context.allocator, max_bytes = limit}
	moved := false
	defer if !moved { stream_forget(&sink) }
	g := Gate{op = .Get_Object, stream = &sink}
	parts: Get_Parts
	defer get_parts_destroy(&parts)
	if e := get_parts_prepare(&parts, c, bucket, key, opts.range, opts.if_match, opts.if_none_match, opts.pin_total, &g); e != .None {
		return {}, set_fail(c, fail, .Get_Object, e, 0, "", "", 0)
	}
	s := get_parts_request(&parts, &g)
	s.on_attempt, s.sink = stream_attempt, &sink
	s.max_response = limit // else the cap for answers in memory would end the stream
	sink.spec = &s

	r, e := run(c, &s, fail, &info)
	if e == .None {
		defer http.response_destroy(&r)
		e = stream_end(&sink, &g, &r)
		if e != .None { set_fail(c, fail, .Get_Object, e, r.head.status, "", "", info.attempts, info.retries) }
	} else if sink.state.stopped && e != .Invalid_Input {
		// The transport has its own reason for the end, but the caller's came first.
		e = set_fail(c, fail, .Get_Object, .Invalid_Input, sink.head.meta.status, "", "", info.attempts, info.retries)
	}
	if e != .None {
		if fail != nil { // set_fail has cleared these
			fail.delivered = sink.state.delivered
			fail.cancelled ||= sink.state.stopped
		}
		return {}, e
	}
	moved = true
	return Stream_Result{head = sink.head, delivered = sink.state.delivered}, .None
}
