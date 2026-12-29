package main

import "core:fmt"
import "core:mem"
import "core:strings"
import "../../../vendor/odin-http-client/odin/http"

OBJECT :: "http://127.0.0.1:9/example-bucket/object"
UNIT :: 7 // bytes
TAGS := [2]string{"\"v1\"", "\"v2\""}

Mutation :: enum {
	None,
	New_As_Old, // the server gives the other version under the old tag
	Shifted, // the bytes of an answer are moved by one
	Never_Busy, // it answers where the trace says busy
	Wide_Limits, // the reader joins more
	Never_Replaced, // the object stays as it was
	Batch_Only, // the runner calls read_ranges where the trace reads one range
}

// Server is everything around the reader: clock, sleep and network. It takes from the trace what the
// world does. What it compares with the trace comes from the client.
Server :: struct {
	rows:     []Row, // borrowed from the replay
	at:       int, // state of the last action
	mutation: Mutation,
	version:  int, // of the object, 1 or 2
	heads:    int,
	sent:     int, // GETs of the call
	slept:    u64, // since the last exchange
	text:     [UNIT]u8,
	ending:   bool, // the trace ended while a call was running
	field:    string, // first mismatch
}

miss :: proc(s: ^Server, field: string) {
	if s.field == "" { s.field = field }
}

// write_unit is the text of one unit. It names the version and the place, and no two bytes in it are the same.
write_unit :: proc(version, i: int, out: []u8) {
	out[0], out[1] = '0' + u8(version), 'a' + u8(i)
	for k in 2 ..< UNIT { out[k] = 'A' + u8(k) }
}

same_units :: proc(data: []u8, want: Units) -> bool {
	if len(data) != want.n * UNIT { return false }
	for u, i in want.of {
		if i >= want.n { break }
		text: [UNIT]u8
		write_unit(u.v, u.i, text[:])
		if string(data[i * UNIT:][:UNIT]) != string(text[:]) { return false }
	}
	return true
}

// next_answer goes to the next answer of the trace, past every replacement of the object.
next_answer :: proc(s: ^Server) -> ^Row {
	for s.at + 1 < len(s.rows) {
		s.at += 1
		if s.rows[s.at].act == "answer" { return &s.rows[s.at] }
		replace(s)
	}
	s.ending = true
	return nil
}

replace :: proc(s: ^Server) {
	if s.mutation != .Never_Replaced { s.version += 1 }
}

clock :: proc(_: rawptr) -> (i64, bool) { return 1767225600, true }

sleep :: proc(user: rawptr, ms: u64) {
	s := (^Server)(user) // lifetime: owned by replay_rows for the whole reader
	s.slept += ms
}

// stop ends the call with a failure that the client never repeats.
stop :: proc() -> (http.Response, http.Failure) {
	return {}, {err = .Tls_Validation, phase = .Handshake}
}

field_of :: proc(req: http.Request, name: string) -> string {
	for h in req.headers { if strings.equal_fold(h.name, name) { return h.value } }
	return ""
}

// plain sends an answer whose body the reader does not want. Its fields live as long as the server.
plain :: proc(req: http.Request, status: int, fields: []http.Field, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	owned, err := make([]http.Field, len(fields), allocator)
	if err != nil { return {}, {err = .Allocation, phase = .Head} }
	copy(owned, fields)
	head := http.Head{status = status, fields = owned}
	if req.decide(req.user, &head).action != .Memory {
		http.head_destroy(&head, allocator)
		return {}, {err = .Head_Rejected, phase = .Head, status = status}
	}
	return {head = head, allocator = allocator}, {}
}

answer_head :: proc(s: ^Server, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	s.heads += 1
	row := s.rows[s.at]
	if row.act != "open" || s.heads != 1 { miss(s, "head") }
	switch row.kind {
	case "weak":
		return plain(req, 200, {{"Content-Length", "70"}, {"ETag", "W/\"v1\""}}, allocator)
	case "unsized":
		return plain(req, 200, {{"ETag", TAGS[0]}}, allocator)
	case "gone":
		return plain(req, 404, nil, allocator)
	}
	#assert(SIZE * UNIT == 70)
	return plain(req, 200, {{"Content-Length", "70"}, {"ETag", TAGS[s.version - 1]}}, allocator)
}

// check_request compares a GET with the state that waits for it, and returns the span it is for.
check_request :: proc(s: ^Server, req: http.Request) -> Span {
	now := s.rows[s.at]
	s.sent += 1
	if now.phase != "running" || now.sent != s.sent {
		miss(s, "sent")
		return {}
	}
	if s.slept != (50 if now.tries > 1 else 0) { miss(s, "wait") }
	s.slept = 0
	if req.method != .GET || req.uri != OBJECT || now.n_got >= ASKS[now.ask].m { miss(s, "request") }
	if field_of(req, "if-match") != TAGS[now.pinned - 1] { miss(s, "tag") }
	if s.field != "" { return {} }
	w := ASKS[now.ask].spans[now.n_got]
	if field_of(req, "range") != fmt.tprintf("bytes=%d-%d", w.at * UNIT, (w.at + w.len) * UNIT - 1) { miss(s, "range") }
	return w
}

transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	s := (^Server)(user) // lifetime: owned by replay_rows for the whole reader
	if req.method == .HEAD { return answer_head(s, req, allocator) }
	w := check_request(s, req)
	if s.field != "" { return stop() }
	row := next_answer(s)
	if row == nil { return stop() }
	pinned := row.pinned
	kind := row.kind
	if kind == "busy" && s.mutation != .Never_Busy { return plain(req, 503, nil, allocator) }
	// A lost connection is no answer. The object of the reader breaks off after one unit; a server that
	// has another one by now would refuse the request, so there the connection goes before the head.
	if kind == "cut" && s.version != pinned { return {}, {err = .Truncated, phase = .Head} }
	tag, content := s.version, s.version
	if s.mutation == .New_As_Old { tag, content = pinned, 2 }
	if kind == "serve" && tag != pinned { return plain(req, 412, nil, allocator) }

	fields := [?]http.Field{
		{"Content-Range", fmt.tprintf("bytes %d-%d/%d", w.at * UNIT, (w.at + w.len) * UNIT - 1, SIZE * UNIT)},
		{"Content-Length", fmt.tprint(w.len * UNIT)},
		{"ETag", TAGS[tag - 1]},
	}
	head := http.Head{status = 206, fields = fields[:]}
	decision := req.decide(req.user, &head)
	if decision.action != .Stream {
		if tag == pinned { miss(s, "decision") }
		return {}, {err = .Head_Rejected, phase = .Head, status = 206}
	}
	length := u64(w.len * UNIT)
	if decision.expected != Maybe(u64)(length) || min(decision.limit, req.limits.max_response) != length { miss(s, "decision") }
	for i in 0 ..< w.len {
		write_unit(content, w.at + i, s.text[:])
		if s.mutation == .Shifted {
			first := s.text[0]
			copy(s.text[:], s.text[1:])
			s.text[UNIT - 1] = first
		}
		says := decision.stream(req.user, s.text[:])
		s.text = {} // the reader may not keep the slice
		if says != .Continue { return {}, {err = .Cancelled, phase = .Body, status = 206, committed = u64(i * UNIT)} }
		if kind == "cut" { return {}, {err = .Truncated, phase = .Body, status = 206, committed = UNIT} }
	}
	return {head = {status = 206}, count = length, allocator = allocator}, {}
}
