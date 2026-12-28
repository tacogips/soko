#+build darwin
// Replays traces of ../specs/parallel.qnt twice: event by event on the scheduler ../parts, and
// as one real call of download_file_parallel with real threads and a scripted transport. The
// trace supplies the configuration and the events (`last`); every other value is compared with
// what the shipped code did.
//
// Exit status: 0 every trace agrees, 1 a mismatch, 2 usage, an invalid trace or no place to work.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:time"
import q "../../../quint-odin"
import s3 ".."
import "../../sigv4"
import "../parts"

LIMIT :: 5 * time.Second // for the next event; a right client needs milliseconds
SHORT_LIMIT :: 1 * time.Second // for the controls, some of which wait for it

CANCELLED :: Cause{err = "Invalid_Input", cancelled = true}

error_name :: proc(e: s3.Error) -> string {
	return "" if e == .None else fmt.tprint(e)
}

// Book is what the caller of `parts` would know: the pieces and the units that were written.
Book :: struct {
	s:              parts.State,
	held, finished: Parts,
	tries:          [MAX_PARTS]int,
	stage:          [MAX_UNITS]int,
	claimed:        int,
}

// claim asks for a part, as a free worker does.
claim :: proc(b: ^Book, total: u64) {
	next := b.s.next
	if !parts.advance(&b.s, total, .Claim, 0) || next >= MAX_PARTS { return }
	b.held += {int(next)}
	b.tries[next] += 1
}

// write puts the first n units of a piece where the piece says.
write :: proc(b: ^Book, p: parts.Part, n: u64) {
	for u in 0 ..< n {
		at := p.offset / UNIT + u
		if at < MAX_UNITS { b.stage[at] = int(p.first / UNIT + u) }
	}
}

check_book :: proc(b: Book, row: Row, span: parts.Span) -> string {
	received := 0
	for p in row.finished { received += units(row.cfg, p) * UNIT }
	switch {
	case b.s.stopped != row.stopped:
		return "stopped"
	case b.s.next != u64(row.given):
		return "given"
	case b.held != row.held, b.s.running != u64(card(row.held)):
		return "held"
	case b.finished != row.finished, b.s.finished != u64(card(row.finished)):
		return "finished"
	case b.s.received != u64(received):
		return "received"
	case b.claimed != row.claimed:
		return "claimed"
	case b.tries != row.tries:
		return "tries"
	case b.stage != row.stage:
		return "stage"
	}
	for p in row.held {
		first, last := range_of(row.cfg, p)
		want := parts.Part{u64(first), u64(last), u64(p * row.cfg.size * UNIT), u64(last - first + 1)}
		if parts.part(span, u64(p)) != want { return "bounds" }
	}
	// Whoever is free now gets a part only if one is left and nothing stopped the download.
	probe := b.s
	if parts.advance(&probe, parts.count(span), .Claim, 0) != (!row.stopped && row.given < count_parts(row.cfg)) { return "claim" }
	return ""
}

// replay_parts sends the events of each step to `parts`. It returns the first field that differs, and where.
replay_parts :: proc(rows: []Row, mutation: Mutation) -> (field: string, at: int) {
	c := rows[0].cfg
	span := parts.Span{u64(c.first * UNIT), u64(c.length * UNIT), u64(c.size * UNIT)}
	total := parts.count(span)
	if total != u64(count_parts(c)) { return "count", 0 }
	b: Book
	for &u in b.stage { u = NOTHING }
	for _ in 0 ..< c.workers { claim(&b, total) }
	for row, i in rows {
		piece := parts.part(span, u64(row.part))
		first_cause := false // the event stopped the download
		switch row.act {
		case "answer":
			temporary := row.kind == "busy" || row.kind == "cut"
			switch {
			case row.kind == "ok":
				write(&b, piece, piece.length / UNIT)
				bytes := piece.length - 1 if mutation == .Short_Finish else piece.length
				if !parts.advance(&b.s, total, .Finish, bytes) { return "finish", i }
				b.held -= {row.part}
				b.finished += {row.part}
				claim(&b, total)
			case temporary && b.tries[row.part] <= RETRIES:
				if row.kind == "cut" { write(&b, piece, 1) }
				b.tries[row.part] += 1
			case:
				if row.kind == "cut" { write(&b, piece, 1) }
				b.held -= {row.part}
				if mutation != .Drop_Fail { first_cause = parts.advance(&b.s, total, .Fail, 0) }
				if first_cause { b.claimed = int(b.s.next) }
			}
		case "late":
			b.held -= {row.part}
			first_cause = parts.advance(&b.s, total, .Fail, 0)
		case "cancel":
			first_cause = parts.advance(&b.s, total, .Stop, 0)
			if first_cause { b.claimed = int(b.s.next) }
		case "settle":
			whole := card(row.finished) == count_parts(c)
			if parts.complete(b.s, span) != (whole && !row.stopped) { return "complete", i }
		}
		if field = check_book(b, row, span); field != "" { return field, i }
		if first_cause != (i > 0 && row.stopped && !rows[i - 1].stopped) { return "cause", i }
	}
	return "", 0
}

digest_of :: proc(data: []u8) -> [64]u8 { return sigv4.digest_hex(sigv4.sha256(data)) }

// file_ok compares the destination with the units that the trace says.
file_ok :: proc(path: string, dest: [MAX_UNITS]int) -> bool {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil { return false }
	defer delete(data)
	if dest[0] == OLD { return string(data) == OLD_TEXT }
	n := 0
	for unit, i in dest {
		if unit < 0 { continue }
		if i != n || len(data) < (i + 1) * UNIT { return false }
		if mem.compare(data[i * UNIT:][:UNIT], object[unit * UNIT:][:UNIT]) != 0 { return false }
		n += 1
	}
	return len(data) == n * UNIT
}

// replay_call makes one call of download_file_parallel.
replay_call :: proc(rows: []Row, mutation: Mutation, limit: time.Duration) -> (field: string, at: int, broken: bool) {
	c := rows[0].cfg
	dir, de := os.make_directory_temp("", "parallel-replay-*", context.temp_allocator)
	if de != nil { return "directory", 0, true }
	defer os.remove_all(dir)
	s := Server{rows = rows, mutation = mutation, limit = limit, since = time.tick_now()}
	s.dest = strings.concatenate({dir, "/dest"}, context.temp_allocator)
	if os.write_entire_file(s.dest, OLD_TEXT) != nil { return "directory", 0, true }

	cfg := s3.default_config()
	cfg.endpoint = "http://127.0.0.1:9"
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.auth = .Anonymous
	cfg.retries = RETRIES
	// lifetime: the server and the allocator outlive the client, and the call joins its threads.
	locked: mem.Mutex_Allocator
	mem.mutex_allocator_init(&locked, context.allocator)
	hooks := s3.Hooks{user = &s, clock = clock, sleep = sleep, transport = transport}
	client: s3.Client
	if s3.client_init(&client, cfg, hooks, mem.mutex_allocator(&locked)) != .None { return "client", 0, true }
	defer s3.client_destroy(&client)

	opts := s3.Parallel_Options{
		part_size = u64(c.size * UNIT), parallel_above = 1, workers = c.workers, cancel = cancel, cancel_user = &s,
	}
	// The object ends after the range, or the range says where it ends.
	if c.ranged { opts.range = s3.Range_Spec{kind = .Closed, first = u64(c.first * UNIT), last = u64((c.first + c.length) * UNIT - 1)} }
	hex: [64]u8
	switch c.digest {
	case "right": hex = digest_of(object[c.first * UNIT:][:c.length * UNIT])
	case "wrong": hex = digest_of(object[:c.length * UNIT]) // of other bytes: the range does not begin at 0
	}
	if c.digest != "none" { opts.expected_sha256 = string(hex[:]) }

	fail: s3.Failure
	defer s3.failure_destroy(&fail)
	r, err := s3.download_file_parallel(&client, "example-bucket", "book", s.dest, opts, &fail)
	defer s3.parallel_result_destroy(&r, client.allocator)
	// Every worker has been joined: the server belongs to this thread again.
	if s.field != "" { return s.field, s.bad_at, false }

	events := 0 // the state after the last event of the server
	for row, i in rows { if row.act == "answer" || row.act == "late" || row.act == "cancel" { events = i } }
	end := rows[len(rows) - 1]
	want := end.cause
	if end.phase == "running" && !end.stopped { want = CANCELLED } // the caller cancelled at the end of the trace
	infos, re := os.read_directory_by_path(dir, -1, context.temp_allocator)
	if re != nil { return "directory", 0, true }
	good := err == .None
	whole := s3.Parallel_Result{downloaded = u64(c.length * UNIT), parts = u64(count_parts(c)), verified = c.digest != "none"} if good else {}
	switch {
	case error_name(err) != want.err, fail.err != err:
		return "error", s.at, false
	case s.at != events:
		return "events", s.at, false
	case fail.part_number != u64(want.part):
		return "part", s.at, false
	case fail.attempts != want.attempts:
		return "attempts", s.at, false
	case fail.cancelled != want.cancelled:
		return "cancelled", s.at, false
	case fail.digest_mismatch != want.mismatch:
		return "mismatch", s.at, false
	case s.sent != end.tries:
		return "tries", s.at, false
	case !file_ok(s.dest, end.dest):
		return "dest", s.at, false
	case r.downloaded != whole.downloaded, r.parts != whole.parts, r.verified != whole.verified, r.durable:
		return "result", s.at, false
	case r.meta.length != (u64(c.total * UNIT) if good else 0):
		return "result", s.at, false
	case len(infos) != 1:
		return "stage", s.at, false
	}
	return "", 0, false
}

replay_rows :: proc(rows: []Row, mutation: Mutation) -> (code: int, field: string, at: int) {
	broken: bool
	field, at = replay_parts(rows, mutation)
	if field == "" { field, at, broken = replay_call(rows, mutation, LIMIT if mutation == .None else SHORT_LIMIT) }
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
		if !ok || (row.act == "init") != (i == 0) || (i > 0 && !follows(out[i - 1], row)) { return nil, "state", i }
		// A row outlives the trace: choice returned constants, so nothing is borrowed from it.
		out[i] = row
	}
	first := out[0]
	if first.phase != "running" || first.stopped || first.finished != {} || first.dest != OLD { return nil, "initial state", 0 }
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
		fmt.eprintln("usage: parallel-replay TRACE.itf.json...")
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
