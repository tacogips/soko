package main

import "core:crypto/legacy/md5"
import "core:encoding/base64"
import "core:fmt"
import "core:mem"
import "core:strings"
import "../../../vendor/odin-http-client/odin/http"

KEYS := [2]string{"a", "b"}

Mutation :: enum {
	None,
	Drops_Entry, // the answer leaves out the entry of b
	Failed_As_Denied, // a temporary error of a key gets a final code
	Lost_As_Dial, // the transport reports a lost reply as a refused connection
	One_Retry_Less, // the client gives up early
	Deletes_All, // the server also deletes what the trace says was not deleted
}

// Server keeps the two objects. It learns the keys from the request; a trace says only what the
// server does to each of them and what happens to the answer.
Server :: struct {
	rows:     []Row, // borrowed from the replay
	at:       int, // state of the last exchange
	mutation: Mutation,
	present:  Two,
	did:      Two,
	requests: int,
	ending:   bool, // the trace ended while the call was running
	field:    string, // first mismatch
}

header :: proc(req: http.Request, name: string) -> (value: string, count: int) {
	for h in req.headers {
		if strings.equal_fold(h.name, name) {
			value = h.value
			count += 1
		}
	}
	return
}

// asked reads the keys from the body in its own way, and says whether the request is a right one.
asked :: proc(req: http.Request) -> (found: Two, ok: bool) {
	if req.method != .POST || req.uri != "http://127.0.0.1:9/example-bucket?delete=" { return {}, false }
	body, _ := req.source.([]u8)
	digest: [md5.DIGEST_SIZE]u8
	h: md5.Context
	md5.init(&h)
	md5.update(&h, body)
	md5.final(&h, digest[:])
	want, _ := base64.encode(digest[:], allocator = context.temp_allocator)
	if sum, n := header(req, "content-md5"); n != 1 || sum != want { return {}, false }

	rest := string(body)
	if !strings.has_prefix(rest, "<Delete>") || !strings.has_suffix(rest, "<Quiet>false</Quiet></Delete>") { return {}, false }
	total := strings.count(rest, "<Object>")
	for key, i in KEYS {
		found[i] = strings.count(rest, strings.concatenate({"<Object><Key>", key, "</Key></Object>"}, context.temp_allocator)) == 1
	}
	return found, total == 2 && found == {true, true}
}

entry :: proc(b: ^strings.Builder, key, say: string, mutation: Mutation) {
	if say == "deleted" || say == "both" { fmt.sbprintf(b, "<Deleted><Key>%s</Key></Deleted>", key) }
	code := ""
	switch say {
	case "denied", "both":
		code = "AccessDenied"
	case "failed":
		code = "AccessDenied" if mutation == .Failed_As_Denied else "InternalError"
	}
	if code != "" { fmt.sbprintf(b, "<Error><Key>%s</Key><Code>%s</Code><Message>no</Message></Error>", key, code) }
}

// result is the list of the server, in the order b, a, and then a key that nobody asked for.
result :: proc(row: Row, mutation: Mutation) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "<DeleteResult>")
	if mutation != .Drops_Entry { entry(&b, KEYS[1], row.say[1], mutation) }
	entry(&b, KEYS[0], row.say[0], mutation)
	if row.stranger { entry(&b, "other", "deleted", mutation) }
	strings.write_string(&b, "</DeleteResult>")
	return strings.to_string(b)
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

	status := 200
	text := ""
	failure: http.Failure
	switch row.how {
	case "dial":
		status = 0
		failure = {err = .Connect, phase = .Dial}
	case "lost":
		status = 0
		failure = {err = .Truncated, phase = .Dial if s.mutation == .Lost_As_Dial else .Head}
	case "cut":
		failure = {err = .Truncated, phase = .Body, status = 200}
	case "busy":
		status = 503
	case "deny":
		status = 403
	case "late":
		text = "<Error><Code>InternalError</Code></Error>"
	case "inside":
		text = "<Error><Code>AccessDenied</Code></Error>"
	case "garbled":
		text = "<Other/>"
	case "answer":
		text = result(row, s.mutation)
	}
	found, right := asked(req)
	if !right && row.how != "dial" { status = 400 }
	if right && row.how != "dial" {
		for i in 0 ..< 2 {
			works := row.does[i] || row.say[i] == "deleted" || s.mutation == .Deletes_All
			if found[i] && works { s.present[i], s.did[i] = false, true }
		}
	}
	switch {
	case s.present != row.store:
		s.field = "objects"
	case s.did != row.did:
		s.field = "did"
	case status != row.status:
		s.field = "status"
	case s.requests != row.attempts:
		s.field = "attempts"
	}
	if s.field != "" { return stop() }
	if failure.err != .None { return {}, failure }
	return answer(status, text, allocator)
}
