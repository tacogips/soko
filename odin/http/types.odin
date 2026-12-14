package http

import "core:mem"
import "core:time"

// Fixed protocol bounds (design.md, invariant 3 and 4).
MAX_HEAD_BYTES :: 64 * 1024
MAX_LINE_BYTES :: 8 * 1024
MAX_FIELDS :: 128
MAX_INTERIM :: 4
MAX_TRAILER_BYTES :: 16 * 1024
MAX_TRAILER_FIELDS :: 64
MAX_CHUNK_LINE :: 128
SCRATCH_BYTES :: 64 * 1024

DEFAULT_MEMORY_CAP :: u64(16 * 1024 * 1024)
DEFAULT_ERROR_CAP :: u64(1 * 1024 * 1024)
DEFAULT_META_CAP :: u64(8 * 1024 * 1024)

Method :: enum {
	GET,
	HEAD,
	PUT,
	POST,
	DELETE,
}

// Ordered, borrowed header pair. Never folded, trimmed, sorted or merged.
Field :: struct {
	name:  string,
	value: string,
}

Error :: enum {
	None,
	Invalid_Input,
	Policy_Denied,
	Resolution,
	Connect,
	Tls_Validation,
	Tls_Protocol,
	Timeout,
	Socket_Io,
	Invalid_Framing,
	Unsupported_Framing,
	Truncated,
	Limit,
	Head_Rejected,
	Length_Mismatch,
	File_Io,
	Allocation,
}

Phase :: enum {
	Validate,
	Dial,
	Handshake,
	Send,
	Head,
	Body,
	Done,
}

// Typed failure. Never carries URIs, header values, bodies or paths.
Failure :: struct {
	err:       Error,
	phase:     Phase,
	status:    int, // parsed final status, 0 if none
	committed: u64, // decoded bytes already delivered to the sink
}

Limits :: struct {
	max_upload:   u64,
	max_response: u64, // success-body cap (2xx) for memory
	max_error:    u64, // non-2xx body cap
	max_meta:     u64, // aggregate chunk-size/CRLF bytes
	connect:      time.Duration, // zero selects the default
	request:      time.Duration, // start through final head; zero selects the default
	idle:         time.Duration, // body idle budget; zero selects request
}

default_limits :: proc() -> Limits {
	return Limits{
		max_upload   = DEFAULT_MEMORY_CAP,
		max_response = DEFAULT_MEMORY_CAP,
		max_error    = DEFAULT_ERROR_CAP,
		max_meta     = DEFAULT_META_CAP,
		connect      = 10 * time.Second,
		request      = 60 * time.Second,
		idle         = 60 * time.Second,
	}
}

// Zero durations select defaults. Negative durations are invalid input.
normalize_limits :: proc(l: Limits) -> (Limits, Error) {
	r := l
	d := default_limits()
	if r.connect < 0 || r.request < 0 || r.idle < 0 { return r, .Invalid_Input }
	if r.connect == 0 { r.connect = d.connect }
	if r.request == 0 { r.request = d.request }
	if r.idle == 0 { r.idle = r.request }
	return r, .None
}

// now + d on the monotonic clock without signed overflow.
deadline_add :: proc "contextless" (now: i64, d: time.Duration) -> (deadline: i64, ok: bool) {
	if now < 0 || d < 0 || i64(d) > max(i64) - now { return 0, false }
	return now + i64(d), true
}

// Region of an open regular file. The caller owns the descriptor.
File_Region :: struct {
	fd:     i32,
	offset: u64,
	length: u64, // exact bytes for a source; capacity for a sink
}

Source :: union {
	[]u8,
	File_Region,
}

Sink_Action :: enum {
	Reject,
	Memory,
	File,
}

// Caller decision made on the borrowed final head, before any sink write.
Decision :: struct {
	action:   Sink_Action,
	limit:    u64, // tighter cap; applied together with the file capacity
	expected: Maybe(u64), // exact decoded length when set
	region:   File_Region, // used when action == .File
}

Decide_Proc :: proc(user: rawptr, head: ^Head) -> Decision

Request :: struct {
	method:      Method,
	uri:         string,
	headers:     []Field,
	source:      Source,
	allow_plain: bool,
	limits:      Limits,
	decide:      Decide_Proc, // nil selects the default policy
	user:        rawptr,
}

// Owned result. Free with response_destroy.
Response :: struct {
	head:      Head,
	count:     u64,
	body:      []u8, // nil for file sinks and empty bodies
	allocator: mem.Allocator,
}

response_destroy :: proc(r: ^Response) {
	head_destroy(&r.head, r.allocator)
	if r.body != nil { delete(r.body, r.allocator) }
	r^ = {}
}
