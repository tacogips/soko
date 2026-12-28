#+build darwin
// Replays traces of ../specs/restart.qnt as real calls of download_file and
// download_file_parallel. The trace supplies the configuration and the events (`last`); every
// other value is compared with what the shipped code did. Each trace runs twice, with and
// without failure details, because the decision to begin again must not depend on them.
//
// Exit status: 0 every trace agrees, 1 a mismatch, 2 usage, an invalid trace or no place to work.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import q "../../../quint-odin"
import s3 ".."

error_name :: proc(e: s3.Error) -> string {
	return "" if e == .None else fmt.tprint(e)
}

// Report holds what both calls tell the caller. meta is owned by the client allocator.
Report :: struct {
	meta:              s3.Object_Meta,
	downloaded, parts: u64,
	restarts:          int,
}

download :: proc(client: ^s3.Client, c: Config, restarts: int, dest: string, fail: ^s3.Failure) -> (Report, s3.Error) {
	range: Maybe(s3.Range_Spec)
	if c.first > 0 { range = s3.Range_Spec{kind = .Open, first = u64(c.first * UNIT)} }
	if c.how == "file" {
		r, e := s3.download_file(client, "example-bucket", "book", dest, {range = range, restarts = restarts}, fail)
		return {r.meta, r.downloaded, 0, r.restarts}, e
	}
	opts := s3.Parallel_Options{part_size = SIZE * UNIT, parallel_above = 1, workers = 1, range = range, restarts = restarts}
	r, e := s3.download_file_parallel(client, "example-bucket", "book", dest, opts, fail)
	return {r.meta, r.downloaded, r.parts, r.restarts}, e
}

// replay_call makes one call. It returns the first field that differs, and where.
replay_call :: proc(rows: []Row, mutation: Mutation, details: bool) -> (field: string, at: int, broken: bool) {
	c := rows[0].cfg
	dir, de := os.make_directory_temp("", "restart-replay-*", context.temp_allocator)
	if de != nil { return "directory", 0, true }
	defer os.remove_all(dir)
	s := Server{rows = rows, mutation = mutation, version = rows[0].server, pinned = NOTHING}
	s.dest = strings.concatenate({dir, "/dest"}, context.temp_allocator)
	if os.write_entire_file(s.dest, OLD_TEXT) != nil { return "directory", 0, true }

	cfg := s3.default_config()
	cfg.endpoint = "http://127.0.0.1:9"
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.auth = .Anonymous
	cfg.retries = RETRIES
	// lifetime: the server, the fault and the allocator outlive the client, and the call joins its threads.
	locked: mem.Mutex_Allocator
	mem.mutex_allocator_init(&locked, context.allocator)
	hooks := s3.Hooks{user = &s, clock = clock, sleep = sleep, transport = transport}
	client: s3.Client
	if s3.client_init(&client, cfg, hooks, mem.mutex_allocator(&locked)) != .None { return "client", 0, true }
	defer s3.client_destroy(&client)
	fault := s3.Stage_Fault{deny_cleanup = c.jammed && mutation != .Clean, on_stage = on_stage, user = &s}
	client.stage_fault = &fault

	restarts := c.restarts
	#partial switch mutation {
	case .One_Less: restarts -= 1
	case .One_More: restarts += 1
	}
	fail: s3.Failure
	defer s3.failure_destroy(&fail)
	r, err := download(&client, c, restarts, s.dest, &fail if details else nil)
	defer s3.object_meta_destroy(&r.meta, client.allocator)
	if s.field != "" { return s.field, s.bad_at, false }

	end := rows[len(rows) - 1]
	want := end.cause
	if s.ending { // the server refused the request that followed the trace
		get := end.phase == "get"
		want = {err = "Tls_Validation", part = end.piece + 1 if get && cut_up(c, end.pinned) else 0, dirty = get && c.jammed}
	}
	events := 0 // the state after the last event of the server
	for row, i in rows { if row.act != "init" && row.act != "rest" { events = i } }
	infos, re := os.read_directory_by_path(dir, -1, context.temp_allocator)
	if re != nil { return "directory", 0, true }
	good := err == .None
	reported := r.restarts if good else fail.restarts
	switch {
	case error_name(err) != want.err:
		return "error", s.at, false
	case s.at != events:
		return "events", s.at, false
	case s.heads != end.heads:
		return "heads", s.at, false
	case !file_ok(s.dest, end.dest):
		return "dest", s.at, false
	case len(infos) != (2 if want.dirty else 1):
		return "files", s.at, false
	}
	if details || good { // else nobody was told
		if reported != end.used { return "used", s.at, false }
		if c.restarts - reported != end.left { return "left", s.at, false }
	}
	if good {
		v := end.pinned
		parts := u64(count_pieces(c, v)) if cut_up(c, v) else 0
		if r.meta.length != u64(LENGTHS[v] * UNIT) || r.meta.etag != strings.trim(TAGS[v], "\"") ||
		   r.downloaded != u64(wanted(c, v) * UNIT) || r.parts != parts { return "result", s.at, false }
	} else {
		if r != {} { return "result", s.at, false }
		if details && fail.err != err { return "error", s.at, false }
		if details && fail.part_number != u64(want.part) { return "part", s.at, false }
		if details && fail.cleanup_failed != want.dirty { return "dirty", s.at, false }
	}
	return "", 0, false
}

replay_rows :: proc(rows: []Row, mutation: Mutation) -> (code: int, field: string, at: int) {
	for details in ([2]bool{true, false}) {
		broken: bool
		field, at, broken = replay_call(rows, mutation, details)
		if broken { return 2, field, at }
		if field != "" { return 1, field, at }
	}
	return 0, "", 0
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
	first := Row{cfg = out[0].cfg, pinned = NOTHING, stage = NOTHING, dest = OLD, left = out[0].cfg.restarts, phase = "head", act = "init"}
	if out[0] != first { return nil, "initial state", 0 }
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
		fmt.eprintln("usage: restart-replay TRACE.itf.json...")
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
