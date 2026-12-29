#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:time"
import "../../../vendor/odin-http-client/odin/http"

UNIT :: 5 << 20 // the smallest part size that the client accepts
RETRIES :: 1
OBJECT :: "http://127.0.0.1:9/example-bucket/object"

// Mutation makes one part of the runner wrong, to show that the comparison notices it.
Mutation :: enum {
	None,
	Condition_Dropped, // the condition never reaches the server
	Other_Piece, // the server gets the bytes of another part
	Other_Part, // another waiting request gets the answer
	Deaf_Hook, // one call of the progress hook is lost
	Deaf_Cancel, // the hook takes the cancel but returns false
	Extra_Busy, // a 503 more than the trace says
	Always_Removed, // the DELETE is answered 204 although nothing is open
}

// memory is what the caller uploads: two pieces of UNIT and one of a byte. It is written before main.
memory: [2 * UNIT + 1]u8

@(init, private = "file")
fill_memory :: proc "contextless" () {
	for &b, i in memory { b = u8((u32(i) * 2654435761) >> 24) }
}

// Server is the network, the store and the caller's two hooks. It decides from the request alone;
// the trace says which waiting request is answered next, and what happens to that answer. An event
// happens when exactly the requests wait that the trace says and the hook has heard exactly of the
// parts that it says. Anything else, or nothing at all for `limit`, is a mismatch.
Server :: struct {
	rows:      []Row, // borrowed from the replay
	mutation:  Mutation,
	limit:     time.Duration,
	data:      []u8, // borrowed: what this call uploads
	caller:    int, // the thread that made the call
	allocator: mem.Allocator, // under the client's own
	lock:      sync.Mutex,
	cond:      sync.Cond, // signalled after every change of the fields below
	// Guarded by lock until the call has returned.
	at:        int, // state after the last event
	since:     time.Tick, // the last event, arrival or report
	waiting:   Parts,
	acked:     Parts, // answered with a tag
	tries:     [MAX_PARTS]int,
	stored:    [MAX_PARTS]int, // the piece that arrived for each part
	made:      [MAX_PARTS]int,
	object:    string,
	open:      bool,
	creates:   int,
	heard:     u64, // the last count of the progress hook
	calls:     int,
	failing:   rawptr, // the URI of the part that stopped the upload
	recorded:  bool, // it was freed, so the client has recorded the failure
	ending:    bool, // the trace ended while the call was running
	field:     string, // first mismatch
	bad_at:    int,
}

// miss records the first mismatch and wakes everybody, so that the call ends. The caller holds the lock.
miss :: proc(s: ^Server, field: string) {
	if s.field == "" { s.field, s.bad_at = field, s.at }
	sync.cond_broadcast(&s.cond)
}

happened :: proc(s: ^Server) {
	s.since = time.tick_now()
	sync.cond_broadcast(&s.cond)
}

bytes_of :: proc(c: Config, parts: Parts) -> (n: u64) {
	for p in parts { n += UNIT if p < c.parts - 1 else 1 }
	return
}

// settled says that the client did everything that belongs to the state `at`, and compares it.
settled :: proc(s: ^Server) -> bool {
	row := s.rows[s.at]
	told := bytes_of(row.cfg, row.told)
	if s.heard > told { miss(s, "told") }
	if s.field != "" || s.waiting != row.held || s.heard != told { return false }
	compare(s)
	return s.field == ""
}

compare :: proc(s: ^Server) {
	row := s.rows[s.at]
	given := 0
	for n in s.tries { if n > 0 { given += 1 } }
	switch {
	case s.tries != row.tries:
		miss(s, "tries")
	case given != row.given || row.stopped && row.claimed != row.given:
		miss(s, "given")
	case s.acked != row.acked:
		miss(s, "acked")
	case s.stored != row.stored:
		miss(s, "stored")
	case s.object != row.object:
		miss(s, "object")
	case s.made != row.made:
		miss(s, "made")
	case s.open != row.open:
		miss(s, "open")
	}
}

last_row :: proc(s: ^Server) -> bool { return s.at + 1 == len(s.rows) }

// late_field is what did not happen in time.
late_field :: proc(s: ^Server) -> string {
	row := s.rows[s.at]
	if s.waiting != row.held { return "held" }
	return "told" if s.heard != bytes_of(row.cfg, row.told) else "recorded"
}

clock :: proc(_: rawptr) -> (i64, bool) { return 1767225600, true }

sleep :: proc(_: rawptr, _: u64) {}

progress :: proc(user: rawptr, done: u64, total: Maybe(u64)) {
	s := (^Server)(user) // lifetime: owned by replay_rows, which returns after every worker was joined
	sync.mutex_lock(&s.lock)
	defer sync.mutex_unlock(&s.lock)
	s.calls += 1
	if s.mutation == .Deaf_Hook && s.calls == 1 { return }
	if done <= s.heard || total != u64(len(s.data)) || sync.current_thread_id() != s.caller { miss(s, "progress") }
	s.heard = done
	happened(s)
}

// cancel is used only for a trace that cancels.
cancel :: proc(user: rawptr) -> bool {
	s := (^Server)(user) // lifetime: as in progress
	sync.mutex_lock(&s.lock)
	defer sync.mutex_unlock(&s.lock)
	if s.field != "" { return true }
	if last_row(s) || s.rows[s.at + 1].act != "cancel" { return false }
	if !settled(s) {
		// The first polls come before the upload has begun.
		if s.creates > 0 && time.tick_since(s.since) > s.limit { miss(s, late_field(s)) }
		return s.field != ""
	}
	s.at += 1
	happened(s)
	return s.mutation != .Deaf_Cancel
}

// watch is the allocator of the client. It notices that a worker frees the URI of the part that
// failed, which it does after the client has recorded the failure.
watch :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Server)(data) // lifetime: as in progress
	if mode == .Free && old != nil {
		sync.mutex_lock(&s.lock)
		if old == s.failing {
			s.recorded = true
			happened(s)
		}
		sync.mutex_unlock(&s.lock)
	}
	return s.allocator.procedure(s.allocator.data, mode, size, alignment, old, old_size, loc)
}

header :: proc(req: http.Request, name: string) -> (value: string, count: int) {
	for h in req.headers {
		if !strings.equal_fold(h.name, name) { continue }
		value = h.value
		count += 1
	}
	return
}

reply :: proc(status: int, tag, body: string, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	r := http.Response{head = {status = status}, count = u64(len(body)), allocator = allocator}
	if tag != "" {
		fields, fe := make([]http.Field, 1, allocator)
		if fe != nil { return {}, {err = .Allocation, phase = .Head} }
		fields[0] = {"ETag", tag}
		r.head.fields = fields
	}
	if body != "" {
		data, de := make([]u8, len(body), allocator)
		if de != nil {
			delete(r.head.fields, allocator)
			return {}, {err = .Allocation, phase = .Body}
		}
		copy(data, body)
		r.body = data
	}
	return r, {}
}

document :: proc($code: string) -> string { return "<Error><Code>" + code + "</Code></Error>" }

// stop ends a request with a failure that the client never repeats.
stop :: proc() -> (http.Response, http.Failure) {
	return {}, {err = .Tls_Validation, phase = .Handshake}
}

transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	s := (^Server)(user) // lifetime: as in progress
	sent, _ := req.source.([]u8)
	commits := req.method == .POST && req.uri == OBJECT + "?uploadId=id"
	condition, conditions := header(req, "if-none-match")
	if conditions != (1 if commits && s.rows[0].cfg.only else 0) || conditions == 1 && condition != "*" { return refuse(s, "condition") }
	switch {
	case req.method == .POST && req.uri == OBJECT + "?uploads=":
		sync.mutex_lock(&s.lock)
		s.creates += 1
		if s.creates > 1 { miss(s, "request") }
		happened(s)
		sync.mutex_unlock(&s.lock)
		return reply(200, "", "<InitiateMultipartUploadResult><Bucket>example-bucket</Bucket><Key>object</Key><UploadId>id</UploadId></InitiateMultipartUploadResult>", allocator)
	case req.method == .PUT:
		for p in 0 ..< s.rows[0].cfg.parts {
			@(static, rodata) URIS := [MAX_PARTS]string{OBJECT + "?partNumber=1&uploadId=id", OBJECT + "?partNumber=2&uploadId=id", OBJECT + "?partNumber=3&uploadId=id"}
			if req.uri == URIS[p] { return put(s, req, p, sent, allocator) }
		}
	case commits:
		return commit(s, string(sent), conditions == 1, allocator)
	case req.method == .DELETE && req.uri == OBJECT + "?uploadId=id":
		return clean(s, allocator)
	}
	return refuse(s, "request")
}

refuse :: proc(s: ^Server, field: string) -> (http.Response, http.Failure) {
	sync.mutex_lock(&s.lock)
	defer sync.mutex_unlock(&s.lock)
	miss(s, field)
	return stop()
}

// piece_of finds the piece of the caller's memory that was sent. A copy is not one.
piece_of :: proc(s: ^Server, sent: []u8) -> int {
	for p in 0 ..< s.rows[0].cfg.parts {
		from := p * UNIT
		if raw_data(sent) == raw_data(s.data[from:]) && len(sent) == min(UNIT, len(s.data) - from) { return p }
	}
	return NOTHING
}

put :: proc(s: ^Server, req: http.Request, p: int, sent: []u8, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	@(static, rodata) TAGS := [MAX_PARTS]string{"\"one\"", "\"two\"", "\"three\""}
	switch await(s, req, p, piece_of(s, sent)) {
	case "ok":
		return reply(200, TAGS[p], "", allocator)
	case "busy":
		return reply(503, "", document("SlowDown"), allocator)
	case "lost":
		return {}, {err = .Socket_Io, phase = .Head}
	case "denied":
		return reply(403, "", document("AccessDenied"), allocator)
	case "untagged":
		return reply(200, "", "", allocator)
	}
	return stop()
}

// await registers the request of part p and blocks until the trace answers it. "" after a mismatch
// or at the end of the trace.
await :: proc(s: ^Server, req: http.Request, p, piece: int) -> string {
	sync.mutex_lock(&s.lock)
	defer sync.mutex_unlock(&s.lock)
	s.tries[p] += 1
	if piece == NOTHING { miss(s, "piece") }
	if s.tries[p] > s.rows[s.at].tries[p] { miss(s, "tries") }
	if p in s.waiting || p not_in s.rows[s.at].held { miss(s, "held") }
	s.waiting += {p}
	happened(s)
	for s.field == "" {
		row := s.rows[s.at]
		// After a failed part nothing more may happen before the client has recorded it.
		known := !row.stopped || row.cancelled || s.recorded
		if s.ending || known && last_row(s) && settled(s) {
			s.ending = true
			s.waiting -= {p}
			sync.cond_broadcast(&s.cond)
			// After a cancel the client may not have recorded it yet. A good answer changes nothing.
			return "ok" if row.cancelled else ""
		}
		if known && !last_row(s) && settled(s) {
			next := s.rows[s.at + 1]
			turn := next.event_part == p
			if s.mutation == .Other_Part && card(s.waiting) > 1 { turn = !turn }
			if turn && (next.act == "answer" || next.act == "late") {
				kind := next.kind
				if s.mutation == .Extra_Busy && kind == "ok" && s.tries[p] == 1 { kind = "busy" }
				s.waiting -= {p}
				if kind == "ok" || kind == "lost" || kind == "untagged" {
					s.stored[p] = piece if s.mutation != .Other_Piece else (piece + 1) % row.cfg.parts
				}
				if kind == "ok" { s.acked += {p} }
				if next.stopped && !row.stopped { s.failing = raw_data(req.uri) }
				s.at += 1
				happened(s)
				return kind
			}
		}
		left := s.limit - time.tick_since(s.since)
		if left <= 0 {
			miss(s, late_field(s))
			break
		}
		sync.cond_wait_with_timeout(&s.cond, &s.lock, left)
	}
	return ""
}

// lists_tags says whether the completion names every part once, ascending, each with its own tag.
lists_tags :: proc(xml: string, parts: int) -> bool {
	@(static, rodata) ITEMS := [MAX_PARTS][2]string{{"<PartNumber>1</PartNumber>", "one"}, {"<PartNumber>2</PartNumber>", "two"}, {"<PartNumber>3</PartNumber>", "three"}}
	rest := xml
	for p in 0 ..< parts {
		at := strings.index(rest, "<Part>")
		end := strings.index(rest, "</Part>")
		if at < 0 || end < at { return false }
		item := rest[at:end]
		if !strings.contains(item, ITEMS[p][0]) || !strings.contains(item, ITEMS[p][1]) { return false }
		rest = rest[end + len("</Part>"):]
	}
	return !strings.contains(rest, "<Part>")
}

commit :: proc(s: ^Server, xml: string, condition: bool, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	sync.mutex_lock(&s.lock)
	defer sync.mutex_unlock(&s.lock)
	// The client asks for the completion only after it has told everything, so nothing is awaited.
	if !settled(s) {
		miss(s, late_field(s))
		return stop()
	}
	if last_row(s) && s.rows[s.at].phase == "running" && !s.rows[s.at].stopped {
		s.ending = true
		return stop()
	}
	if last_row(s) || s.rows[s.at + 1].act != "commit" || !lists_tags(xml, s.rows[0].cfg.parts) {
		miss(s, "request")
		return stop()
	}
	s.at += 1
	works := s.open && !(condition && s.object != "absent" && s.mutation != .Condition_Dropped)
	if works { s.object, s.made, s.open = "ours", s.stored, false }
	compare(s)
	happened(s)
	switch {
	case s.field != "":
		return stop()
	case s.rows[s.at].kind == "lost":
		return {}, {err = .Truncated, phase = .Head}
	case !works:
		return reply(412, "", document("PreconditionFailed"), allocator)
	}
	return reply(200, "", "<CompleteMultipartUploadResult><ETag>\"made\"</ETag></CompleteMultipartUploadResult>", allocator)
}

clean :: proc(s: ^Server, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	sync.mutex_lock(&s.lock)
	defer sync.mutex_unlock(&s.lock)
	if s.field != "" { return stop() }
	found := s.open
	s.open = false
	if s.ending || last_row(s) && s.rows[s.at].phase == "abort" {
		s.ending = true
		return reply(204, "", "", allocator) // past the end: not compared
	}
	if last_row(s) || s.rows[s.at + 1].act != "clean" || s.waiting != {} {
		miss(s, "request")
		return stop()
	}
	s.at += 1
	compare(s)
	happened(s)
	if s.field != "" { return stop() }
	if found || s.mutation == .Always_Removed { return reply(204, "", "", allocator) }
	return reply(404, "", document("NoSuchUpload"), allocator)
}

error_name :: proc(e: $T) -> string { return fmt.tprint(e) }
