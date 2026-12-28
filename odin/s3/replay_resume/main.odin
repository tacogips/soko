#+build darwin
// Replays traces of ../specs/resume.qnt: for each `call` one real download_file_parallel with
// `resume`, all for one destination in one directory. The trace supplies the events (`last`); every
// other value is compared with what the shipped code did.
//
// Exit status: 0 every trace agrees, 1 a mismatch, 2 usage, an invalid trace or no place to work.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import posix "core:sys/posix"
import q "../../../quint-odin"
import "../../sigv4"
import s3 ".."

OLD_TEXT :: "old"
DATA :: ".soko-s3-part-92719fe0cf8cd51592af31ee8a5736d7" // for a destination called book
TABLE :: DATA + ".table"
ENTRY :: 32

Paths :: struct {
	dir, dest, data, table: string,
}

// bump changes one byte of a file for good: a second damage does not undo the first one.
bump :: proc(path: string, offset: int) -> bool {
	fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.RDWR, .CLOEXEC})
	if fd < 0 { return false }
	b: u8 // zero beyond the end of the file
	ok := posix.pread(fd, &b, 1, posix.off_t(offset)) >= 0
	b += 1
	ok &&= posix.pwrite(fd, &b, 1, posix.off_t(offset)) == 1
	return posix.close(fd) == .OK && ok
}

// damage hits the second half of a part, which a cut answer does not write again.
damage :: proc(paths: Paths, part: int, data: bool) -> bool {
	if data { return bump(paths.data, part * UNIT + UNIT / 2 + 100) }
	return bump(paths.table, part * ENTRY + ENTRY / 2)
}

// dest_ok compares the destination with the units that the trace says.
dest_ok :: proc(path: string, want: [PARTS]int) -> bool {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil { return false }
	defer delete(data)
	if want[0] == OLD { return want == OLD && string(data) == OLD_TEXT }
	n := 0
	for mark, i in want {
		if mark < 0 { continue }
		if i != n || len(data) < (i + 1) * UNIT || string(data[i * UNIT:][:UNIT]) != string(unit_bytes(mark)) { return false }
		n += 1
	}
	return len(data) == n * UNIT
}

// disk_field compares the files beside the destination. TORN claims nothing: whether a part is
// used again is seen in the requests.
disk_field :: proc(paths: Paths, row: Row) -> string {
	units := 0
	tabled := false
	for mark, p in row.data {
		if mark != NOTHING { units = p + 1 }
		tabled ||= row.table[p] != NO_ENTRY
	}
	infos, re := os.read_directory_by_path(paths.dir, -1, context.temp_allocator)
	if re != nil { return "files" }
	count := 1
	if units > 0 { count += 1 }
	if units > 0 || tabled { count += 1 }
	if len(infos) != count || os.exists(paths.data) != (units > 0) || os.exists(paths.table) != (units > 0 || tabled) { return "files" }
	if units == 0 { return "" }
	data, err := os.read_entire_file(paths.data, context.allocator)
	if err != nil { return "data" }
	defer delete(data)
	if len(data) != units * UNIT { return "data" }
	for mark, p in row.data {
		if mark >= 0 && string(data[p * UNIT:][:UNIT]) != string(unit_bytes(mark)) { return "data" }
	}
	return ""
}

// end_of finds the state in which the call that has returned must have ended.
end_of :: proc(s: ^Server) -> (end: Row, field: string) {
	if s.field == "" && s.rows[s.at].phase == "running" && !s.ending { take_changes(s) }
	row := s.rows[s.at]
	switch {
	case s.field != "": return row, s.field
	case row.phase == "idle": return row, "" // an answer or `die` ended it
	case s.ending: // the server refused the request that followed the trace
		row.phase, row.err = "idle", "dead"
		return row, ""
	case row.at != parts_of(s.name): return row, "request" // the trace expects one more
	case s.at + 1 < len(s.rows):
		if s.rows[s.at + 1].last.act != "settle" { return row, "request" }
		s.at += 1
		return s.rows[s.at], ""
	}
	// The trace stops before the publication, which was not kept from happening.
	row.phase, row.data, row.table = "idle", NOTHING, NO_ENTRY
	if row.digest == "wrong" { row.err = "Invalid_Response" } else {
		row.shown, row.dest = s.name, NOTHING
		for p in 0 ..< parts_of(s.name) { row.dest[p] = s.name + p }
	}
	return row, ""
}

// settling looks ahead: the hook has to be set before the call begins.
settling :: proc(rows: []Row) -> string {
	for row, i in rows {
		if i > 0 && row.last.act == "call" { break }
		if row.last.act == "settle" { return row.last.kind }
	}
	return ""
}

// replay_call makes the call of s.rows[s.at] and compares what it reports.
replay_call :: proc(s: ^Server, client: ^s3.Client, fault: ^s3.Stage_Fault, paths: Paths) -> string {
	s.name, s.heads, s.got, s.ending = s.rows[s.at].name, 0, {}, false
	version, first, count := s.name / MARK, s.name % MARK, parts_of(s.name)
	kind := settling(s.rows[s.at:]) if s.mutation != .No_Deny else ""
	fault^ = {deny_cleanup = kind == "left", point = .Rename if kind == "fault" else .None, remaining = 1}
	whole := objects[version][first * UNIT:LENGTHS[version] * UNIT]
	if s.rows[s.at].digest == "wrong" { whole = whole[1:] }
	hex := sigv4.digest_hex(sigv4.sha256(whole))
	opts := s3.Parallel_Options{part_size = UNIT, workers = 1, resume = true, expected_sha256 = string(hex[:])}
	if first > 0 { opts.range = s3.Range_Spec{kind = .Open, first = u64(first * UNIT)} }
	fail: s3.Failure
	defer s3.failure_destroy(&fail)
	r, err := s3.download_file_parallel(client, "example-bucket", "book", paths.dest, opts, &fail)
	defer s3.object_meta_destroy(&r.meta, client.allocator)

	end, field := end_of(s)
	if field != "" { return field }
	want: string
	switch end.err {
	case "": want = "None"
	case "dead": want = "Tls_Validation"
	case: want = end.err
	}
	if fmt.tprint(err) != want { return "error" }
	if end.gets != s.got { return "gets" }
	kept := 0
	for k in end.kept { kept += 1 if k else 0 }
	if err == .None {
		if end.shown != s.name || r.meta.length != u64(LENGTHS[version] * UNIT) || r.meta.etag != strings.trim(tag_of(s, version), "\"") ||
		   r.downloaded != u64(count * UNIT) || r.parts != u64(count) || !r.verified || r.restarts != 0 { return "result" }
		if r.reused != u64(kept * UNIT) { return "reused" }
		if r.leftover != (end.last.act == "settle" && end.last.kind == "left") { return "leftover" }
	} else {
		mismatch := end.err == "Invalid_Response"
		if r != {} || fail.err != err || fail.cleanup_failed || fail.published || fail.cancelled { return "result" }
		if fail.part_number != u64(end.at + 1 if end.at < count else 0) { return "part" }
		if fail.digest_mismatch != mismatch { return "mismatch" }
		if fail.resumable == mismatch { return "resumable" }
	}
	if !dest_ok(paths.dest, end.dest) { return "dest" }
	return disk_field(paths, end)
}

// replay_rows returns the first field that differs, and where.
replay_rows :: proc(rows: []Row, mutation: Mutation) -> (code: int, field: string, at: int) {
	dir, de := os.make_directory_temp("", "resume-replay-*", context.temp_allocator)
	if de != nil { return 2, "directory", 0 }
	defer os.remove_all(dir)
	paths := Paths{dir = dir}
	paths.dest = strings.concatenate({dir, "/book"}, context.temp_allocator)
	paths.data = strings.concatenate({dir, "/" + DATA}, context.temp_allocator)
	paths.table = strings.concatenate({dir, "/" + TABLE}, context.temp_allocator)
	if os.write_entire_file(paths.dest, OLD_TEXT) != nil { return 2, "directory", 0 }

	cfg := s3.default_config()
	cfg.endpoint = "http://127.0.0.1:9"
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.auth = .Anonymous
	cfg.retries = 0
	// lifetime: the server, the fault and the allocator outlive the client, and each call joins its thread.
	s := Server{rows = rows, mutation = mutation, version = rows[0].server}
	locked: mem.Mutex_Allocator
	mem.mutex_allocator_init(&locked, context.allocator)
	client: s3.Client
	hooks := s3.Hooks{user = &s, clock = clock, sleep = sleep, transport = transport}
	if s3.client_init(&client, cfg, hooks, mem.mutex_allocator(&locked)) != .None { return 2, "client", 0 }
	defer s3.client_destroy(&client)
	fault: s3.Stage_Fault
	client.stage_fault = &fault

	for s.at + 1 < len(rows) {
		s.at += 1
		row := rows[s.at]
		switch row.last.act {
		case "change": s.version = row.server
		case "lose":
			if mutation != .No_Damage && !damage(paths, row.last.part, row.last.data) { return 1, "files", s.at }
		case "call":
			if row.calls > 1 {
				#partial switch mutation {
				case .More_Damage: damage(paths, 0, true)
				case .Wipe: os.remove(paths.data); os.remove(paths.table)
				}
			}
			field = replay_call(&s, &client, &fault, paths)
			if field != "" { return 1, field, s.at if s.field == "" else s.bad_at }
			continue // compared, and the trace may have stopped inside
		case "rest":
		case: return 1, "request", s.at // an answer to a call that has ended
		}
		if field = disk_field(paths, row); field != "" { return 1, field, s.at }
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
		if !ok || (row.last.act == "init") != (i == 0) || (i > 0 && !follows(out[i - 1], row)) { return nil, "state", i }
		// A row outlives the trace: choice returned constants, so nothing is borrowed from it.
		out[i] = row
	}
	first := Row{data = NOTHING, table = NO_ENTRY, phase = "idle", name = OLD, digest = "right", dest = OLD, shown = OLD, last = {act = "init"}}
	if out[0] != first { return nil, "initial state", 0 }
	return out, "", 0
}

replay_trace :: proc(path: string, mutation := Mutation.None) -> (code: int, field: string, at: int, action: string) {
	rows, problem, bad := read_rows(path)
	if problem != "" { return 2, problem, bad, "decode" }
	code, field, at = replay_rows(rows, mutation)
	return code, field, at, rows[at].last.act
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: resume-replay TRACE.itf.json...")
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
