#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import s3 ".."
import "../../../vendor/odin-http-client/odin/http"
import "../../sigv4"

OBJECT :: "the object"
FOREIGN :: "<Error><Code>Fixture</Code></Error>"
SLOW :: "<Error><Code>SlowDown</Code></Error>"
URL :: "http://127.0.0.1:9/example-bucket"
REGION :: "ap-northeast-1"
CREDENTIALS :: sigv4.Credentials{"EXAMPLE", "fixture-only", "opaque/+=="}
FIRST_SECOND :: i64(1767225600)

// Mutation makes one hook wrong, to show that the comparison notices it.
Mutation :: enum {
	None,
	Final_As_Busy, // a 412 reaches the client as a 503
	Gate_Ignored, // the body goes into the stage whatever the client decided
	Old_Signature, // the signature is compared with the second of the attempt before
	Half_Sleep, // the sleep hook records half the time
	Dirty_Stage, // something writes a byte into each new stage
	All_Rights, // the client gets every capability
	Removal_Works, // the failing removal is not armed
	Wrong_Token, // the server gives another next token
	Unheard, // the signal is never requested
}

// Server stands for everything around the client: clock, sleep, network and file system. It
// takes from the trace only what happens to each exchange. What it compares with the trace
// comes from the client's requests, sleeps and files.
Server :: struct {
	rows:     []Row, // borrowed from the replay
	at:       int, // state after the last exchange
	mutation: Mutation,
	dir:      string, // holds the destination and the stage, nothing else
	fault:    s3.Stage_Fault,
	signal:   s3.Cancel, // lifetime: the client borrows it until its call has returned
	stage_fd: posix.FD, // the newest stage; the client owns it
	second:   i64, // the last clock reading
	slept:    u64, // since the last exchange
	sends:    int,
	pages:    int,
	ending:   bool, // the trace ended while the call was running
	field:    string, // first mismatch
}

miss :: proc(s: ^Server, field: string) {
	if s.field == "" { s.field = field }
}

// next_row is the state after the exchange that the client begins, or nil.
next_row :: proc(s: ^Server) -> ^Row {
	if s.at + 1 >= len(s.rows) || s.rows[s.at + 1].act != "exchange" { return nil }
	return &s.rows[s.at + 1]
}

on_stage :: proc(user: rawptr, stage: ^s3.Stage) {
	s := (^Server)(user) // lifetime: owned by replay_rows for the whole call
	s.stage_fd = posix.FD(stage.fd)
	if s.mutation == .Dirty_Stage {
		b := [1]u8{'x'}
		if posix.write(s.stage_fd, raw_data(b[:]), 1) != 1 { miss(s, "fixture") }
	}
}

// stages counts the files beside the destination. text is the content of the only one.
stages :: proc(s: ^Server) -> (n: int, text: string) {
	infos, err := os.read_directory_by_path(s.dir, -1, context.temp_allocator)
	if err != nil {
		miss(s, "fixture")
		return 0, ""
	}
	for info in infos {
		if info.name == "dest" { continue }
		n += 1
		data, re := os.read_entire_file(info.fullpath, context.temp_allocator)
		if re != nil { miss(s, "fixture") }
		text = string(data)
	}
	return
}

// before checks what the client did since the last exchange.
before :: proc(s: ^Server) {
	row := s.rows[s.at]
	if row.phase == "done" || !row.cfg.allowed || s.ending { miss(s, "sends") }
	if s.slept != u64(row.wait) { miss(s, "wait") }
	n, text := stages(s)
	if n != (1 if row.stage == "owned" else 0) || text != "" { miss(s, "stage") }
	s.slept = 0
}

arm :: proc(s: ^Server, fault: string) {
	s.fault.deny_cleanup = (fault == "unlink" || fault == "both") && s.mutation != .Removal_Works
	s.fault.point = .Rename if fault == "rename" || fault == "both" else .None
	s.fault.remaining = 1
}

// hear requests the signal if the next state of the trace is a cancel.
hear :: proc(s: ^Server) {
	if s.at + 1 >= len(s.rows) || s.rows[s.at + 1].act != "cancel" { return }
	s.at += 1
	arm(s, s.rows[s.at].fault)
	if s.mutation != .Unheard { s3.cancel_request(&s.signal) }
}

sleep :: proc(user: rawptr, ms: u64) {
	s := (^Server)(user) // lifetime: owned by replay_rows for the whole call
	s.slept += ms / 2 if s.mutation == .Half_Sleep else ms
}

// The client reads the clock once per attempt, before the transport.
clock :: proc(user: rawptr) -> (i64, bool) {
	s := (^Server)(user) // lifetime: owned by replay_rows for the whole call
	before(s)
	if s.field != "" { return 0, false }
	s.second += 1
	if row := next_row(s); row != nil && row.how == "clock" {
		s.at += 1
		arm(s, row.fault)
		return 0, false
	}
	return s.second, true
}

header :: proc(req: http.Request, name: string) -> string {
	for h in req.headers { if strings.equal_fold(h.name, name) { return h.value } }
	return ""
}

SIGNED_NAMES := [?]string{"authorization", "x-amz-date", "x-amz-security-token", "x-amz-content-sha256"}

is_signed_name :: proc(name: string) -> bool {
	for s in SIGNED_NAMES { if strings.equal_fold(name, s) { return true } }
	return false
}

// signature_ok signs the plain fields again at the second that the clock gave for this attempt
// and compares every field. An anonymous request must have no field of a signature.
signature_ok :: proc(s: ^Server, req: http.Request) -> bool {
	plain, pe := make([dynamic]sigv4.Header, 0, len(req.headers), context.temp_allocator)
	if pe != nil { return false }
	for h in req.headers {
		if is_signed_name(h.name) { continue }
		if _, ae := append(&plain, sigv4.Header{h.name, h.value}); ae != nil { return false }
	}
	if header(req, "host") != "127.0.0.1:9" { return false }
	if !s.rows[0].cfg.signed { return len(plain) == len(req.headers) }
	body, _ := req.source.([]u8)
	hex := sigv4.digest_hex(sigv4.sha256(body))
	second := s.second - 1 if s.mutation == .Old_Signature else s.second
	want, err := sigv4.sign_request(
		{http.method_name(req.method), req.uri, plain[:]}, CREDENTIALS, REGION,
		sigv4.payload_exact_digest(string(hex[:])), second, context.temp_allocator,
	)
	if err != .None || len(want.headers) != len(req.headers) { return false }
	for h, i in want.headers {
		if h.name != req.headers[i].name || h.value != req.headers[i].value { return false }
	}
	return true
}

check_request :: proc(s: ^Server, req: http.Request) {
	row := s.rows[s.at]
	if body, is_bytes := req.source.([]u8); req.source != nil && (!is_bytes || len(body) != 0) { miss(s, "request") }
	switch row.request {
	case "head", "get":
		if req.method != (.HEAD if row.request == "head" else .GET) || req.uri != URL + "/object" { miss(s, "request") }
		pinned := row.cfg.op == "file" && row.request == "get"
		if header(req, "if-match") != ("\"v1\"" if pinned else "") { miss(s, "request") }
	case "page":
		if req.method != .GET || !strings.has_prefix(req.uri, URL + "?") { miss(s, "request") }
		token := ""
		query := strings.trim_prefix(req.uri, URL + "?")
		for part in strings.split_iterator(&query, "&") {
			if strings.has_prefix(part, "continuation-token=") { token = part[len("continuation-token="):] }
		}
		want := ""
		if row.n_used > 0 { want = fmt.tprintf("t%d", row.used[row.n_used - 1]) }
		if token != want { miss(s, "token") }
	}
	if !signature_ok(s, req) { miss(s, "signature") }
}

// stop ends the call with a failure that the client never repeats.
stop :: proc() -> (http.Response, http.Failure) {
	return {}, {err = .Tls_Validation, phase = .Handshake}
}

page_text :: proc(s: ^Server, row: Row) -> string {
	next := ""
	tok := row.tok
	if tok != 0 && s.mutation == .Wrong_Token { tok = tok % 3 + 1 }
	if tok != 0 { next = fmt.tprintf("<NextContinuationToken>t%d</NextContinuationToken>", tok) }
	return fmt.tprintf(
		`<ListBucketResult><Name>example-bucket</Name><KeyCount>1</KeyCount><MaxKeys>1000</MaxKeys><IsTruncated>%v</IsTruncated>%s<Contents><Key>k%d</Key><LastModified>2026-01-01T00:00:00Z</LastModified><ETag>"v1"</ETag><Size>1</Size></Contents></ListBucketResult>`,
		row.more, next, s.pages,
	)
}

// reply builds the answer. Its strings are constants or temporary memory.
reply :: proc(s: ^Server, row: Row, request: string) -> (status: int, fields: [3]http.Field, n: int, body: string) {
	fields[0] = {"content-type", "application/octet-stream"}
	n = 1
	status, body = row_status(row.how), FOREIGN
	switch row.how {
	case "big":
		body = strings.repeat("x", int(s3.ERROR_BODY_CAP) + 1, context.temp_allocator)
	case "slow":
		body = SLOW
	case "changed", "moved", "same":
		// These statuses are final even when the service names a temporary error.
		body = SLOW
		if row.how == "changed" && s.mutation == .Final_As_Busy { status = 503 }
	case "cut", "ok", "bad":
		if request == "page" {
			if row.how == "ok" { s.pages += 1 }
			return status, fields, n, page_text(s, row)
		}
		fields[1], fields[2] = {"etag", "\"v1\""}, {"content-length", fmt.tprint(len(OBJECT))}
		n, body = 3, OBJECT
		if row.how == "bad" {
			body = FOREIGN
			if row.cfg.op == "file" { fields[1].value = "\"v2\"" } else { fields[2] = {"etag", "\"v2\""} }
		}
	}
	return
}

// row_status is the server's own table; the trace's status is compared with what the client reports.
row_status :: proc(how: string) -> int {
	switch how {
	case "cut", "bad", "ok":
		return 200
	case "busy", "big":
		return 503
	case "slow":
		return 400
	case "gone":
		return 404
	case "changed":
		return 412
	case "moved":
		return 301
	case "same":
		return 304
	}
	return 0
}

// deliver obeys the client's decision as the HTTP client does. cut ends the body half way.
deliver :: proc(s: ^Server, req: http.Request, row: Row, allocator: mem.Allocator) -> (resp: http.Response, f: http.Failure) {
	status, fields, n, text := reply(s, row, s.rows[s.at - 1].request)
	owned, fe := make([]http.Field, n, allocator)
	if fe != nil { return {}, {err = .Allocation, phase = .Head} }
	copy(owned, fields[:n])
	head := http.Head{status = status, fields = owned}
	done := false
	defer if !done { http.head_destroy(&head, allocator) }

	decision := req.decide(req.user, &head)
	body := transmute([]u8)text
	if req.method == .HEAD { body = nil }
	if s.mutation == .Gate_Ignored && len(body) > 0 && s.stage_fd >= 0 {
		decision = {action = .File, limit = u64(len(body)), region = {fd = i32(s.stage_fd), length = u64(len(body))}}
	}
	if decision.action == .Reject { return {}, {err = .Head_Rejected, phase = .Head, status = status} }
	if want, has := decision.expected.?; has && want != u64(len(body)) {
		return {}, {err = .Length_Mismatch, phase = .Head, status = status}
	}
	cut := row.how == "cut"
	if cut { body = body[:len(body) / 2] }
	if u64(len(body)) > decision.limit { return {}, {err = .Limit, phase = .Body, status = status} }
	kept: []u8
	#partial switch decision.action {
	case .File:
		at := posix.off_t(decision.region.offset)
		if posix.pwrite(posix.FD(decision.region.fd), raw_data(body), uint(len(body)), at) != len(body) {
			miss(s, "fixture")
			return {}, {err = .File_Io, phase = .Body, status = status}
		}
	case .Memory:
		if cut || len(body) == 0 { break }
		be: mem.Allocator_Error
		kept, be = make([]u8, len(body), allocator)
		if be != nil { return {}, {err = .Allocation, phase = .Body, status = status} }
		copy(kept, body)
	case:
		miss(s, "decision")
		return stop()
	}
	if cut { return {}, {err = .Truncated, phase = .Body, status = status} }
	done = true
	return {head = head, body = kept, count = u64(len(body)), allocator = allocator}, {}
}

transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (resp: http.Response, f: http.Failure) {
	s := (^Server)(user) // lifetime: owned by replay_rows, which makes the only call
	s.sends += 1
	check_request(s, req)
	if s.field != "" { return stop() }
	next := next_row(s)
	if next == nil {
		s.ending = true
		return stop()
	}
	s.at += 1
	row := next^
	arm(s, row.fault)
	switch row.how {
	case "dial":
		f = {err = .Connect, phase = .Dial}
	case "trust":
		f = {err = .Tls_Validation, phase = .Handshake}
	case "stopped":
		if s.mutation != .Unheard { s3.cancel_request(&s.signal) }
		f = {err = .Cancelled, phase = .Dial}
	case:
		resp, f = deliver(s, req, row, allocator)
	}
	_, text := stages(s)
	wrote := ""
	if text != "" { wrote = "object" if strings.has_prefix(OBJECT, text) else "foreign" }
	if wrote != row.wrote { miss(s, "wrote") }
	hear(s)
	return
}
