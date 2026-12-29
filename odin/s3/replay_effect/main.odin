// Replays traces of ../specs/effect.qnt on the real client. One trace is one call of
// put_object_bytes, delete_object, copy_object, create_bucket or delete_bucket with a scripted
// clock, sleep and transport. The trace supplies the configuration and the fate of each exchange;
// the runner's own server decides every answer from the request that the client sent.
//
// Exit status: 0 every trace agrees, 1 a mismatch, 2 usage or an invalid trace.
package main

import "core:fmt"
import "core:os"
import q "../../../quint-odin"
import s3 ".."
import "../../sigv4"

clock :: proc(_: rawptr) -> (i64, bool) { return 1767225600, true }
sleep :: proc(_: rawptr, _: u64) {}

// replay_rows makes the call and returns the first field that differs, and where.
replay_rows :: proc(rows: []Row, mutation: Mutation) -> (field: string, at: int) {
	start := rows[0]
	s := Server {
		rows     = rows,
		mutation = mutation,
		present  = start.cfg.old,
		object   = OLD_BYTES,
		copying  = start.cfg.kind == "copy",
		bucket   = start.cfg.kind == "make" || start.cfg.kind == "drop",
	}
	if object_name(&s) != start.store { return "object", 0 }

	cfg := s3.default_config()
	cfg.endpoint = "http://127.0.0.1:9"
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.credentials = {"EXAMPLE", "fixture-only", nil}
	cfg.retries = start.cfg.retries
	if s.bucket { cfg.capabilities = s3.Capabilities{.Admin} }
	if mutation == .One_Retry_Less { cfg.retries = max(cfg.retries - 1, 0) }
	c: s3.Client
	hooks := s3.Hooks{user = &s, clock = clock, sleep = sleep, transport = transport}
	if s3.client_init(&c, cfg, hooks) != .None { return "client", 0 }
	defer s3.client_destroy(&c)

	f: s3.Failure
	defer s3.failure_destroy(&f)
	put: s3.Put_Result
	defer s3.put_result_destroy(&put, c.allocator)
	copied: s3.Copy_Result
	defer s3.copy_result_destroy(&copied, c.allocator)
	err: s3.Error
	switch start.cfg.kind {
	case "delete":
		err = s3.delete_object(&c, "example-bucket", "object", &f)
	case "copy":
		copied, err = s3.copy_object(&c, "source-bucket", "a source?version", "example-bucket", "object", {}, &f)
	case "make":
		err = s3.create_bucket(&c, "example-bucket", &f)
	case "drop":
		err = s3.delete_bucket(&c, "example-bucket", &f)
	case "put", "create", "replace":
		cond: s3.Put_Conditions
		if start.cfg.kind == "create" { cond.if_none_match = "*" }
		if start.cfg.kind == "replace" { cond.if_match = "\"old\"" }
		put, err = s3.put_object_bytes(&c, "example-bucket", "object", transmute([]u8)string(OUR_BYTES), "", &f, cond)
	}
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
	if err == .None {
		if end.effect != "Committed" { return "effect", s.at }
		if start.cfg.kind == "copy" {
			if !copied.has_etag || copied.etag != "ours" || copied.weak || copied.last_modified != "2026-01-01T00:00:00.000Z" { return "result", s.at }
			return "", 0
		}
		if start.cfg.kind == "delete" || s.bucket { return "", 0 }
		digest := sigv4.digest_hex(sigv4.sha256(transmute([]u8)string(OUR_BYTES)))
		if put.size != u64(len(OUR_BYTES)) || put.sha256 != digest { return "result", s.at }
		return "", 0
	}
	if f.err != err { return "err", s.at }
	if f.attempts != want_attempts { return "attempts", s.at }
	if f.status != want_status { return "status", s.at }
	if fmt.tprint(f.effect) != end.effect { return "effect", s.at }
	return "", 0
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
			same.act, same.how, same.does, same.rival = "rest", "", false, ""
			if row.phase != "done" || row != same { return nil, "state", i }
		}
		// A row outlives the trace: choice returned constants, so nothing is borrowed from it.
		out[i] = row
	}
	first := out[0]
	if first.applied || first.attempts != 0 || first.phase != "running" || first.err != "" || first.status != 0 || first.effect != "None" {
		return nil, "initial state", 0
	}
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
		fmt.eprintln("usage: effect-replay TRACE.itf.json...")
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
