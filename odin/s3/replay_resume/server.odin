#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:strings"
import "../../../vendor/odin-http-client/odin/http"

UNIT :: 65536 // the smallest part size that the client accepts
URL :: "http://127.0.0.1:9/example-bucket/book"

@(rodata)
TAGS := [len(LENGTHS)]string{"\"v0\"", "\"v1\"", "\"v2\""}

// Mutation makes one part of the runner wrong, to show that the comparison notices it.
Mutation :: enum {
	None,
	No_Damage, // `lose` does nothing
	More_Damage, // the first part is damaged between two calls and the trace does not say so
	Same_Tag, // version 1 has the tag of version 0
	Wipe, // the files are removed between two calls
	No_Deny, // the table can be removed although the trace says that it cannot
}

// objects are the versions. The bytes differ between them and have no period that divides a unit.
objects: [len(LENGTHS)][PARTS * UNIT]u8

@(init, private = "file")
fill_objects :: proc "contextless" () {
	for &object, v in objects {
		for &b, i in object { b = u8((u32(i + v * 1_000_003) * 2654435761) >> 24) }
	}
}

unit_bytes :: proc(mark: int) -> []u8 { return objects[mark / MARK][(mark % MARK) * UNIT:][:UNIT] }

// Server stands for the network and for whoever replaces the object. The client has one worker,
// and the calling thread waits for it, so thread creation and join order every access.
Server :: struct {
	rows:     []Row, // borrowed from the replay
	mutation: Mutation,
	at:       int, // state after the last event
	version:  int, // that the server holds
	// of the running call
	name:     int,
	heads:    int,
	got:      [PARTS]bool, // parts that were asked for
	ending:   bool, // the trace ended while a GET was open
	length:   [16]u8, // text of the object's length
	field:    string, // first mismatch
	bad_at:   int,
}

tag_of :: proc(s: ^Server, version: int) -> string {
	return TAGS[0 if s.mutation == .Same_Tag && version == 1 else version]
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

sleep :: proc(_: rawptr, _: u64) {}

field_of :: proc(fields: []http.Field, name: string) -> string {
	for f in fields { if strings.equal_fold(f.name, name) { return f.value } }
	return ""
}

// take_changes gives the server the versions that come before the next event of the client.
take_changes :: proc(s: ^Server) {
	for s.at + 1 < len(s.rows) && s.rows[s.at + 1].last.act == "change" {
		s.at += 1
		s.version = s.rows[s.at].server
	}
}

head :: proc(s: ^Server, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	if s.heads != 0 || req.uri != URL || field_of(req.headers, "range") != "" || field_of(req.headers, "if-match") != "" { return miss(s, "request") }
	s.heads += 1
	fields, err := make([]http.Field, 2, allocator)
	if err != nil { return {}, {err = .Allocation} }
	// lifetime: the text belongs to the server, which outlives the call.
	fields[0] = {"content-length", fmt.bprintf(s.length[:], "%d", LENGTHS[s.version] * UNIT)}
	fields[1] = {"etag", tag_of(s, s.version)}
	h := http.Head{status = 200, fields = fields}
	if req.decide(req.user, &h).action != .Memory { miss(s, "request") }
	return {head = h, allocator = allocator}, {}
}

// check_get compares a GET with the state before its answer.
check_get :: proc(s: ^Server, req: http.Request) -> (part: int, field: string) {
	row := s.rows[s.at]
	version, first := s.name / MARK, s.name % MARK
	buffer: [64]u8
	part = -1
	for p in 0 ..< parts_of(s.name) {
		want := fmt.bprintf(buffer[:], "bytes=%d-%d", (first + p) * UNIT, (first + p + 1) * UNIT - 1)
		if field_of(req.headers, "range") == want { part = p }
	}
	if s.heads != 1 || part != row.at || s.got[part] || row.phase != "running" { return part, "request" }
	if req.method != .GET || req.uri != URL || field_of(req.headers, "if-match") != tag_of(s, version) { return part, "request" }
	s.got[part] = true
	if row.gets != s.got { return part, "gets" }
	for p in 0 ..< PARTS { if row.kept[p] != (p < part && !s.got[p]) { return part, "kept" } }
	return part, ""
}

transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	s := (^Server)(user) // lifetime: owned by the replay; each call returns after its worker was joined
	if s.field != "" { return stop() }
	if req.method == .HEAD { return head(s, req, allocator) }
	take_changes(s)
	part, field := check_get(s, req)
	if field != "" { return miss(s, field) }
	if s.at + 1 == len(s.rows) { // the trace does not say more
		s.ending = true
		return stop()
	}
	s.at += 1
	event := s.rows[s.at].last
	if event.act == "die" { return stop() }
	if event.act != "answer" { return miss(s, "request") }
	if event.kind == "changed" { return {head = {status = 412}, allocator = allocator}, {} }

	first := s.name % MARK + part
	bytes := unit_bytes(s.name + part)
	text: [2][64]u8
	fields := [?]http.Field {
		{"content-length", fmt.bprintf(text[0][:], "%d", len(bytes))},
		{"etag", tag_of(s, s.name / MARK)},
		{"content-range", fmt.bprintf(text[1][:], "bytes %d-%d/%d", first * UNIT, (first + 1) * UNIT - 1, LENGTHS[s.name / MARK] * UNIT)},
	}
	h := http.Head{status = 206, fields = fields[:]}
	d := req.decide(req.user, &h)
	if d.action != .Stream || d.expected != Maybe(u64)(UNIT) || d.limit != UNIT { return miss(s, "request") }
	CHUNK :: 20_000 // does not divide a unit
	for rest := bytes[:UNIT / 2] if event.kind == "cut" else bytes; len(rest) > 0; {
		n := min(CHUNK, len(rest))
		if d.stream(req.user, rest[:n]) == .Stop { return miss(s, "request") }
		rest = rest[n:]
	}
	if event.kind == "cut" { return {}, {err = .Truncated, phase = .Body, status = 206, committed = UNIT / 2} }
	return {head = {status = 206}, count = UNIT, allocator = allocator}, {}
}
