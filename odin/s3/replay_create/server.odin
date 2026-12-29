package main

import "core:mem"
import "core:strings"
import "../../../vendor/odin-http-client/odin/http"

OURS :: "abc"
THEIRS :: "somebody else's"
OBJECT :: "http://127.0.0.1:9/example-bucket/object"

Mutation :: enum {
	None,
	Condition_Dropped, // the condition never reaches the server
	Not_Create_Only, // the call is made without create_only
	Busy_Without_Document, // the 503 comes without its error document
	Busy_Does_Work, // the server does what the trace says was not done
	Always_Removed, // the DELETE is answered 204 although nothing is open
}

// Server keeps the object and the open upload, and decides from the request alone. A trace says
// only what happens to an answer (`how`, `does`) and what the rival does before the request.
Server :: struct {
	rows:                []Row, // borrowed from the replay
	at:                  int, // state of the last action
	mutation:            Mutation,
	object:              string, // "" when there is none; else OURS, THEIRS or `body`
	body:                [16]u8,
	part:                [16]u8,
	part_n:              int,
	created, parts_sent: int,
	open:                bool,
	applied, replaced:   bool,
	commits:             int,
	status:              int, // of the last answer to a committing request, 0: none arrived
	slept:               bool, // since the last request
	ending:              bool, // the trace ended while the call was running
	field:               string, // first mismatch
	heard:               int, // calls of the progress hook
	wrong_count:         bool, // one of them did not say 3 of 3
}

object_name :: proc(s: ^Server) -> string {
	switch s.object {
	case "":
		return "absent"
	case OURS:
		return "ours"
	case THEIRS:
		return "theirs"
	}
	return "damaged"
}

header :: proc(req: http.Request, name: string) -> (value: string, count: int) {
	for h in req.headers {
		if !strings.equal_fold(h.name, name) { continue }
		value = h.value
		count += 1
	}
	return value, count
}

document :: proc($code: string) -> string {
	return "<Error><Code>" + code + "</Code></Error>"
}

answer :: proc(status: int, body: string, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	fields, fe := make([]http.Field, 1, allocator)
	if fe != nil { return {}, {err = .Allocation, phase = .Head} }
	fields[0] = {"ETag", "\"tag\""}
	r := http.Response{head = {status = status, fields = fields}, count = u64(len(body)), allocator = allocator}
	if body != "" {
		data, de := make([]u8, len(body), allocator)
		if de != nil {
			delete(fields, allocator)
			return {}, {err = .Allocation, phase = .Body}
		}
		copy(data, body)
		r.body = data
	}
	return r, {}
}

// stop ends the call with a failure that the client neither repeats nor counts as sent.
stop :: proc() -> (http.Response, http.Failure) {
	return {}, {err = .Tls_Validation, phase = .Handshake}
}

broken :: proc(s: ^Server, field: string) -> (http.Response, http.Failure) {
	if s.field == "" { s.field = field }
	return stop()
}

// next_row takes the next action of the trace if it is `act`.
next_row :: proc(s: ^Server, act: string) -> bool {
	if s.at + 1 >= len(s.rows) || s.rows[s.at + 1].act != act { return false }
	s.at += 1
	return true
}

compare :: proc(s: ^Server) {
	row := s.rows[s.at]
	switch {
	case s.field != "":
	case object_name(s) != row.store:
		s.field = "object"
	case s.applied != row.applied:
		s.field = "applied"
	case s.replaced != row.replaced:
		s.field = "replaced"
	case s.open != row.open:
		s.field = "open"
	case s.commits != row.attempts:
		s.field = "attempts"
	}
}

transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	s := (^Server)(user) // lifetime: owned by replay_rows, which makes the only call
	s.slept = false
	if s.field != "" { return stop() }
	parts := s.rows[0].cfg.parts
	sent, _ := req.source.([]u8)
	switch {
	case req.method == .PUT && req.uri == OBJECT && !parts:
		return commit(s, req, sent, allocator)
	case req.method == .POST && req.uri == OBJECT + "?uploadId=id" && parts && s.parts_sent == 1:
		if !strings.contains(string(sent), "<PartNumber>1</PartNumber>") { return broken(s, "request") }
		return commit(s, req, s.part[:s.part_n], allocator)
	}

	// The condition belongs to the committing request alone.
	if _, n := header(req, "if-none-match"); n != 0 { return broken(s, "condition") }
	switch {
	case req.method == .POST && req.uri == OBJECT + "?uploads=" && parts && s.created == 0:
		s.created = 1
		s.open = true
		return answer(200, "<InitiateMultipartUploadResult><Bucket>example-bucket</Bucket><Key>object</Key><UploadId>id</UploadId></InitiateMultipartUploadResult>", allocator)
	case req.method == .PUT && req.uri == OBJECT + "?partNumber=1&uploadId=id" && s.created == 1 && s.parts_sent == 0:
		s.parts_sent = 1
		s.part_n = copy(s.part[:], sent)
		if string(sent) != OURS { return broken(s, "request") }
		return answer(200, "", allocator)
	case req.method == .DELETE && req.uri == OBJECT + "?uploadId=id" && s.created == 1:
		return clean(s, allocator)
	}
	return broken(s, "request")
}

commit :: proc(s: ^Server, req: http.Request, bytes: []u8, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	s.commits += 1
	s.status = 0
	if !next_row(s, "commit") {
		// Past the last state the call ends here. A call that should have ended is wrong.
		if s.ending || s.at + 1 < len(s.rows) || s.rows[s.at].phase != "running" { return broken(s, "attempts") }
		s.ending = true
		return stop()
	}
	row := s.rows[s.at]
	switch row.rival {
	case "write":
		s.object = THEIRS
	case "remove":
		s.object = ""
	}
	value, count := header(req, "if-none-match")
	if count > 1 || count == 1 && value != "*" { return broken(s, "condition") }
	taken := count == 1 && s.object != "" && s.mutation != .Condition_Dropped
	gone := row.cfg.parts && !s.open

	status, text := 0, ""
	works := !taken && !gone
	switch row.how {
	case "answer":
		switch {
		case taken:
			status, text = 412, document("PreconditionFailed")
		case gone:
			status, text = 404, document("NoSuchUpload")
		case:
			status = 200
			if row.cfg.parts { text = "<CompleteMultipartUploadResult><ETag>\"made\"</ETag></CompleteMultipartUploadResult>" }
		}
	case "embedded":
		if !taken { return broken(s, "object") }
		status, text = 200, document("PreconditionFailed")
	case "lost":
		works &&= row.does
	case "busy":
		works &&= row.does || s.mutation == .Busy_Does_Work
		status, text = 503, document("SlowDown") if s.mutation != .Busy_Without_Document else ""
	case "deny":
		works, status, text = false, 403, document("AccessDenied")
	case "conflict":
		works, status, text = false, 409, document("ConditionalRequestConflict")
	case "unknown":
		works, status, text = false, 501, document("NotImplemented")
	}
	if works {
		s.applied = true
		s.replaced ||= s.object == THEIRS
		s.open = false
		n := copy(s.body[:], bytes)
		s.object = string(s.body[:n]) if n == len(bytes) else "too long"
	}
	s.status = status
	compare(s)
	if s.field != "" { return stop() }
	if row.how == "lost" { return {}, {err = .Truncated, phase = .Head} }
	return answer(status, text, allocator)
}

clean :: proc(s: ^Server, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	if !next_row(s, "clean") {
		// After the last state the DELETE is not compared, but it belongs to a call that failed.
		if s.at + 1 < len(s.rows) || s.rows[s.at].phase != "abort" && !s.ending { return broken(s, "attempts") }
		return answer(204, "", allocator)
	}
	row := s.rows[s.at]
	found := s.open
	if row.how == "answer" || row.does { s.open = false }
	compare(s)
	if s.field != "" { return stop() }
	if row.how == "lost" { return {}, {err = .Truncated, phase = .Head} }
	if found || s.mutation == .Always_Removed { return answer(204, "", allocator) }
	return answer(404, document("NoSuchUpload"), allocator)
}

clock :: proc(_: rawptr) -> (i64, bool) { return 1767225600, true }

sleep :: proc(user: rawptr, _: u64) {
	(^Server)(user).slept = true // lifetime: as in transport
}

// cancel says yes once the client has slept before a repeat and the trace cancels there.
cancel :: proc(user: rawptr) -> bool {
	s := (^Server)(user) // lifetime: as in transport
	return s.slept && next_row(s, "cancel")
}

progress :: proc(user: rawptr, done: u64, total: Maybe(u64)) {
	s := (^Server)(user) // lifetime: as in transport
	s.heard += 1
	s.wrong_count ||= done != len(OURS) || total != u64(len(OURS))
}
