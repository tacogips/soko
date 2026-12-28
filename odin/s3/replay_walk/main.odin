#+build darwin
// Replays traces of ../specs/walk.qnt twice: step by step on the real `Walk`, and as one real
// call of list_all with a scripted transport. The trace supplies the limits and the answers
// (`last`); every other value is compared with what the shipped code did.
//
// Exit status: 0 every trace agrees, 1 a mismatch, 2 usage, an invalid trace or a broken page.
package main

import "core:fmt"
import "core:os"
import q "../../../quint-odin"
import s3 ".."

error_name :: proc(e: s3.Error) -> string {
	return "" if e == .None else fmt.tprint(e)
}

// step makes one step of the walk for the answer of this row.
step :: proc(w: ^s3.Walk, row: Row, mutation: Mutation) -> (out: s3.Walk_Step, err: s3.Error) {
	if row.act == "fail" {
		return {}, s3.walk_fail_request(w, .Not_Found_Bucket if row.why == "gone" else .Invalid_Response)
	}
	p := row.page
	if u64(p.size * UNIT) > s3.walk_response_cap(w) { return {}, s3.walk_fail_request(w, .Limit) }
	if mutation == .Forget_Tokens {
		for len(w.seen) > 1 {
			delete(w.seen[0], w.allocator)
			ordered_remove(&w.seen, 0)
		}
	}
	token: Maybe(string)
	if p.tok != 0 { token = TOKENS[p.tok].raw }
	bytes := u64(p.text * UNIT)
	if mutation == .Cheap_Page { bytes -= 1 }
	return s3.walk_accept(w, p.objects + p.prefixes, bytes, p.more, token)
}

check_walk :: proc(w: ^s3.Walk, row: Row, got: s3.Walk_Step, err: s3.Error) -> string {
	running := row.phase == "running"
	token := TOKENS[row.page.tok].raw if running else "" // the initial state has none
	switch {
	case error_name(err) != row.err, w.err != err:
		return "error"
	case w.pages != row.pages:
		return "pages"
	case w.entries != row.entries:
		return "entries"
	case w.decoded != u64(row.bytes * UNIT):
		return "decoded"
	case w.token_bytes != u64(row.tokens):
		return "token_bytes"
	case len(w.seen) != row.used.n:
		return "seen"
	case s3.walk_can_request(w) != running:
		return "can_request"
	case running && s3.walk_response_cap(w) != u64(row.room * UNIT):
		return "room"
	case got.done != (row.act == "page" && !running && row.err == ""), got.token != token:
		return "step"
	}
	for s, i in w.seen { if s != TOKENS[row.used.at[i]].raw { return "seen" } }
	return ""
}

// replay_walk drives the exported Walk. It returns the first field that differs, and where.
replay_walk :: proc(rows: []Row, mutation: Mutation) -> (field: string, at: int) {
	cfg := rows[0].cfg
	w: s3.Walk
	limits := s3.Walk_Limits{
		max_pages = cfg.pages, max_entries = cfg.entries, max_decoded = u64(cfg.bytes * UNIT),
		max_tokens = u64(cfg.tokens), per_response = u64(cfg.response * UNIT),
	}
	if s3.walk_init(&w, limits, nil, context.allocator) != .None { return "init", 0 }
	defer s3.walk_destroy(&w)
	for row, i in rows {
		if row.act == "rest" { break } // the call has ended; read_rows knows that nothing changed
		got: s3.Walk_Step
		err: s3.Error
		if i > 0 { got, err = step(&w, row, mutation) }
		if field = check_walk(&w, row, got, err); field != "" { return field, i }
	}
	return "", 0
}

// listing_ok compares the listing with `out`, each kind in its order.
listing_ok :: proc(l: s3.Listing, out: List) -> bool {
	if len(l.objects) != listed(out, true) || len(l.prefixes) != listed(out, false) { return false }
	k, p := 0, 0
	for x in out.at {
		if x == 0 { break }
		if x > 0 {
			want := s3.Listed_Object{fmt.tprintf("documents/h/k%d", x), DATE, fmt.tprintf("\"v%d\"", x), u64(x)}
			if l.objects[k] != want { return false }
			k += 1
		} else {
			if l.prefixes[p] != fmt.tprintf("documents/h/p%d/", -x) { return false }
			p += 1
		}
	}
	return true
}

// replay_list makes one call of list_all.
replay_list :: proc(rows: []Row, mutation: Mutation) -> (field: string, at: int, broken: bool) {
	limits := rows[0].cfg
	s := Server{rows = rows, mutation = mutation}
	cfg := s3.default_config()
	cfg.endpoint = "http://127.0.0.1:9"
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.auth = .Anonymous
	cfg.retries = 0
	cfg.max_pages, cfg.max_entries = limits.pages, limits.entries
	cfg.max_decoded_bytes, cfg.max_response_bytes = u64(limits.bytes * UNIT), u64(limits.response * UNIT)
	cfg.max_token_bytes = u64(limits.tokens)
	c: s3.Client
	hooks := s3.Hooks{user = &s, clock = clock, sleep = sleep, transport = transport} // lifetime: `s` outlives the client
	if s3.client_init(&c, cfg, hooks) != .None { return "client", 0, true }
	defer s3.client_destroy(&c)

	fail: s3.Failure
	defer s3.failure_destroy(&fail)
	l, err := s3.list_all(&c, BUCKET, OPTIONS, &fail)
	defer s3.listing_destroy(&l, c.allocator)
	if s.broken { return "page", s.at, true }
	if s.field != "" { return s.field, s.at, false }

	last := 0 // the last state that an exchange made
	for row, i in rows { if row.act == "page" || row.act == "fail" { last = i } }
	end := rows[last]
	want, sends := end.err, last
	if end.phase == "running" { want, sends = "Tls_Validation", last + 1 } // the client went on once
	switch {
	case error_name(err) != want, fail.err != err:
		return "error", s.at, false
	case s.sends != sends:
		return "sends", s.at, false
	case s.given != end.given:
		return "given", s.at, false
	case err != .None && (l.objects != nil || l.prefixes != nil):
		return "out", s.at, false
	case l.pages != (end.pages if err == .None else 0):
		return "pages", s.at, false
	case !listing_ok(l, end.out):
		return "out", s.at, false
	}
	return "", 0, false
}

replay_rows :: proc(rows: []Row, mutation: Mutation) -> (code: int, field: string, at: int) {
	broken: bool
	field, at = replay_walk(rows, mutation)
	if field == "" { field, at, broken = replay_list(rows, mutation) }
	return 2 if broken else 1 if field != "" else 0, field, at
}

read_rows :: proc(path: string) -> (rows: []Row, problem: string, at: int) {
	trace: q.Trace
	pe, re := q.read_trace(&trace, path, context.allocator)
	if pe != nil || re != nil { return nil, "read trace", 0 }
	defer q.destroy_trace(&trace)
	if len(trace.states) == 0 { return nil, "empty trace", 0 }
	out, ae := make([]Row, len(trace.states), context.temp_allocator)
	if ae != nil { return nil, "allocation", 0 }
	for v, i in trace.states {
		row, ok := decode(v)
		if !ok || (row.act == "init") != (i == 0) || (i > 0 && row.cfg != out[0].cfg) { return nil, "state", i }
		prev := out[max(i - 1, 0)]
		switch row.act {
		case "rest": // the call has ended: nothing may change
			prev.act, prev.why, prev.page = "rest", "", {}
			if row.phase != "done" || row != prev { return nil, "state", i }
		case "page", "fail":
			if prev.phase != "running" { return nil, "state", i }
		}
		// A row outlives the trace: choice returned constants, so nothing is borrowed from it.
		out[i] = row
	}
	first := out[0]
	if first != (Row{cfg = first.cfg, act = "init", room = first.room, phase = "running"}) { return nil, "initial state", 0 }
	return out, "", 0
}

replay_trace :: proc(path: string, mutation := Mutation.None) -> (code: int, field: string, at: int, action: string) {
	rows, problem, bad := read_rows(path)
	if problem != "" { return 2, problem, bad, "decode" }
	code, field, at = replay_rows(rows, mutation)
	return code, field, at, rows[at].act
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: walk-replay TRACE.itf.json...")
		os.exit(2)
	}
	for path in os.args[1:] {
		code, field, at, action := replay_trace(path)
		switch code {
		case 1:
			fmt.eprintfln("%s step %d action %s kind MISMATCH", path, at, action)
			fmt.eprintfln("  field %s differs", field)
		case 2:
			fmt.eprintfln("%s step %d action %s: %s", path, at, action, field)
		}
		if code != 0 { os.exit(code) }
		fmt.printfln("ok %s", path)
		free_all(context.temp_allocator)
	}
}
