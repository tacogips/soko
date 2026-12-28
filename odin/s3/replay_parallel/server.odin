#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "../../../vendor/odin-http-client/odin/http"

UNIT :: 65536 // the smallest part size that the client accepts
RETRIES :: 1
URL :: "http://127.0.0.1:9/example-bucket/book"
TAG :: "\"v1\""
OLD_TEXT :: "old"

// Mutation makes one part of the runner wrong, to show that the comparison notices it.
Mutation :: enum {
	None,
	Drop_Fail, // the driver of `parts` does not send Fail
	Short_Finish, // the driver of `parts` finishes with one byte less
	Other_Part, // another waiting request gets the answer
	Object_Start, // the bytes of the start of the object are sent for a range
	Deaf_Cancel, // the callback takes the cancel but returns false
	Extra_Busy, // a 503 is repeated once more than the trace says
}

// object is the whole object. No period of its bytes divides a unit. It is written before main.
object: [MAX_TOTAL * UNIT]u8

@(init, private = "file")
fill_object :: proc "contextless" () {
	for &b, i in object { b = u8((u32(i) * 2654435761) >> 24) }
}

// Server stands for the network and for the caller's cancel button. It decides only which
// waiting request is answered next. An event happens when exactly the requests wait that the
// trace says; a request that is not expected, or does not come in time, is a mismatch.
Server :: struct {
	rows:     []Row, // borrowed from the replay
	mutation: Mutation,
	limit:    time.Duration, // for the next event
	dest:     string,
	length:   [16]u8, // text of the object's length
	lock:     sync.Mutex,
	cond:     sync.Cond, // signalled after every change of the fields below
	// Guarded by lock until the call has returned.
	at:       int, // state after the last event
	since:    time.Tick, // the last event or arrival
	waiting:  Parts,
	sent:     [MAX_PARTS]int, // GETs for each part
	heads:    int,
	pressed:  bool, // the caller has cancelled
	ending:   bool, // the trace ended while the call was running
	field:    string, // first mismatch
	bad_at:   int,
}

// miss_locked records the first mismatch and wakes everybody, so that the call ends.
miss_locked :: proc(s: ^Server, field: string) {
	if s.field == "" { s.field, s.bad_at = field, s.at }
	sync.cond_broadcast(&s.cond)
}

miss :: proc(s: ^Server, field: string) {
	sync.mutex_lock(&s.lock)
	defer sync.mutex_unlock(&s.lock)
	miss_locked(s, field)
}

step_locked :: proc(s: ^Server) {
	s.at += 1
	s.since = time.tick_now()
	sync.cond_broadcast(&s.cond)
}

clock :: proc(_: rawptr) -> (i64, bool) { return 1767225600, true }

sleep :: proc(_: rawptr, _: u64) {} // the waits are the subject of s3.qnt

// cancel is the callback of the caller, on the thread that made the call.
cancel :: proc(user: rawptr) -> bool {
	s := (^Server)(user) // lifetime: owned by replay_call for the whole call
	sync.mutex_lock(&s.lock)
	defer sync.mutex_unlock(&s.lock)
	if s.field != "" || s.pressed { return s.mutation != .Deaf_Cancel || s.field != "" }
	row := s.rows[s.at]
	last := s.at + 1 == len(s.rows)
	if s.heads > 0 && s.waiting == row.held && !row.stopped && (last || s.rows[s.at + 1].act == "cancel") {
		s.pressed = true
		if last {
			s.ending = true
			sync.cond_broadcast(&s.cond)
		} else {
			step_locked(s)
		}
		return s.mutation != .Deaf_Cancel
	}
	if s.heads > 0 && time.tick_since(s.since) > s.limit {
		miss_locked(s, "held") // the requests that the trace expects do not come
		return true
	}
	return false
}

count_parts :: proc(c: Config) -> int { return (c.length + c.size - 1) / c.size }

// units is the number of units of part p, on its own arithmetic.
units :: proc(c: Config, p: int) -> int { return min(c.size, c.length - p * c.size) }

range_of :: proc(c: Config, p: int) -> (first, last: int) {
	first = (c.first + p * c.size) * UNIT
	return first, first + units(c, p) * UNIT - 1
}

field_of :: proc(fields: []http.Field, name: string) -> string {
	for f in fields { if strings.equal_fold(f.name, name) { return f.value } }
	return ""
}

// stop ends a request with a failure that the client never repeats.
stop :: proc() -> (http.Response, http.Failure) {
	return {}, {err = .Tls_Validation, phase = .Handshake}
}

old_file :: proc(s: ^Server) -> bool {
	buffer: [len(OLD_TEXT) + 1]u8
	f, err := os.open(s.dest)
	if err != nil { return false }
	defer os.close(f)
	n, _ := os.read(f, buffer[:])
	return n == len(OLD_TEXT) && string(buffer[:n]) == OLD_TEXT
}

head :: proc(s: ^Server, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	sync.mutex_lock(&s.lock)
	s.heads += 1
	s.since = time.tick_now()
	if s.heads != 1 || req.uri != URL { miss_locked(s, "request") }
	sync.mutex_unlock(&s.lock)
	fields, err := make([]http.Field, 2, allocator)
	if err != nil { return {}, {err = .Allocation} }
	// lifetime: the text belongs to the server, which outlives the call.
	fields[0] = {"content-length", fmt.bprintf(s.length[:], "%d", s.rows[0].cfg.total * UNIT)}
	fields[1] = {"etag", TAG}
	h := http.Head{status = 200, fields = fields}
	if req.decide(req.user, &h).action != .Memory { miss(s, "request") }
	return {head = h, allocator = allocator}, {}
}

// arrive registers the GET and returns its part.
arrive :: proc(s: ^Server, req: http.Request) -> (part: int, ok: bool) {
	c := s.rows[0].cfg
	buffer: [64]u8
	part = -1
	for p in 0 ..< count_parts(c) {
		first, last := range_of(c, p)
		if field_of(req.headers, "range") == fmt.bprintf(buffer[:], "bytes=%d-%d", first, last) { part = p }
	}
	sync.mutex_lock(&s.lock)
	defer sync.mutex_unlock(&s.lock)
	if part < 0 || req.method != .GET || req.uri != URL || field_of(req.headers, "if-match") != TAG {
		miss_locked(s, "request")
		return part, false
	}
	s.sent[part] += 1
	row := s.rows[s.at]
	if part in s.waiting || part not_in row.held {
		miss_locked(s, "held")
	} else if s.sent[part] > row.tries[part] {
		miss_locked(s, "tries")
	}
	s.waiting += {part}
	s.since = time.tick_now()
	sync.cond_broadcast(&s.cond)
	return part, s.field == ""
}

// await blocks until the trace answers part p. kind is "late" for a request that the client
// must refuse, and "" after a mismatch.
await :: proc(s: ^Server, p: int) -> (kind: string) {
	sync.mutex_lock(&s.lock)
	defer sync.mutex_unlock(&s.lock)
	for s.field == "" {
		row := s.rows[s.at]
		if s.waiting - row.held != {} { // an answer went to another request
			miss_locked(s, "held")
			break
		}
		last := s.at + 1 == len(s.rows)
		if last && (s.ending || (s.waiting == row.held && row.stopped)) {
			return "late" // the trace does not say more; the request stays in waiting
		}
		if !last && s.waiting == row.held {
			next := s.rows[s.at + 1]
			turn := next.part == p
			if s.mutation == .Other_Part && card(s.waiting) > 1 { turn = !turn }
			if turn && (next.act == "answer" || next.act == "late") {
				s.waiting -= {p}
				kind = next.kind if next.act == "answer" else "late"
				if s.mutation == .Extra_Busy && kind == "ok" && row.kind == "busy" && row.part == p { kind = "busy" }
				step_locked(s)
				return kind
			}
		}
		left := s.limit - time.tick_since(s.since)
		if left <= 0 {
			miss_locked(s, "held")
			break
		}
		sync.cond_wait_with_timeout(&s.cond, &s.lock, left)
	}
	return ""
}

// Reply is the head and the bytes of one GET answer. The text of the fields is in it.
Reply :: struct {
	status: int,
	text:   [2][64]u8,
	fields: [3]http.Field,
	bytes:  []u8,
}

// part_reply builds a 206 for part p in place, because its fields point into it.
part_reply :: proc(r: ^Reply, c: Config, p: int) {
	first, last := range_of(c, p)
	r.status = 206
	r.bytes = object[first:last + 1]
	r.fields = {
		{"content-range", fmt.bprintf(r.text[0][:], "bytes %d-%d/%d", first, last, c.total * UNIT)},
		{"content-length", fmt.bprintf(r.text[1][:], "%d", last - first + 1)},
		{"etag", TAG},
	}
}

// refused asks the client about a right answer until it says no: it has seen the stop.
refused :: proc(s: ^Server, req: http.Request, r: ^Reply) -> bool {
	for start := time.tick_now(); time.tick_since(start) < s.limit; {
		h := http.Head{status = r.status, fields = r.fields[:]}
		if req.decide(req.user, &h).action == .Reject { return true }
		thread.yield()
	}
	return false
}

transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	s := (^Server)(user) // lifetime: owned by replay_call, which returns after every worker was joined
	if req.method == .HEAD { return head(s, req, allocator) }
	p, expected := arrive(s, req)
	if !expected { return stop() }
	kind := await(s, p)
	if kind == "" { return stop() }
	if !old_file(s) {
		miss(s, "dest")
		return stop()
	}
	c := s.rows[0].cfg
	r: Reply
	part_reply(&r, c, p)
	switch kind {
	case "late":
		if !refused(s, req, &r) { miss(s, "late") }
		return {}, {err = .Head_Rejected, phase = .Head, status = r.status}
	case "busy": r.status = 503
	case "changed": r.status = 412
	case "other": r.fields[2].value = "\"v2\""
	case "ignored":
		r.status = 200
		r.bytes = object[:c.total * UNIT]
		r.fields[1].value = string(cstring(&s.length[0])) // the length of the object
	}
	fields := r.fields[1:] if r.status != 206 else r.fields[:]
	h := http.Head{status = r.status, fields = fields}
	d := req.decide(req.user, &h)
	if r.status >= 300 { return {head = {status = r.status}, allocator = allocator}, {} }
	if d.action == .Reject { return {}, {err = .Head_Rejected, phase = .Head, status = r.status} }
	if d.action != .Stream || d.stream == nil || d.expected != Maybe(u64)(u64(len(r.bytes))) ||
	   d.limit != u64(len(r.bytes)) || req.limits.max_response != u64(len(r.bytes)) {
		miss(s, "request")
		return stop()
	}
	send := r.bytes[:UNIT] if kind == "cut" else r.bytes
	if s.mutation == .Object_Start { send = object[p * c.size * UNIT:][:len(send)] }
	CHUNK :: 20_000 // does not divide a unit
	for rest := send; len(rest) > 0; {
		n := min(CHUNK, len(rest))
		if d.stream(req.user, rest[:n]) == .Stop { return {}, {err = .Cancelled, phase = .Body, status = r.status} }
		rest = rest[n:]
	}
	if kind == "cut" { return {}, {err = .Truncated, phase = .Body, status = r.status, committed = UNIT} }
	return {head = {status = r.status}, count = u64(len(r.bytes)), allocator = allocator}, {}
}
