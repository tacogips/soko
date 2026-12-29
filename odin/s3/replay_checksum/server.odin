#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import posix "core:sys/posix"
import "../../../vendor/odin-http-client/odin/http"

UNIT :: 65536 // the smallest part size that the client accepts
URL :: "http://127.0.0.1:9/example-bucket/book"
OLD_TEXT :: "old"
VALUE :: "x-amz-checksum-sha256"
TYPE :: "x-amz-checksum-type"
MODE :: "x-amz-checksum-mode"

@(rodata)
TAGS := [2]string{"\"v0\"", "\"v1\""}

// Mutation makes one part of the runner wrong, to show that the comparison notices it.
Mutation :: enum {
	None,
	Undamaged, // the bytes of `damaged` arrive right
	First_Value, // after a change the server still states the value of the first version
	Silent, // the server states nothing
	Full, // the server states the value of the object where it should state one of its parts
	Ask, // the call has the option although the trace says `off`
	Do_Not_Ask, // the call lacks the option
}

// objects are the versions. The bytes differ between them and have no period that divides a unit.
objects: [2][UNITS * UNIT]u8

@(init, private = "file")
fill_objects :: proc "contextless" () {
	for &object, v in objects {
		for &b, i in object { b = u8((u32(i + v * 1_000_003) * 2654435761) >> 24) }
	}
}

// TEXTS[v] is the Base64 text of the SHA-256 of objects[v], and STRANGE that of the byte 7. Python's
// hashlib and base64 made them, so they do not depend on the client.
@(rodata)
TEXTS := [2]string{"AAsBsyoNjIVELoNh4QV29vZ2zg2mRz2uWBcE7Luf/os=", "slE9WyMgaYBijoyxLDYRoqiKK/1yK5ZlunQ2s6xglXI="}
STRANGE_TEXT :: "yjWHWPbSfmz0UnKTeXenSP2IOR22ec7afce/HwBe6Hk="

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
	cuts:     int, // since another piece was wanted
	texts:    [2][64]u8, // of the header values; the client has one exchange at a time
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

// field_of gives the only field with this name; two of them are never right.
field_of :: proc(fields: []http.Field, name: string) -> string {
	out, n := "", 0
	for f in fields { if strings.equal_fold(f.name, name) { out, n = f.value, n + 1 } }
	return out if n < 2 else "twice"
}

// unit_is compares one unit with its mark.
unit_is :: proc(have: []u8, mark: int) -> bool {
	if mark < 0 || mark >= STRANGE || len(have) != UNIT { return false }
	m := mark % DAMAGED
	want := objects[m / MARK][(m % MARK) * UNIT:][:UNIT]
	end := want[UNIT - 1] ~ (1 if mark >= DAMAGED else 0)
	return string(have[:UNIT - 1]) == string(want[:UNIT - 1]) && have[UNIT - 1] == end
}

text_is :: proc(data: []u8, want: Marks) -> bool {
	if len(data) != want.n * UNIT { return false }
	for i in 0 ..< want.n { if !unit_is(data[i * UNIT:][:UNIT], want.at[i]) { return false } }
	return true
}

is_old :: proc(m: Marks) -> bool { return m == {1, {0 = OLD}} }

// file_ok compares the destination with the units that the trace says.
file_ok :: proc(path: string, want: Marks) -> bool {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil { return false }
	defer delete(data)
	return string(data) == OLD_TEXT if is_old(want) else text_is(data, want)
}

write_at :: proc(fd: i32, data: []u8) -> bool {
	for at := 0; at < len(data); {
		rest := data[at:]
		n := posix.pwrite(posix.FD(fd), raw_data(rest), uint(len(rest)), posix.off_t(at))
		if n < 0 && posix.get_errno() == .EINTR { continue }
		if n <= 0 { return false }
		at += int(n)
	}
	return true
}

// answer_fields builds the fields of an answer with n fields of its own. The caller owns them. Their
// values belong to the server and to this package, which outlive the call.
answer_fields :: proc(s: ^Server, own: []http.Field, allocator: mem.Allocator) -> ([]http.Field, bool) {
	c := s.rows[0].cfg
	says := c.says[s.version]
	v := s.version
	if s.mutation == .First_Value { says, v = c.says[0], 0 }
	if s.mutation == .Silent { says = "none" }
	if s.mutation == .Full && says == "parts" { says = "right" }
	extra: [2]http.Field
	n := 1
	switch says {
	case "none": n = 0
	case "right": extra[0] = {VALUE, TEXTS[v]}
	case "wrong": extra[0] = {VALUE, STRANGE_TEXT}
	case "parts":
		extra[0] = {VALUE, fmt.bprintf(s.texts[1][:], "%s-2", TEXTS[v])}
		extra[1] = {TYPE, "COMPOSITE"}
		n = 2
	case "bad": extra[0] = {VALUE, fmt.bprintf(s.texts[1][:], "%s!", TEXTS[v][:43])}
	}
	out, err := make([]http.Field, len(own) + n, allocator)
	if err != nil { return nil, false }
	copy(out, own)
	copy(out[len(own):], extra[:n])
	return out, true
}

head :: proc(s: ^Server, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	if field_of(req.headers, "range") != "" || field_of(req.headers, "if-match") != "" { return miss(s, "request") }
	s.at += 1
	s.heads += 1
	s.pinned, s.cuts = s.version, 0
	fields, ok := answer_fields(s, {{"content-length", fmt.bprintf(s.texts[0][:], "%d", UNITS * UNIT)}, {"etag", TAGS[s.version]}}, allocator)
	if !ok { return {}, {err = .Allocation} }
	h := http.Head{status = 200, fields = fields}
	if req.decide(req.user, &h).action != .Memory { miss(s, "request") }
	return {head = h, allocator = allocator}, {}
}

// check_get compares a GET with the state before its answer and gives the units that it wants.
check_get :: proc(s: ^Server, req: http.Request) -> (first, end: int, field: string) {
	c := s.rows[0].cfg
	row := s.rows[s.at]
	first, end = 0, UNITS
	cut_up := c.how == "parts" && c.ask != "range"
	if c.ask == "range" { first = 1 }
	if cut_up { first, end = row.stage.n, row.stage.n + 1 }
	buffer: [64]u8
	want := ""
	if cut_up || c.ask == "range" { want = fmt.bprintf(buffer[:], "bytes=%d-%d", first * UNIT, end * UNIT - 1) }
	if c.how == "bytes" && c.ask == "range" { want = fmt.bprintf(buffer[:], "bytes=%d-", first * UNIT) }
	switch {
	case field_of(req.headers, "range") != want: return first, end, "request"
	case field_of(req.headers, "if-match") != ("" if c.how == "bytes" else TAGS[s.pinned]): return first, end, "request"
	case c.how != "bytes" && s.pinned != row.pinned: return first, end, "pinned"
	case s.cuts != row.tries: return first, end, "tries"
	case !file_ok(s.dest, {1, {0 = OLD}}): return first, end, "dest"
	}
	return first, end, ""
}

transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	s := (^Server)(user) // lifetime: owned by replay_call, which returns after the worker was joined
	if s.field != "" { return stop() }
	for s.at + 1 < len(s.rows) && s.rows[s.at + 1].act == "change" {
		s.at += 1
		s.version = s.rows[s.at].server
	}
	c, row := s.rows[0].cfg, s.rows[s.at]
	if req.uri != URL || req.method != (.HEAD if row.phase == "head" else .GET) || row.phase == "done" { return miss(s, "request") }
	asks := c.ask == "whole" && (row.phase == "head" || c.how == "bytes")
	if field_of(req.headers, MODE) != ("ENABLED" if asks else "") { return miss(s, "request") }
	if row.phase == "head" {
		if s.at + 1 < len(s.rows) { return head(s, req, allocator) }
		s.ending = true
		return stop()
	}
	first, end, field := check_get(s, req)
	if field != "" { return miss(s, field) }
	if s.at + 1 == len(s.rows) { // the trace does not say more
		s.ending = true
		return stop()
	}
	s.at += 1
	kind := s.rows[s.at].kind
	s.cuts = s.cuts + 1 if kind == "cut" else 0
	if kind == "changed" { return {head = {status = 412}, allocator = allocator}, {} }
	if kind == "damaged" && s.mutation == .Undamaged { kind = "ok" }

	bytes, err := make([]u8, (end - first) * UNIT, allocator)
	if err != nil { return {}, {err = .Allocation} }
	moved := false // to the client, with the fields
	defer if !moved { delete(bytes, allocator) }
	copy(bytes, objects[s.version][first * UNIT:end * UNIT])
	if kind == "damaged" { bytes[len(bytes) - 1] ~= 1 }
	range_text: [64]u8
	own := [?]http.Field {
		{"content-length", fmt.bprintf(s.texts[0][:], "%d", len(bytes))},
		{"etag", TAGS[s.version]},
		{"content-range", fmt.bprintf(range_text[:], "bytes %d-%d/%d", first * UNIT, end * UNIT - 1, UNITS * UNIT)},
	}
	ranged := field_of(req.headers, "range") != ""
	fields, ok := answer_fields(s, own[:] if ranged else own[:2], allocator)
	if !ok { return {}, {err = .Allocation} }
	defer if !moved { delete(fields, allocator) }
	h := http.Head{status = 206 if ranged else 200, fields = fields}
	d := req.decide(req.user, &h)
	send := bytes[:len(bytes) / 2] if kind == "cut" else bytes
	#partial switch d.action {
	case .Memory: if c.how != "bytes" || d.limit < u64(len(bytes)) { return miss(s, "request") }
	case .File: if c.how == "bytes" || d.region.offset != 0 || !write_at(d.region.fd, send) { return miss(s, "request") }
	case .Stream:
		CHUNK :: 20_000 // does not divide a unit
		for rest := send; len(rest) > 0; {
			n := min(CHUNK, len(rest))
			if d.stream(req.user, rest[:n]) == .Stop { return {}, {err = .Cancelled, phase = .Body, status = h.status} }
			rest = rest[n:]
		}
	case: return miss(s, "request")
	}
	if kind == "cut" { return {}, {err = .Truncated, phase = .Body, status = h.status, committed = u64(len(send))} }
	if d.action != .Memory { return {head = {status = h.status}, count = u64(len(bytes)), allocator = allocator}, {} }
	moved = true
	if ranged { fields[2].value = "" } // its text is in this frame; the gate has read it
	return {head = h, body = bytes, count = u64(len(bytes)), allocator = allocator}, {}
}
