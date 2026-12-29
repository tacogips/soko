// Replays traces of ../specs/reader.qnt on the real pinned reader. One trace is the life of one
// reader with a scripted clock, sleep and transport. The trace supplies what the world does and
// which calls are made (`last`); every other value is compared with what the reader did. The calls and
// their requests are a table of the runner, and a trace that states others is refused.
//
// Exit status: 0 every trace agrees, 1 a mismatch, 2 usage or an invalid trace.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../quint-odin"
import s3 ".."

error_name :: proc(e: s3.Error) -> string {
	return "" if e == .None else fmt.tprint(e)
}

// replay_rows opens the reader, makes the calls and returns the first field that differs, and where.
replay_rows :: proc(rows: []Row, mutation: Mutation) -> (field: string, at: int) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	s := Server{rows = rows, mutation = mutation, version = 1}
	cfg := s3.default_config()
	cfg.endpoint = "http://127.0.0.1:9"
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.credentials = {"EXAMPLE", "fixture-only", nil}
	cfg.retries = RETRIES
	cfg.max_response_bytes = 1 // answers in memory only: the reader does not know this cap
	c: s3.Client
	if s3.client_init(&c, cfg, {user = &s, clock = clock, sleep = sleep, transport = transport}, mem.tracking_allocator(&track)) != .None {
		return "client", 0
	}
	defer s3.client_destroy(&c)
	of_client := len(track.allocation_map)

	r: s3.Reader
	life(&s, &r, &c)
	s3.reader_close(&r)
	if len(track.allocation_map) != of_client || len(track.bad_free_array) != 0 { miss(&s, "memory") }
	return s.field, s.at if s.field != "" else 0
}

life :: proc(s: ^Server, r: ^s3.Reader, c: ^s3.Client) {
	for s.at + 1 < len(s.rows) && s.field == "" {
		s.at += 1
		row := s.rows[s.at]
		switch row.act {
		case "open":
			open(s, r, c)
		case "call":
			call(s, r, c)
		case "replace":
			replace(s)
		case "rest":
			// The reader did not open, so it must refuse and send nothing.
			f: s3.Failure
			defer s3.failure_destroy(&f)
			_, e := s3.read_range(r, 0, 1, &f)
			if e != .Invalid_Input || f.err != e { miss(s, "closed") }
		}
		if s.version != s.rows[s.at].now && s.mutation != .Never_Replaced { miss(s, "now") }
	}
}

open :: proc(s: ^Server, r: ^s3.Reader, c: ^s3.Client) {
	row := s.rows[s.at]
	// A unit is 7 bytes, so these are the limits of the model: gap 1, span 6, extra 1.
	o := s3.Reader_Options{gap = UNIT, max_span = 6 * UNIT, max_extra = UNIT, workers = 1}
	if s.mutation == .Wide_Limits { o.max_span, o.max_extra = 7 * UNIT, 2 * UNIT }
	f: s3.Failure
	defer s3.failure_destroy(&f)
	e := s3.reader_open(r, c, "example-bucket", "object", o, &f)
	if error_name(e) != row.err || f.err != e { miss(s, "err") }
	if s.heads != 1 || e != .None && (f.attempts != 1 || f.operation != .Head_Object) { miss(s, "head") }
	if (e == .None) != (row.phase == "idle") { miss(s, "phase") }
	if e != .None { return }
	if r.size != SIZE * UNIT || row.pinned == 0 || r.if_match != TAGS[row.pinned - 1] { miss(s, "pinned") }
	check_tail(s, r)
}

// call makes one call and gives the transport the events of the trace up to its end.
call :: proc(s: ^Server, r: ^s3.Reader, c: ^s3.Client) {
	a := ASKS[s.rows[s.at].ask]
	s.sent, s.slept = 0, 0
	f: s3.Failure
	defer s3.failure_destroy(&f)
	e: s3.Error
	switch {
	case a.tail:
		view, te := s3.prefetch_tail(r, u64(a.wants[0].len * UNIT), &f)
		e = te
		if te != .None && view != nil { miss(s, "out") }
		check_call(s, e, &f, {view})
	case a.one && s.mutation != .Batch_Only:
		data, oe := s3.read_range(r, u64(a.wants[0].at * UNIT), u64(a.wants[0].len * UNIT), &f)
		defer delete(data, c.allocator)
		e = oe
		if oe != .None && data != nil { miss(s, "out") }
		check_call(s, e, &f, {data})
	case:
		wants: [MAX_WANTS]s3.Read_Range
		for w, i in a.wants { wants[i] = {offset = u64(w.at * UNIT), length = u64(w.len * UNIT)} }
		answer, be := s3.read_ranges(r, wants[:a.n], &f)
		defer s3.ranges_destroy(&answer)
		e = be
		if be != .None && (answer.data != nil || answer.answers != nil) { miss(s, "out") }
		check_call(s, e, &f, answer.data)
	}
	check_tail(s, r)
}

// check_call compares the finished call with the last state.
check_call :: proc(s: ^Server, e: s3.Error, f: ^s3.Failure, data: [][]u8) {
	end := s.rows[s.at]
	want := end.err
	if s.ending { want = "Tls_Validation" } // the reader sent one request more than the trace answers
	if s.ending != (end.phase == "running") || s.sent != end.sent { miss(s, "sent") }
	if error_name(e) != want || f.err != e { miss(s, "err") }
	if s.slept != 0 { miss(s, "wait") }
	if e == .None {
		if len(data) != end.n_out { miss(s, "out") }
		for d, i in data { if i < end.n_out && !same_units(d, end.out[i]) { miss(s, "out") } }
		return
	}
	if end.n_out != 0 { miss(s, "out") }
	if f.attempts != end.tries || f.retries != end.tries - 1 { miss(s, "tries") }
	if f.part_number != u64(end.n_got + 1) || f.operation != .Get_Object { miss(s, "part") }
}

// check_tail compares the kept tail. The public way to see it is a prefetch of the same length, which
// must send nothing.
check_tail :: proc(s: ^Server, r: ^s3.Reader) {
	end := s.rows[s.at]
	if len(r.tail) != end.kept.len * UNIT { miss(s, "kept") }
	if s.field != "" { return }
	before := s.sent
	view, e := s3.prefetch_tail(r, u64(end.kept.len * UNIT))
	if s.sent != before || e != .None || !same_units(view, end.bytes) { miss(s, "kept") }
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
	NOTHING :: Span{SIZE, 0}
	if out[0] != (Row{now = 1, kept = NOTHING, had = NOTHING, ask = -1, phase = "closed", act = "init"}) { return nil, "initial state", 0 }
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
		fmt.eprintln("usage: reader-replay TRACE.itf.json...")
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
