#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import posix "core:sys/posix"
import "../../../vendor/odin-http-client/odin/http"
import s3 ".."

UNIT :: 65536 // the smallest part size that the client accepts
SIZE :: 2 // units of a part; what is not longer is one GET
RETRIES :: 1
URL :: "http://127.0.0.1:9/example-bucket/book"
OLD_TEXT :: "old"

@(rodata)
TAGS := [len(LENGTHS)]string{"\"v0\"", "\"v1\"", "\"v2\""}

// Mutation makes one part of the runner wrong, to show that the comparison notices it.
Mutation :: enum {
	None,
	Old_Stage, // the stage of a later round begins with the file of the first round's version
	Old_Stage_Unseen, // the same, and the runner does not look into the stage
	One_Less, // the call gets one restart less than the trace says
	One_More,
	New_Bytes, // a changed object is served with its new bytes under the old tag
	Clean, // the removal of a stage does not fail
}

// objects are the versions. The bytes differ between them and have no period that divides a unit.
objects: [len(LENGTHS)][MAX_UNITS * UNIT]u8

@(init, private = "file")
fill_objects :: proc "contextless" () {
	for &object, v in objects {
		for &b, i in object { b = u8((u32(i + v * 1_000_003) * 2654435761) >> 24) }
	}
}

// Server stands for the network and for whoever replaces the object. The client has one worker,
// and the calling thread waits for it, so thread creation and join order every access.
Server :: struct {
	rows:     []Row, // borrowed from the replay
	mutation: Mutation,
	dest:     string,
	at:       int, // state after the last event
	version:  int, // that the server holds
	pinned:   int, // of the last HEAD
	heads:    int,
	round_gets: int, // GETs since the last HEAD
	piece, piece_gets: int, // last piece of this round, and the GETs for it
	stages, stages_due: int, // created, and expected at the last GET
	path:     [1024]u8, // of the last stage
	length:   [16]u8, // text of the object's length
	ending:   bool, // the trace ended while the call was running
	field:    string, // first mismatch
	bad_at:   int,
}

miss :: proc(s: ^Server, field: string) -> (http.Response, http.Failure) {
	if s.field == "" { s.field, s.bad_at = field, s.at }
	return stop()
}

// stop ends a request with a failure that the client never repeats.
stop :: proc() -> (http.Response, http.Failure) {
	return {}, {err = .Tls_Validation, phase = .Handshake}
}

clock :: proc(_: rawptr) -> (i64, bool) { return 1767225600, true }

sleep :: proc(_: rawptr, _: u64) {} // the waits are the subject of s3.qnt

// The runner's own arithmetic. All numbers are units.
wanted :: proc(c: Config, v: int) -> int { return LENGTHS[v] - c.first }

cut_up :: proc(c: Config, v: int) -> bool { return c.how == "parts" && wanted(c, v) > SIZE }

count_pieces :: proc(c: Config, v: int) -> int { return (wanted(c, v) + SIZE - 1) / SIZE if cut_up(c, v) else 1 }

// piece_of gives the units first ..< end of the object.
piece_of :: proc(c: Config, v, p: int) -> (first, end: int) {
	if !cut_up(c, v) { return c.first, LENGTHS[v] }
	first = c.first + p * SIZE
	return first, min(first + SIZE, LENGTHS[v])
}

field_of :: proc(fields: []http.Field, name: string) -> string {
	for f in fields { if strings.equal_fold(f.name, name) { return f.value } }
	return ""
}

unit_bytes :: proc(mark: int) -> []u8 { return objects[mark / MARK][(mark % MARK) * UNIT:][:UNIT] }

// stage_ok compares the stage with the units that the trace says. What was not written is
// missing or zero, so bytes of an earlier round are found.
stage_ok :: proc(s: ^Server, want: [MAX_UNITS]int) -> bool {
	data, err := os.read_entire_file(string(cstring(&s.path[0])), context.allocator)
	if err != nil { return false }
	defer delete(data)
	if len(data) > MAX_UNITS * UNIT { return false }
	for mark, i in want {
		start := min(i * UNIT, len(data))
		have := data[start:min(start + UNIT, len(data))]
		if mark >= 0 {
			if string(have) != string(unit_bytes(mark)) { return false }
		} else {
			for b in have { if b != 0 { return false } }
		}
	}
	return true
}

// file_ok compares the destination with the units that the trace says.
file_ok :: proc(path: string, dest: [MAX_UNITS]int) -> bool {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil { return false }
	defer delete(data)
	if dest[0] == OLD { return string(data) == OLD_TEXT }
	n := 0
	for mark, i in dest {
		if mark < 0 { continue }
		if i != n || len(data) < (i + 1) * UNIT || string(data[i * UNIT:][:UNIT]) != string(unit_bytes(mark)) { return false }
		n += 1
	}
	return len(data) == n * UNIT
}

write_at :: proc(fd: i32, offset: i64, data: []u8) -> bool {
	rest, at := data, offset
	for len(rest) > 0 {
		n := posix.pwrite(posix.FD(fd), raw_data(rest), uint(len(rest)), posix.off_t(at))
		if n < 0 && posix.get_errno() == .EINTR { continue }
		if n <= 0 { return false }
		rest = rest[n:]
		at += i64(n)
	}
	return true
}

// on_stage is called on the calling thread when the client has created a stage.
on_stage :: proc(user: rawptr, stage: ^s3.Stage) {
	s := (^Server)(user) // lifetime: owned by replay_call for the whole call
	s.stages += 1
	path := string(stage.path_c)
	if len(path) >= len(s.path) {
		miss(s, "stage")
		return
	}
	s.path = {}
	copy(s.path[:], path)
	if s.heads > 1 && (s.mutation == .Old_Stage || s.mutation == .Old_Stage_Unseen) {
		first, end := s.rows[0].cfg.first, LENGTHS[0]
		if !write_at(i32(stage.fd), 0, objects[0][first * UNIT:end * UNIT]) { miss(s, "stage") }
	}
}

head :: proc(s: ^Server, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	if req.uri != URL || field_of(req.headers, "range") != "" || field_of(req.headers, "if-match") != "" { return miss(s, "request") }
	s.at += 1
	s.heads += 1
	s.pinned = s.version
	s.round_gets, s.piece_gets = 0, 0
	fields, err := make([]http.Field, 2, allocator)
	if err != nil { return {}, {err = .Allocation} }
	// lifetime: the text belongs to the server, which outlives the call.
	fields[0] = {"content-length", fmt.bprintf(s.length[:], "%d", LENGTHS[s.version] * UNIT)}
	fields[1] = {"etag", TAGS[s.version]}
	h := http.Head{status = 200, fields = fields}
	if req.decide(req.user, &h).action != .Memory { miss(s, "request") }
	return {head = h, allocator = allocator}, {}
}

// check_get compares a GET with the state before its answer.
check_get :: proc(s: ^Server, req: http.Request) -> (piece: int, field: string) {
	c := s.rows[0].cfg
	row := s.rows[s.at]
	buffer: [64]u8
	piece = -1
	text := field_of(req.headers, "range")
	for p in 0 ..< count_pieces(c, s.pinned) {
		first, end := piece_of(c, s.pinned, p)
		want := ""
		if cut_up(c, s.pinned) || c.first > 0 { want = fmt.bprintf(buffer[:], "bytes=%d-%d", first * UNIT, end * UNIT - 1) }
		if text == want { piece = p }
	}
	if piece < 0 || req.method != .GET || req.uri != URL || field_of(req.headers, "if-match") != TAGS[s.pinned] { return piece, "request" }
	if s.round_gets == 0 || piece != s.piece { s.piece, s.piece_gets = piece, 0 }
	s.piece_gets += 1
	s.round_gets += 1
	// A round makes one stage. One GET for everything needs a new one when it is repeated.
	whole := !cut_up(c, s.pinned)
	if s.round_gets == 1 || whole { s.stages_due += 1 }
	written := row.stage
	if whole { written = NOTHING }
	switch {
	case s.pinned != row.pinned: return piece, "pinned"
	case piece != row.piece: return piece, "piece"
	case s.piece_gets != row.tries + 1: return piece, "tries"
	case s.stages != s.stages_due: return piece, "stage"
	case s.mutation != .Old_Stage_Unseen && !stage_ok(s, written): return piece, "stage"
	case !file_ok(s.dest, OLD): return piece, "dest"
	}
	return piece, ""
}

transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	s := (^Server)(user) // lifetime: owned by replay_call, which returns after the worker was joined
	if s.field != "" { return stop() }
	for s.at + 1 < len(s.rows) && s.rows[s.at + 1].act == "change" {
		s.at += 1
		s.version = s.rows[s.at].version
	}
	row := s.rows[s.at]
	if s.heads != row.heads { return miss(s, "heads") }
	if row.phase != ("head" if req.method == .HEAD else "get") { return miss(s, "request") }
	if req.method == .HEAD {
		if s.at + 1 < len(s.rows) { return head(s, req, allocator) }
		s.ending = true
		return stop()
	}
	p, field := check_get(s, req)
	if field != "" { return miss(s, field) }
	if s.at + 1 == len(s.rows) { // the trace does not say more
		s.ending = true
		return stop()
	}
	s.at += 1
	kind := s.rows[s.at].kind
	source := s.pinned
	if s.mutation == .New_Bytes && (kind == "changed" || kind == "other") { kind, source = "ok", s.version }
	switch kind {
	case "changed": return {head = {status = 412}, allocator = allocator}, {}
	case "missing": return {head = {status = 404}, allocator = allocator}, {}
	}

	first, end := piece_of(s.rows[0].cfg, s.pinned, p)
	bytes := objects[source][first * UNIT:end * UNIT]
	text: [2][64]u8
	fields := [?]http.Field {
		{"content-length", fmt.bprintf(text[0][:], "%d", len(bytes))},
		{"etag", TAGS[s.version if kind == "other" else s.pinned]},
		{"content-range", fmt.bprintf(text[1][:], "bytes %d-%d/%d", first * UNIT, end * UNIT - 1, LENGTHS[s.pinned] * UNIT)},
	}
	ranged := field_of(req.headers, "range") != ""
	h := http.Head{status = 206 if ranged else 200, fields = fields[:] if ranged else fields[:2]}
	d := req.decide(req.user, &h)
	if d.action == .Reject { return {}, {err = .Head_Rejected, phase = .Head, status = h.status} }
	if kind == "other" || d.expected != Maybe(u64)(u64(len(bytes))) || d.limit != u64(len(bytes)) { return miss(s, "request") }
	send := bytes[:UNIT] if kind == "cut" else bytes
	#partial switch d.action {
	case .File:
		if d.region.offset != 0 || !write_at(d.region.fd, 0, send) { return miss(s, "request") }
	case .Stream:
		CHUNK :: 20_000 // does not divide a unit
		for rest := send; len(rest) > 0; {
			n := min(CHUNK, len(rest))
			if d.stream(req.user, rest[:n]) == .Stop { return {}, {err = .Cancelled, phase = .Body, status = h.status} }
			rest = rest[n:]
		}
	case: return miss(s, "request")
	}
	if kind == "cut" { return {}, {err = .Truncated, phase = .Body, status = h.status, committed = UNIT} }
	return {head = {status = h.status}, count = u64(len(bytes)), allocator = allocator}, {}
}
