#+build darwin
// Replays traces of ../specs/bytes.qnt on the real client. One trace is one call of upload_bytes
// with real threads and a scripted clock, sleep and transport. The trace supplies the configuration
// and the events (`last`); every other value is compared with what the shipped code did.
//
// Exit status: 0 every trace agrees, 1 a mismatch, 2 usage or an invalid trace.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:sync"
import "core:time"
import q "../../../quint-odin"
import s3 ".."

LIMIT :: 30 * time.Second // for the next event; it counts only when something is wrong

// SHA-256 of memory and of its first UNIT + 1 bytes, made by Python from the formula in server.odin.
DIGEST_OF_3 :: "9788daf5bf5457a4522039dc33d23567cb5316390aa2c1fca8682229f293eb7a"
DIGEST_OF_2 :: "056d128a7c490b318015c637ac4b47a5cfa8e4abbe146fb9eb200ff9a484c718"

// replay_rows makes the call and returns the first field that differs, and where.
replay_rows :: proc(rows: []Row, mutation: Mutation, limit := LIMIT) -> (field: string, at: int) {
	c := rows[0].cfg
	locked: mem.Mutex_Allocator
	mem.mutex_allocator_init(&locked, context.allocator)
	s := Server{
		rows = rows, mutation = mutation, limit = limit, data = memory[:(c.parts - 1) * UNIT + 1],
		caller = sync.current_thread_id(), allocator = mem.mutex_allocator(&locked), since = time.tick_now(),
		stored = NOTHING, made = NOTHING, object = "theirs" if c.old else "absent", open = true,
	}
	cfg := s3.default_config()
	cfg.endpoint = "http://127.0.0.1:9"
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.credentials = {"EXAMPLE", "fixture-only", nil}
	cfg.retries = RETRIES
	// lifetime: the server and the allocator outlive the client, and the call joins its threads.
	hooks := s3.Hooks{user = &s, clock = clock, sleep = sleep, transport = transport}
	client: s3.Client
	if s3.client_init(&client, cfg, hooks, {watch, &s}) != .None { return "client", 0 }
	defer s3.client_destroy(&client)

	opts := s3.Upload_Options{
		part_size = UNIT, multipart_threshold = 0, concurrency = c.workers, create_only = c.only,
		progress = progress, progress_user = &s,
	}
	// Without a cancel hook the client waits without a time limit, so most traces go without one.
	for row in rows { if row.act == "cancel" { opts.cancel, opts.cancel_user = cancel, &s } }
	put, f := s3.upload_bytes(&client, "example-bucket", "object", s.data, opts)
	defer s3.put_result_destroy(&put, client.allocator)
	// Every worker has been joined: the server belongs to this thread again.
	if s.field != "" { return s.field, s.bad_at }
	for row, i in rows { if i > s.at && row.act != "rest" { return "request", i } }
	return compare_end(&s, put, f), s.at
}

compare_end :: proc(s: ^Server, put: s3.Put_Result, f: s3.Upload_Failure) -> string {
	end := s.rows[s.at]
	c := end.cfg
	if s.waiting != {} { return "held" }
	if s.tries != end.tries { return "tries" }
	if s.object != end.object { return "object" }
	if s.heard != bytes_of(c, end.told) { return "told" }
	if f.err == .None {
		if end.phase != "done" || end.err != "" { return "err" }
		if end.effect != "Committed" { return "effect" }
		if end.abort != "Unneeded" { return "abort" }
		if end.refused { return "refused" }
		if end.cancelled { return "cancelled" }
		if end.part != 0 { return "part" }
		if f != {} || put.size != u64(len(s.data)) || !put.has_etag || put.etag != "made" { return "result" }
		digest := put.sha256
		return "" if string(digest[:]) == (DIGEST_OF_3 if c.parts == 3 else DIGEST_OF_2) else "digest"
	}
	if put != {} { return "result" }
	if end.phase == "running" && !end.stopped {
		// The trace ended here: stop() was the answer to a waiting part or to the completion.
		if f.err != .Tls_Validation || f.effect != .None || f.cancelled { return "err" }
		waited := int(f.part_number) - 1 in end.held if f.part_number > 0 else end.held == {}
		return "" if waited else "part"
	}
	if error_name(f.err) != end.err { return "err" }
	if int(f.part_number) != end.part { return "part" }
	if f.cancelled != end.cancelled { return "cancelled" }
	if f.refusal != (.Exists if end.refused else .None) { return "refused" }
	if error_name(f.effect) != end.effect { return "effect" }
	if end.part > 0 && (f.attempts != end.tries[end.part - 1] || f.stage != .Part) { return "attempts" }
	if end.phase == "done" {
		if error_name(f.abort) != end.abort { return "abort" }
		if f.cleanup_failed != (end.abort == "Failed") { return "cleanup" }
	}
	return ""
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
	if out[0] != first_row(out[0].cfg) { return nil, "initial state", 0 }
	return out, "", 0
}

replay_trace :: proc(path: string, mutation := Mutation.None, limit := LIMIT) -> (code: int, field: string, at: int, action: string) {
	rows, problem, bad := read_rows(path)
	if problem != "" { return 2, problem, bad, "decode" }
	field, at = replay_rows(rows, mutation, limit)
	return 0 if field == "" else 1, field, at, rows[at].act
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: bytes-replay TRACE.itf.json...")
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
