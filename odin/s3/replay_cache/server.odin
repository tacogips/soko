package main

import "core:mem"
import "core:os"
import "core:strings"
import "../../../vendor/odin-http-client/odin/http"

OBJECT :: "http://127.0.0.1:9/example-bucket/object"
TAGS := [VERSIONS]string{"\"v1\"", "\"v2\"", "\"v3\""}
WEAK := [VERSIONS]string{"W/\"v1\"", "W/\"v2\"", "W/\"v3\""}
TEXTS := [VERSIONS]string{"the first text", "a second one, and longer", "third"}

Mutation :: enum {
	None,
	Always_Same, // where the trace says serve, a condition always gets a 304 without an ETag
	Never_Same, // the server does not look at a condition
	No_Flip, // the entry is not damaged
	No_Fault, // no step of a store fails
	Never_Replaced, // the object stays as it was
	Other_Key, // the runner asks for another object
}

// World is everything around the client: clock, sleep, network and disk. It takes from the trace what
// the world does. What it compares with the trace comes from the client.
World :: struct {
	rows:     []Row, // borrowed from the replay
	at:       int, // state of the last action
	mutation: Mutation,
	dir:      string, // of the cache, borrowed
	version:  int, // of the object
	sent:     int, // requests of the call
	alien:    bool, // the runner fetches another object, to have its entry
	ending:   bool, // the trace ended while the client was asking
	field:    string, // first mismatch
}

miss :: proc(w: ^World, field: string) {
	if w.field == "" { w.field = field }
}

replace :: proc(w: ^World) {
	if w.mutation != .Never_Replaced { w.version += 1 }
}

// next_answer goes to the next answer of the trace, past every replacement of the object.
next_answer :: proc(w: ^World) -> (how: string, ok: bool) {
	for w.at + 1 < len(w.rows) {
		w.at += 1
		if w.rows[w.at].act == "answer" { return w.rows[w.at].how, true }
		replace(w)
	}
	w.ending = true
	return "", false
}

clock :: proc(_: rawptr) -> (i64, bool) { return 1767225600, true }

sleep :: proc(_: rawptr, _: u64) {}

// stop ends the call with a failure that the client never repeats.
stop :: proc() -> (http.Response, http.Failure) {
	return {}, {err = .Tls_Validation, phase = .Handshake}
}

field_of :: proc(req: http.Request, name: string) -> (value: string, n: int) {
	for h in req.headers {
		if strings.equal_fold(h.name, name) {
			value = h.value
			n += 1
		}
	}
	return
}

reply :: proc(req: http.Request, status: int, tag, body: string, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	head := http.Head{status = status}
	ae: mem.Allocator_Error
	if head.fields, ae = make([]http.Field, 1, allocator); ae != nil { return {}, {err = .Allocation, phase = .Head} }
	head.fields[0] = {"ETag", tag} if tag != "" else {"X-No-Tag", ""}
	d := req.decide(req.user, &head)
	if d.action != .Memory || u64(len(body)) > d.limit {
		http.head_destroy(&head, allocator)
		return {}, {err = .Head_Rejected, phase = .Head, status = status}
	}
	r := http.Response{head = head, count = u64(len(body)), allocator = allocator}
	if body != "" {
		if r.body, ae = make([]u8, len(body), allocator); ae != nil {
			http.head_destroy(&r.head, allocator)
			return {}, {err = .Allocation, phase = .Body}
		}
		copy(r.body, body)
	}
	return r, {}
}

// check_request compares a request with the state that waits for it.
check_request :: proc(w: ^World, req: http.Request) {
	now := w.rows[w.at]
	if now.phase != "ask" || now.sends != w.sent { miss(w, "sends") }
	w.sent += 1
	if req.method != .GET || req.uri != OBJECT { miss(w, "request") }
	for name in ([?]string{"if-match", "range", "if-modified-since"}) { if _, n := field_of(req, name); n != 0 { miss(w, "request") } }
	tag, n := field_of(req, "if-none-match")
	if n != (1 if now.asked != 0 else 0) || (n == 1 && tag != TAGS[now.asked - 1]) { miss(w, "asked") }
}

transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	w := (^World)(user) // lifetime: owned by replay_rows for the whole trace
	if w.alien { return reply(req, 200, "\"alien\"", "the text of another object", allocator) }
	check_request(w, req)
	if w.field != "" { return stop() }
	how, more := next_answer(w)
	if !more { return stop() }
	match, _ := field_of(req, "if-none-match")
	tag, text := TAGS[w.version - 1], TEXTS[w.version - 1]
	switch how {
	case "serve":
		if w.mutation == .Always_Same && match != "" { return reply(req, 304, "", "", allocator) }
		if match == tag && w.mutation != .Never_Same { return reply(req, 304, tag, "", allocator) }
		return reply(req, 200, tag, text, allocator)
	case "weak":
		return reply(req, 200, WEAK[w.version - 1], text, allocator)
	case "deaf":
		return reply(req, 200, tag, text, allocator)
	case "other", "odd":
		return reply(req, 304, tag, "", allocator)
	case "blank":
		return reply(req, 304, "", "", allocator)
	case "busy":
		return reply(req, 503, "", "", allocator)
	case "gone":
		return reply(req, 404, "", "", allocator)
	case "denied":
		return reply(req, 403, "", "", allocator)
	}
	return {}, {err = .Truncated, phase = .Head} // lost
}

// ---------------------------------------------------------------- disk

Listed :: struct {
	entries, stages, others: int,
	entry:                   string, // path of one entry; temporary
}

look :: proc(w: ^World) -> (l: Listed) {
	infos, e := os.read_directory_by_path(w.dir, -1, context.temp_allocator)
	if e != nil {
		l.others = -1
		return
	}
	for info in infos {
		switch {
		case strings.has_prefix(info.name, "soko-cache-"):
			l.entries += 1
			l.entry = strings.concatenate({w.dir, "/", info.name}, context.temp_allocator)
		case strings.has_prefix(info.name, ".soko-s3-stage-"):
			l.stages += 1
		case:
			l.others += 1
		}
	}
	return
}

// check_disk compares the directory with the state. That an entry is whole shows when it is read; here
// its last bytes must be those of the version.
check_disk :: proc(w: ^World) {
	row := w.rows[w.at]
	l := look(w)
	if l.entries != (0 if row.disk.what == "none" else 1) || l.others != 0 { miss(w, "disk") }
	if l.stages != row.left { miss(w, "left") }
	if w.field != "" || row.disk.what != "good" { return }
	data, e := os.read_entire_file(l.entry, context.temp_allocator)
	if e != nil || !strings.has_suffix(string(data), TEXTS[row.disk.v - 1]) { miss(w, "disk") }
}
