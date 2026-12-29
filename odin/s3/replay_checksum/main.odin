#+build darwin
// Replays traces of ../specs/checksum.qnt as real calls of get_object_bytes, download_file and
// download_file_parallel. The trace supplies the configuration and the events (`last`); every other
// value is compared with what the shipped code did. The hashes of the objects are constants that Python
// made. Each trace runs twice, with and without failure details.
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

// Report holds what the three calls tell the caller, owned by the client allocator.
Report :: struct {
	meta:     s3.Object_Meta,
	data:     []u8, // only of get_object_bytes
	checksum: s3.Checksum_Seen,
	restarts: int,
}

fetch :: proc(client: ^s3.Client, c: Config, on: bool, dest: string, fail: ^s3.Failure) -> (Report, s3.Error) {
	range: Maybe(s3.Range_Spec)
	if c.ask == "range" { range = s3.Range_Spec{kind = .Open, first = UNIT} }
	switch c.how {
	case "bytes":
		r, e := s3.get_object_bytes(client, "example-bucket", "book", {range = range, checksum = on}, fail)
		return {r.meta, r.data, r.checksum, 0}, e
	case "file":
		r, e := s3.download_file(client, "example-bucket", "book", dest, {range = range, restarts = c.restarts, checksum = on}, fail)
		return {r.meta, nil, r.checksum, r.restarts}, e
	}
	opts := s3.Parallel_Options{part_size = UNIT, parallel_above = 1, workers = 1, range = range, restarts = c.restarts, checksum = on}
	r, e := s3.download_file_parallel(client, "example-bucket", "book", dest, opts, fail)
	return {r.meta, nil, r.checksum, r.restarts}, e
}

// replay_call makes one call. It returns the first field that differs, and where.
replay_call :: proc(rows: []Row, mutation: Mutation, details: bool, allocator: mem.Allocator) -> (field: string, at: int, broken: bool) {
	c := rows[0].cfg
	dir, de := os.make_directory_temp("", "checksum-replay-*", context.temp_allocator)
	if de != nil { return "directory", 0, true }
	defer os.remove_all(dir)
	s := Server{rows = rows, mutation = mutation, pinned = NOTHING}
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
	hooks := s3.Hooks{user = &s, clock = clock, sleep = sleep, transport = transport}
	client: s3.Client
	if s3.client_init(&client, cfg, hooks, allocator) != .None { return "client", 0, true }
	defer s3.client_destroy(&client)

	on := c.ask != "off" // with a range the option is set too, and must do nothing
	#partial switch mutation {
	case .Ask: on = true
	case .Do_Not_Ask: on = false
	}
	fail: s3.Failure
	defer s3.failure_destroy(&fail)
	r, err := fetch(&client, c, on, s.dest, &fail if details else nil)
	defer {
		s3.object_meta_destroy(&r.meta, client.allocator)
		delete(r.data, client.allocator)
	}
	if s.field != "" { return s.field, s.bad_at, false }

	end := rows[len(rows) - 1]
	want := end.out
	if s.ending { want = {err = "Tls_Validation"} } // the server refused the request that followed the trace
	events := 0 // the state after the last event of the server
	for row, i in rows { if row.act != "init" && row.act != "rest" { events = i } }
	infos, re := os.read_directory_by_path(dir, -1, context.temp_allocator)
	if re != nil { return "directory", 0, true }
	good := err == .None
	switch {
	case error_name(err) != want.err: return "err", s.at, false
	case s.at != events: return "events", s.at, false
	case len(infos) != 1: return "files", s.at, false
	case c.how != "bytes" && !file_ok(s.dest, end.dest): return "dest", s.at, false
	case c.how == "bytes" && !file_ok(s.dest, {1, {0 = OLD}}): return "dest", s.at, false
	case c.how == "bytes" && (r.data != nil if is_old(end.dest) else !text_is(r.data, end.dest)): return "dest", s.at, false
	}
	if good {
		if fmt.tprint(r.checksum) != want.seen { return "seen", s.at, false }
		if want.differs { return "differs", s.at, false }
		if r.meta.length != u64(UNIT if c.how == "bytes" && c.ask == "range" else UNITS * UNIT) || r.meta.etag != strings.trim(TAGS[end.pinned], "\"") {
			return "result", s.at, false
		}
	} else {
		if r.meta != {} || r.checksum != .Not_Checked || r.restarts != 0 { return "result", s.at, false }
		if want.seen != "" { return "seen", s.at, false }
		if details && fail.err != err { return "err", s.at, false }
		if details && fail.digest_mismatch != want.differs { return "differs", s.at, false }
		if details && fail.cleanup_failed { return "files", s.at, false }
	}
	if details || good { // else nobody was told
		if c.restarts - (r.restarts if good else fail.restarts) != end.left { return "left", s.at, false }
	}
	return "", 0, false
}

replay_rows :: proc(rows: []Row, mutation: Mutation) -> (code: int, field: string, at: int) {
	for details in ([2]bool{true, false}) {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator) // it has a lock of its own
		defer mem.tracking_allocator_destroy(&track)
		broken: bool
		field, at, broken = replay_call(rows, mutation, details, mem.tracking_allocator(&track))
		if broken { return 2, field, at }
		if field != "" { return 1, field, at }
		if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 { return 1, "memory", len(rows) - 1 }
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
	if out[0] != first_row(out[0].cfg) { return nil, "initial state", 0 }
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
		fmt.eprintln("usage: checksum-replay TRACE.itf.json...")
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
