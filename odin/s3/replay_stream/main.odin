// Replays traces of ../specs/stream.qnt on the real client. One trace is one call of
// get_object_stream with a scripted clock, sleep and transport, and a scripted caller. The trace
// supplies the configuration, what the network does and what the caller's hooks answer (`last`);
// every other value is compared with what the client did.
//
// Exit status: 0 every trace agrees, 1 a mismatch, 2 usage or an invalid trace.
package main

import "core:fmt"
import "core:os"
import q "../../../quint-odin"
import s3 ".."

// replay_rows makes the call and returns the first field that differs, and where.
replay_rows :: proc(rows: []Row, mutation: Mutation) -> (field: string, at: int) {
	start := rows[0].cfg
	s := Server{rows = rows, mutation = mutation}
	cfg := s3.default_config()
	cfg.endpoint = "http://127.0.0.1:9"
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.credentials = {"EXAMPLE", "fixture-only", nil}
	cfg.retries = start.retries
	cfg.max_response_bytes = 1 // answers in memory only: a stream does not know this cap
	c: s3.Client
	if s3.client_init(&c, cfg, {user = &s, clock = clock, sleep = sleep, transport = transport}) != .None { return "client", 0 }
	defer s3.client_destroy(&c)

	opts := s3.Stream_Options{max_bytes = MAX_BYTES if mutation != .No_Max else 0}
	if start.kind == "range" { opts.range = s3.Range_Spec{kind = .Open, first = SIZE} }
	f: s3.Failure
	defer s3.failure_destroy(&f)
	r, e := s3.get_object_stream(&c, "example-bucket", "object", {user = &s, open = open, chunk = chunk}, opts, &f)
	defer s3.stream_result_destroy(&r, c.allocator)
	check_end(&s, &r, e, &f)
	if s.field != "" { return s.field, s.at }
	for row, i in rows { if i > s.at && row.act != "rest" { return "tries", i } }
	return "", 0
}

// check_end compares the finished call with the last state.
check_end :: proc(s: ^Server, r: ^s3.Stream_Result, e: s3.Error, f: ^s3.Failure) {
	end := s.rows[s.at]
	want := end
	switch end.phase {
	case "idle": // the client went on once and met a certificate error
		want.err, want.status, want.wait = "Tls_Validation", 0, 0
		want.tries += 1
	case "body":
		want.err = "Invalid_Response"
	}
	if s.ending != (end.phase != "done") || s.sends != want.tries { miss(s, "tries") }
	if s.slept != u64(want.wait) { miss(s, "wait") }
	got := "" if e == .None else fmt.tprint(e)
	switch {
	case got != want.err:
		miss(s, "err")
	case e == .None:
		if r.delivered != u64(end.n_heard * SIZE) { miss(s, "delivered") }
		compare_caller(s)
		if s.version == 0 || r.head.meta.etag != TAGS[s.version - 1] || !head_right(s, &r.head) { miss(s, "result") }
	case:
		if f.err != e { miss(s, "err") }
		if f.status != want.status { miss(s, "status") }
		if f.attempts != want.tries { miss(s, "tries") }
		if f.retries != max(want.tries - 1, 0) { miss(s, "retries") }
		if f.cancelled != want.cancelled { miss(s, "cancelled") }
		if f.delivered != u64(end.n_heard * SIZE) { miss(s, "delivered") }
		compare_caller(s)
		if r^ != {} { miss(s, "result") }
	}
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
		if !ok || (row.act == "init") != (i == 0) || (i > 0 && !follows(out[i - 1], row)) { return nil, "state", i }
		// A row outlives the trace: choice returned constants, so nothing is borrowed from it.
		out[i] = row
	}
	if out[0] != (Row{cfg = out[0].cfg, act = "init", phase = "idle"}) { return nil, "initial state", 0 }
	return out, "", 0
}

replay_trace :: proc(path: string, mutation := Mutation.None) -> (code: int, field: string, at: int, action: string) {
	rows, problem, bad := read_rows(path)
	if problem != "" { return 2, problem, bad, "decode" }
	field, at = replay_rows(rows, mutation)
	if field == "" { return 0, "", 0, "" }
	return 1, field, at, rows[at].act
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: stream-replay TRACE.itf.json...")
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
