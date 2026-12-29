package main

import "core:mem"
import "core:strings"
import "../../../vendor/odin-http-client/odin/http"

OUR_BYTES :: "written by this call"
OLD_BYTES :: "here before the call"
THEIR_BYTES :: "written by another client"

// The answers to a copy. S3 sends them all with status 200.
COPIED :: "<CopyObjectResult><LastModified>2026-01-01T00:00:00.000Z</LastModified><ETag>&quot;ours&quot;</ETag></CopyObjectResult>"
FAILED_LATE :: "<Error><Code>InternalError</Code></Error>"
FAILED_INSIDE :: "<Error><Code>AccessDenied</Code></Error>"
GARBLED :: "<Other/>"

// The refusals of a bucket call.
TAKEN :: "<Error><Code>BucketAlreadyOwnedByYou</Code></Error>"
FILLED :: "<Error><Code>BucketNotEmpty</Code></Error>"
MISSING :: "<Error><Code>NoSuchBucket</Code></Error>"

Mutation :: enum {
	None,
	Lost_As_Dial, // the transport reports a lost reply as a refused connection
	Cut_Without_Status, // the transport forgets the status of a cut answer
	One_Retry_Less, // the client gives up early
	Condition_Dropped, // the condition header never reaches the server
	Busy_Does_Work, // the server does what the trace says was not done
	Late_Without_Document, // a copy that failed late is answered with an empty 200
	Inside_Is_Temporary, // the error inside the 200 has a temporary code
	Conflict_As_Done, // a bucket that is there already is answered with an empty 200
	Filled_Is_Removed, // a bucket is removed although another client put an object into it
}

// Server keeps its own object and decides from the request alone. A trace says only what
// happens to the exchange (`how`, `does`) and what the rival does before it.
Server :: struct {
	copying:  bool, // the call is a copy
	bucket:   bool, // the call makes or removes a bucket, and `present` is about the bucket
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
	if s.bucket {
		sent, _ := req.source.([]u8)
		if req.uri != "http://127.0.0.1:9/example-bucket" || len(sent) != 0 { return 400 }
		#partial switch req.method {
		case .PUT:
			return 409 if s.present else 200
		case .DELETE:
			if !s.present { return 404 }
			return 409 if s.object == THEIR_BYTES && s.mutation != .Filled_Is_Removed else 204
		}
		return 400
	}
	if req.uri != "http://127.0.0.1:9/example-bucket/object" { return 400 }
	if req.method == .DELETE { return 204 if s.present else 404 }
	if req.method != .PUT { return 400 }
	if s.copying {
		sent, _ := req.source.([]u8)
		if header(req, "x-amz-copy-source") != "/source-bucket/a%20source%3Fversion" || len(sent) != 0 { return 400 }
		return 200
	}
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
	if s.copying || s.bucket {
		s.present, s.object = true, OUR_BYTES // the server has the source
		return
	}
	sent, _ := req.source.([]u8)
	n := copy(s.body[:], sent)
	s.object = string(s.body[:n]) if n == len(sent) else "too long"
	s.present = true
}

answer :: proc(status: int, text: string, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	head := http.Head{status = status}
	raw, err := make([]u8, 1, allocator)
	if err != nil { return {}, {err = .Allocation, phase = .Head} }
	head.raw = raw
	if text == "" { return {head = head, allocator = allocator}, {} }
	body, be := make([]u8, len(text), allocator)
	if be != nil {
		delete(raw, allocator)
		return {}, {err = .Allocation, phase = .Body}
	}
	copy(body, text)
	return {head = head, body = body, count = u64(len(body)), allocator = allocator}, {}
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
	text := ""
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
	case "late", "garbled", "inside":
		status = decide(s, req)
		if status < 300 && row.does { perform(s, req) }
		switch row.how {
		case "late":
			text = "" if s.mutation == .Late_Without_Document else FAILED_LATE
		case "garbled":
			text = GARBLED
		case "inside":
			text = FAILED_LATE if s.mutation == .Inside_Is_Temporary else FAILED_INSIDE
		}
	case "cut", "answer":
		status = decide(s, req)
		// A cut answer to a copy says nothing; only the trace knows whether it was made.
		works := row.how == "answer" || !s.copying || row.does
		if status < 300 && works { perform(s, req) }
		if status == 200 && s.copying { text = COPIED }
		switch {
		case s.bucket && status == 404:
			text = MISSING
		case s.bucket && status == 409 && req.method == .DELETE:
			text = FILLED
		case s.bucket && status == 409:
			text = TAKEN
			if s.mutation == .Conflict_As_Done { status, text = 200, "" }
		}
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
	return answer(status, text, allocator)
}
