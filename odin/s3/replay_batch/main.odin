// Replays traces of ../specs/batch.qnt on the real client. One trace is one call of
// delete_objects for the keys a and b with a scripted clock, sleep and transport. The trace
// supplies the retries, the objects and the fate of each exchange; the runner's own server
// reads the keys from the request that the client sent.
//
// Exit status: 0 every trace agrees, 1 a mismatch, 2 usage or an invalid trace.
package main

import "core:fmt"
import "core:os"
import q "../../../quint-odin"
import s3 ".."

clock :: proc(_: rawptr) -> (i64, bool) { return 1767225600, true }
sleep :: proc(_: rawptr, _: u64) {}

// replay_rows makes the call and returns the first field that differs, and where.
replay_rows :: proc(rows: []Row, mutation: Mutation) -> (field: string, at: int) {
	start := rows[0]
	s := Server{rows = rows, mutation = mutation, present = start.cfg.old}

	cfg := s3.default_config()
	cfg.endpoint = "http://127.0.0.1:9"
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.credentials = {"EXAMPLE", "fixture-only", nil}
	cfg.retries = start.cfg.retries
	if mutation == .One_Retry_Less { cfg.retries = max(cfg.retries - 1, 0) }
	c: s3.Client
	hooks := s3.Hooks{user = &s, clock = clock, sleep = sleep, transport = transport}
	if s3.client_init(&c, cfg, hooks) != .None { return "client", 0 }
	defer s3.client_destroy(&c)

	f: s3.Failure
	defer s3.failure_destroy(&f)
	report, err := s3.delete_objects(&c, "example-bucket", KEYS[:], &f)
	defer s3.delete_report_destroy(&report, c.allocator)
	if s.field != "" { return s.field, s.at }
	for row, i in rows {
		if row.act == "exchange" && i > s.at { return "attempts", i }
	}

	end := rows[s.at]
	running := end.phase == "running"
	if running != s.ending { return "attempts", s.at }
	want_err, want_attempts, want_status := end.err, end.attempts, end.status
	if running { want_err, want_attempts, want_status = "Tls_Validation", want_attempts + 1, 0 }
	got_err := "" if err == .None else fmt.tprint(err)
	if got_err != want_err { return "err", s.at }
	if s.requests != want_attempts { return "attempts", s.at }
	if err != .None {
		if f.err != err { return "err", s.at }
		if f.attempts != want_attempts { return "attempts", s.at }
		if f.status != want_status { return "status", s.at }
		if fmt.tprint(f.effect) != end.effect { return "effect", s.at }
	} else if end.effect != "Committed" {
		return "effect", s.at
	}
	return compare_report(&report, end), s.at
}

compare_report :: proc(report: ^s3.Delete_Report, end: Row) -> string {
	listed := end.outcome != {}
	if len(report.keys) != (2 if listed else 0) { return "report" }
	counts: [s3.Key_Outcome]int
	for line, i in report.keys {
		if fmt.tprint(line.outcome) != end.outcome[i] { return "outcome" }
		if fmt.tprint(line.effect) != end.effects[i] { return "key effect" }
		counts[line.outcome] += 1
		code := ""
		switch end.say[i] {
		case "denied":
			code = "AccessDenied"
		case "failed":
			code = "InternalError"
		}
		if line.code != code { return "code" }
	}
	if report.deleted != counts[.Deleted] || report.failed != counts[.Failed] || report.unclear != counts[.Unclear] { return "counts" }
	if report.strangers != (1 if end.stranger else 0) { return "strangers" }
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
		if !ok || (row.act == "init") != (i == 0) || (i > 0 && row.cfg != out[0].cfg) { return nil, "state", i }
		if row.act == "rest" { // the call has ended: nothing may change
			same := out[i - 1]
			same.act, same.how, same.does, same.say, same.stranger = "rest", "", {}, {}, false
			if row.phase != "done" || row != same { return nil, "state", i }
		}
		// A row outlives the trace: choice returned constants, so nothing is borrowed from it.
		out[i] = row
	}
	first := out[0]
	fresh := Row{cfg = first.cfg, act = "init", store = first.cfg.old, phase = "running", effect = "None"}
	if first != fresh { return nil, "initial state", 0 }
	return out, "", 0
}

replay_trace :: proc(path: string, mutation := Mutation.None) -> (code: int, field: string, at: int, action: string) {
	rows, problem, bad := read_rows(path)
	if problem != "" { return 2, problem, bad, "decode" }
	field, at = replay_rows(rows, mutation)
	if field == "" { return 0, "", 0, "" }
	action = rows[at].act
	return 1, field, at, action
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: batch-replay TRACE.itf.json...")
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
