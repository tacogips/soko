package main

import "core:fmt"
import "core:mem"
import "core:strings"
import s3 ".."
import "../../../vendor/odin-http-client/odin/http"

OBJECT :: "http://127.0.0.1:9/example-bucket/object"
SIZE :: 4 // of a piece
PIECES := [2][3]string{{"1abc", "1def", "1ghi"}, {"2abc", "2def", "2ghi"}}
TAGS := [2]string{"v1", "v2"}
MAX_BYTES :: 3 * SIZE
LARGE :: 5 * SIZE // length of the object that is above MAX_BYTES

Mutation :: enum {
	None,
	Piece_Lost, // the second piece never reaches the client
	Other_Version, // the pieces come from the other version than the head
	Never_Stops, // the caller goes on where the trace says that it stops
	No_Length, // the head states no length
	No_Max, // the call is made without max_bytes
	Half_Sleep, // the sleep hook records half the time
}

// Server is everything around the client: clock, sleep, network and the caller's hooks. It takes from
// the trace what the network and the caller do. What it compares with the trace comes from the client.
Server :: struct {
	rows:     []Row, // borrowed from the replay
	at:       int, // state of the last action
	mutation: Mutation,
	sends:    int,
	slept:    u64, // since the last exchange
	version:  int, // that the last accepted head named
	told:     [MAX_TOLD + 1]int, // versions, in the order of the calls of open
	n_told:   int,
	tell_try: int,
	body:     [32]u8, // what chunk got
	n:        int,
	ending:   bool, // the trace ended while the call was running
	field:    string, // first mismatch
}

miss :: proc(s: ^Server, field: string) {
	if s.field == "" { s.field = field }
}

// next_row takes the next action of the trace, or is nil at its end.
next_row :: proc(s: ^Server) -> ^Row {
	if s.at + 1 >= len(s.rows) || s.rows[s.at + 1].act == "rest" { return nil }
	s.at += 1
	return &s.rows[s.at]
}

// compare_caller compares what the caller was told and given so far.
compare_caller :: proc(s: ^Server) {
	row := s.rows[s.at]
	if s.n_told != row.n_told || s.tell_try != row.tell_try { miss(s, "told") }
	for v, i in row.told[:row.n_told] { if s.told[i] != v { miss(s, "told") } }
	if s.n != row.n_heard * SIZE { miss(s, "heard") }
	for p, i in row.heard[:row.n_heard] {
		if s.n >= (i + 1) * SIZE && string(s.body[i * SIZE:][:SIZE]) != PIECES[p.v - 1][p.i] { miss(s, "heard") }
	}
}

// head_right compares the head with what the server sent for the kind of the trace.
head_right :: proc(s: ^Server, head: ^s3.Stream_Head) -> bool {
	first, length, total := u64(0), Maybe(u64)(u64(3 * SIZE)), Maybe(u64)(u64(3 * SIZE))
	switch s.rows[0].cfg.kind {
	case "range":
		first, length = SIZE, u64(2 * SIZE)
	case "unsized":
		length, total = nil, nil
	case "empty":
		length, total = u64(0), u64(0)
	}
	if s.mutation == .No_Length && s.rows[0].cfg.kind != "range" { length, total = nil, nil }
	status := 206 if s.rows[0].cfg.kind == "range" else 200
	return head.first == first && head.length == length && head.total == total && head.meta.status == status &&
		head.meta.has_etag && !head.meta.etag_weak
}

open :: proc(user: rawptr, head: ^s3.Stream_Head) -> s3.Stream_Action {
	s := (^Server)(user) // lifetime: owned by replay_rows for the whole call
	v := 0
	for tag, i in TAGS { if head.meta.etag == tag { v = i + 1 } }
	if v == 0 || !head_right(s, head) { miss(s, "head") }
	if s.n_told < len(s.told) {
		s.told[s.n_told] = v
		s.n_told += 1
	}
	s.tell_try = s.sends
	return .Stop if s.rows[s.at].say == "refuse" && s.mutation != .Never_Stops else .Continue
}

chunk :: proc(user: rawptr, data: []u8) -> s3.Stream_Action {
	s := (^Server)(user) // lifetime: owned by replay_rows for the whole call
	if len(data) == 0 || copy(s.body[s.n:], data) != len(data) { miss(s, "heard") }
	s.n = min(s.n + len(data), len(s.body))
	return .Stop if s.rows[s.at].say == "stop" && s.mutation != .Never_Stops else .Continue
}

clock :: proc(_: rawptr) -> (i64, bool) { return 1767225600, true }

sleep :: proc(user: rawptr, ms: u64) {
	s := (^Server)(user) // lifetime: owned by replay_rows for the whole call
	s.slept += ms / 2 if s.mutation == .Half_Sleep else ms
}

// stop ends the call with a failure that the client never repeats.
stop :: proc() -> (http.Response, http.Failure) {
	return {}, {err = .Tls_Validation, phase = .Handshake}
}

check_request :: proc(s: ^Server, req: http.Request) {
	if req.method != .GET || req.uri != OBJECT { miss(s, "request") }
	if body, is_bytes := req.source.([]u8); req.source != nil && (!is_bytes || len(body) != 0) { miss(s, "request") }
	range, conditions := "", 0
	for h in req.headers {
		if strings.equal_fold(h.name, "range") { range = h.value }
		if strings.has_prefix(h.name, "if-") { conditions += 1 }
	}
	want := fmt.tprintf("bytes=%d-", SIZE) if s.rows[0].cfg.kind == "range" else ""
	if range != want || conditions != 0 { miss(s, "request") }
}

// answer_head builds the head of an answer. Its strings are constants or temporary memory.
answer_head :: proc(s: ^Server, row: Row, allocator: mem.Allocator) -> (head: http.Head, ok: bool) {
	fields: [3]http.Field
	n := 0
	size := LARGE if row.how == "large" else pieces_of("whole") * SIZE
	range := row.cfg.kind == "range"
	switch row.how {
	case "busy":
		head.status = 503
	case "gone":
		head.status = 404
	case "changed":
		head.status = 412
	case "same":
		head.status = 304
	case "other", "large", "":
		if row.how == "other" { range = !range }
		head.status = 206 if range else 200
		fields[0] = {"ETag", "\"v2\"" if row.version == 2 else "\"v1\""}
		n = 1
		if range {
			fields[1] = {"Content-Range", fmt.tprintf("bytes %d-%d/%d", SIZE, size - 1, size)}
			fields[2] = {"Content-Length", fmt.tprint(size - SIZE)}
			n = 3
		} else if row.cfg.kind != "unsized" && s.mutation != .No_Length {
			fields[1] = {"Content-Length", "0" if row.cfg.kind == "empty" else fmt.tprint(size)}
			n = 2
		}
	}
	owned, err := make([]http.Field, n, allocator)
	if err != nil { return {}, false }
	copy(owned, fields[:n])
	head.fields = owned
	return head, true
}

transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	s := (^Server)(user) // lifetime: owned by replay_rows, which makes the only call
	now := s.rows[s.at]
	if s.ending || now.phase != "idle" || s.sends != now.tries { miss(s, "tries") }
	if s.slept != u64(now.wait) { miss(s, "wait") }
	compare_caller(s)
	check_request(s, req)
	s.sends += 1
	s.slept = 0
	if s.field != "" { return stop() }
	next := next_row(s)
	if next == nil {
		s.ending = true
		return stop()
	}
	row := next^
	switch row.how {
	case "dial":
		return {}, {err = .Connect, phase = .Dial}
	case "trust":
		return stop()
	}

	head, made := answer_head(s, row, allocator)
	if !made { return {}, {err = .Allocation, phase = .Head} }
	done := false
	defer if !done { http.head_destroy(&head, allocator) }
	status := head.status
	decision := req.decide(req.user, &head)
	#partial switch decision.action {
	case .Reject:
		if row.how != "other" && row.how != "large" { miss(s, "decision") }
		return {}, {err = .Head_Rejected, phase = .Head, status = status}
	case .Memory: // an error document; the caller must not see it
		if row.act != "refuse" || row.how == "other" || row.how == "large" { miss(s, "decision") }
		done = true
		return error_document(head, allocator)
	case .Stream:
		if row.act != "accept" { miss(s, "decision") }
	case:
		miss(s, "decision")
	}
	if s.field != "" { return stop() }

	// The transport itself keeps to the length and the cap of the client.
	cap := min(decision.limit, req.limits.max_response)
	want, stated := decision.expected.?
	kind := row.cfg.kind
	if stated != (kind != "unsized" && s.mutation != .No_Length) || stated && want != u64(pieces_of(kind) * SIZE) || cap < want { miss(s, "decision") }
	s.version = row.version
	count: u64
	for {
		at := next_row(s)
		if at == nil { // the trace ended in a body
			s.ending = true
			return {}, {err = .Invalid_Framing, phase = .Body, status = status, committed = count}
		}
		switch at.act {
		case "piece":
			e := send_piece(s, req.user, decision.stream, at.sent)
			count += SIZE
			if e != .None || s.field != "" { return {}, {err = .Cancelled, phase = .Body, status = status, committed = count} }
		case "break":
			e := http.Error.Invalid_Framing
			if at.how == "cut" { e = .Timeout if count == u64(pieces_of(kind) * SIZE) else .Truncated }
			return {}, {err = e, phase = .Body, status = status, committed = count}
		case "end":
			done = true
			return {head = head, count = count, allocator = allocator}, {}
		}
	}
}

// send_piece gives the client the piece with this number, counted from one, and compares at once.
send_piece :: proc(s: ^Server, user: rawptr, call: http.Stream_Proc, number: int) -> http.Error {
	v := 3 - s.version if s.mutation == .Other_Version else s.version
	text := PIECES[v - 1][number - 1 + (1 if s.rows[0].cfg.kind == "range" else 0)]
	// A copy that is wiped afterwards: the client may not keep the slice.
	data: [SIZE]u8
	copy(data[:], text)
	says := http.Stream_Action.Continue
	if s.mutation != .Piece_Lost || number != 2 { says = call(user, data[:]) }
	data = {}
	compare_caller(s)
	if (says != .Continue) != (s.rows[s.at].say != "go") { miss(s, "say") }
	return .None if says == .Continue else .Cancelled
}

// error_document takes the head.
error_document :: proc(head: http.Head, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	text := "<Error><Code>Fixture</Code></Error>"
	body, err := make([]u8, len(text), allocator)
	if err != nil {
		owned := head
		http.head_destroy(&owned, allocator)
		return {}, {err = .Allocation, phase = .Body, status = head.status}
	}
	copy(body, text)
	return {head = head, body = body, count = u64(len(text)), allocator = allocator}, {}
}
