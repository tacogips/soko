// Replays traces of ../specs/create.qnt on the real client. One trace is one call of
// upload_reader with create_only and a scripted clock, sleep and transport. The trace supplies the
// configuration, the fate of each answer and what the rival does; the runner's own server decides
// every answer from the request that the client sent.
//
// Exit status: 0 every trace agrees, 1 a mismatch, 2 usage or an invalid trace.
package main

import "core:fmt"
import "core:os"
import q "../../../quint-odin"
import s3 ".."
import "../../sigv4"

Source :: struct {
	left: string,
}

read_source :: proc(user: rawptr, dst: []u8) -> (n: int, eof: bool, err: s3.Error) {
	source := (^Source)(user) // lifetime: replay_rows owns it until the upload returns
	n = copy(dst, source.left)
	source.left = source.left[n:]
	return n, source.left == "", .None
}

// replay_rows makes the call and returns the first field that differs, and where.
replay_rows :: proc(rows: []Row, mutation: Mutation) -> (field: string, at: int) {
	start := rows[0]
	s := Server{rows = rows, mutation = mutation, object = THEIRS if start.cfg.old else ""}

	cfg := s3.default_config()
	cfg.endpoint = "http://127.0.0.1:9"
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.credentials = {"EXAMPLE", "fixture-only", nil}
	cfg.retries = start.cfg.retries
	c: s3.Client
	hooks := s3.Hooks{user = &s, clock = clock, sleep = sleep, transport = transport}
	if s3.client_init(&c, cfg, hooks) != .None { return "client", 0 }
	defer s3.client_destroy(&c)

	source := Source{OURS}
	opts := s3.default_upload_options()
	opts.part_size, opts.max_buffer_bytes, opts.concurrency = s3.MIN_MULTIPART_PART_SIZE, s3.MIN_MULTIPART_PART_SIZE, 1
	opts.multipart_threshold = 0 if start.cfg.parts else 8
	opts.create_only = mutation != .Not_Create_Only
	opts.cancel, opts.cancel_user = cancel, &s
	opts.progress, opts.progress_user = progress, &s
	put, f := s3.upload_reader(&c, "example-bucket", "object", {&source, read_source}, opts)
	defer s3.put_result_destroy(&put, c.allocator)

	if s.field != "" { return s.field, s.at }
	for row, i in rows { if i > s.at && row.act != "rest" { return "attempts", i } }
	return compare_end(&s, put, f), s.at
}

compare_end :: proc(s: ^Server, put: s3.Put_Result, f: s3.Upload_Failure) -> string {
	end := s.rows[s.at]
	running := end.phase == "running"
	if running != s.ending { return "attempts" }
	good := f.err == .None

	// One acknowledged part, or one accepted PUT.
	wanted := 1 if end.cfg.parts || good else 0
	if s.heard != wanted || s.wrong_count { return "progress" }
	if good {
		if end.effect != "Committed" { return "effect" }
		if end.err != "" || end.phase != "done" { return "err" }
		if end.refusal != "None" || f != {} { return "refusal" }
		digest := sigv4.digest_hex(sigv4.sha256(transmute([]u8)string(OURS)))
		if put.size != len(OURS) || put.sha256 != digest || !put.has_etag { return "result" }
		return ""
	}

	if fmt.tprint(f.effect) != end.effect { return "effect" }
	if fmt.tprint(f.err) != ("Tls_Validation" if running else end.err) { return "err" }
	if fmt.tprint(f.refusal) != end.refusal { return "refusal" }
	if f.cancelled != end.cancelled { return "cancelled" }
	// A cancel names no request.
	if f.attempts != (0 if f.cancelled else s.commits) { return "attempts" }
	if f.status != (0 if f.cancelled else s.status) { return "status" }
	if f.stage != (s3.Upload_Stage.Complete if end.cfg.parts else .Put) { return "stage" }
	if put != {} { return "result" }
	if end.phase == "done" {
		if fmt.tprint(f.abort) != end.abort { return "abort" }
		if f.cleanup_failed != (end.abort == "Failed" || end.abort == "Unknown") { return "cleanup" }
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
	cfg := out[0].cfg
	first := Row{
		cfg = cfg, act = "init", store = "theirs" if cfg.old else "absent", open = cfg.parts,
		phase = "running", refusal = "None", effect = "None", abort = "Unneeded",
	}
	if out[0] != first { return nil, "initial state", 0 }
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
		fmt.eprintln("usage: create-replay TRACE.itf.json...")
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
