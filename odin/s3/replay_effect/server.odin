package main

import "core:mem"
import "core:strings"
import "../../../vendor/odin-http-client/odin/http"

OUR_BYTES :: "written by this call"
OLD_BYTES :: "here before the call"
THEIR_BYTES :: "written by another client"

Mutation :: enum {
	None,
	Lost_As_Dial, // the transport reports a lost reply as a refused connection
	Cut_Without_Status, // the transport forgets the status of a cut answer
	One_Retry_Less, // the client gives up early
	Condition_Dropped, // the condition header never reaches the server
	Busy_Does_Work, // the server does what the trace says was not done
}

// Server keeps its own object and decides from the request alone. A trace says only what
// happens to the exchange (`how`, `does`) and what the rival does before it.
Server :: struct {
	rows:     []Row, // borrowed from the replay
	at:       int, // state of the last exchange
	mutation: Mutation,
	present:  bool,
	object:   string, // one of the constants above, or `body`
	body:     [64]u8,
	applied:  bool,
	requests: int,
	ending:   bool, // the trace ended while the call was running
	field:    string, // first mismatch
}

object_name :: proc(s: ^Server) -> string {
	if !s.present { return "absent" }
	switch s.object {
	case OLD_BYTES:
		return "old"
	case OUR_BYTES:
		return "ours"
	case THEIR_BYTES:
		return "theirs"
	}
	return "damaged"
}

header :: proc(req: http.Request, name: string) -> string {
	for h in req.headers {
		if strings.equal_fold(h.name, name) { return h.value }
	}
	return ""
}

// decide gives the status that the request deserves against the present object.
decide :: proc(s: ^Server, req: http.Request) -> int {
	if req.uri != "http://127.0.0.1:9/example-bucket/object" { return 400 }
	if req.method == .DELETE { return 204 if s.present else 404 }
	if req.method != .PUT { return 400 }
	if s.mutation != .Condition_Dropped {
		if header(req, "if-none-match") == "*" && s.present { return 412 }
		if want := header(req, "if-match"); want != "" {
			tag := strings.concatenate({"\"", object_name(s), "\""}, context.temp_allocator)
			if !s.present || want != tag { return 412 }
		}
	}
	return 200
}

perform :: proc(s: ^Server, req: http.Request) {
	s.applied = true
	if req.method == .DELETE {
		s.present = false
		return
	}
	sent, _ := req.source.([]u8)
	n := copy(s.body[:], sent)
	s.object = string(s.body[:n]) if n == len(sent) else "too long"
	s.present = true
}

answer :: proc(status: int, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	head := http.Head{status = status}
	raw, err := make([]u8, 1, allocator)
	if err != nil { return {}, {err = .Allocation, phase = .Head} }
	head.raw = raw
	return {head = head, allocator = allocator}, {}
}

// stop ends the call with a failure that the client neither repeats nor counts.
stop :: proc() -> (http.Response, http.Failure) {
	return {}, {err = .Tls_Validation, phase = .Handshake}
}

transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	s := (^Server)(user) // lifetime: owned by replay_rows, which makes the only call
	s.requests += 1
	if s.field != "" { return stop() }
	if s.at + 1 >= len(s.rows) || s.rows[s.at + 1].act != "exchange" {
		if s.rows[s.at].phase == "done" || s.ending { s.field = "attempts" }
		s.ending = true
		return stop()
	}
	s.at += 1
	row := s.rows[s.at]

	switch row.rival {
	case "write":
		s.present, s.object = true, THEIR_BYTES
	case "remove":
		s.present = false
	}
	status := 0
	failure: http.Failure
	switch row.how {
	case "dial":
		failure = {err = .Connect, phase = .Dial}
	case "lost", "busy":
		works := row.does || (row.how == "busy" && s.mutation == .Busy_Does_Work)
		if works && decide(s, req) < 300 { perform(s, req) }
		if row.how == "busy" {
			status = 503
		} else {
			failure = {err = .Truncated, phase = .Dial if s.mutation == .Lost_As_Dial else .Head}
		}
	case "deny":
		status = 403
	case "cut", "answer":
		status = decide(s, req)
		if status < 300 { perform(s, req) }
		if row.how == "cut" {
			failure = {err = .Truncated, phase = .Body, status = 0 if s.mutation == .Cut_Without_Status else status}
		}
	}
	switch {
	case object_name(s) != row.store:
		s.field = "object"
	case s.applied != row.applied:
		s.field = "applied"
	case status != row.status:
		s.field = "status"
	case s.requests != row.attempts:
		s.field = "attempts"
	}
	if s.field != "" { return stop() }
	if failure.err != .None { return {}, failure }
	return answer(status, allocator)
}
