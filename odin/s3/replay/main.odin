#+build darwin
// Replays traces of ../specs/s3.qnt on the real client. One trace is one call of
// get_object_bytes, download_file or list_all with a scripted clock, sleep, transport and
// stage. The trace supplies the configuration and the fate of each exchange (`last`); every
// other value is compared with what the client did. See server.odin for the checks between
// two exchanges, among them the signature of each request.
//
// Exit status: 0 every trace agrees, 1 a mismatch, 2 usage or an invalid trace.
package main

import "core:fmt"
import "core:os"
import q "../../../quint-odin"
import s3 ".."

// Call holds what the client returned.
Call :: struct {
	err:   s3.Error,
	fail:  s3.Failure,
	bytes: s3.Get_Result,
	file:  s3.Download_Result,
	list:  s3.Listing,
}

make_call :: proc(c: ^s3.Client, op, dest: string) -> (out: Call) {
	switch op {
	case "bytes":
		out.bytes, out.err = s3.get_object_bytes(c, "example-bucket", "object", {}, &out.fail)
	case "file":
		out.file, out.err = s3.download_file(c, "example-bucket", "object", dest, {}, &out.fail)
	case "list":
		out.list, out.err = s3.list_all(c, "example-bucket", {}, &out.fail)
	}
	return
}

call_destroy :: proc(out: ^Call, c: ^s3.Client) {
	s3.get_result_destroy(&out.bytes, c.allocator)
	s3.download_result_destroy(&out.file, c.allocator)
	s3.listing_destroy(&out.list, c.allocator)
	s3.failure_destroy(&out.fail)
}

// result_ok says that the caller has the whole result, or after an error nothing at all.
result_ok :: proc(s: ^Server, op, dest: string, call: ^Call, pages: int) -> bool {
	success := call.err == .None
	switch op {
	case "bytes":
		return string(call.bytes.data) == (OBJECT if success else "") && (call.bytes.meta.etag == "v1") == success
	case "file":
		data, err := os.read_entire_file(dest, context.temp_allocator)
		if err != nil || string(data) != (OBJECT if success else "old") { return false }
		return call.file.downloaded == (u64(len(OBJECT)) if success else 0)
	case "list":
		if !success { return call.list.objects == nil && call.list.prefixes == nil }
		if call.list.pages != pages || len(call.list.objects) != pages || len(call.list.prefixes) != 0 { return false }
		for item, i in call.list.objects { if item.key != fmt.tprintf("k%d", i + 1) { return false } }
		return true
	}
	return false
}

// check_end compares the finished call with the last state.
check_end :: proc(s: ^Server, call: ^Call, dest: string) {
	end := s.rows[s.at]
	want := end
	retries := max(end.tries - 1, 0)
	switch {
	case !end.cfg.allowed:
		want.err, want.tries, want.status, want.wait = "Policy_Denied", 0, 0, 0
	case end.phase == "running":
		// The trace stopped early. The client went on once and met a certificate error.
		if !s.ending { miss(s, "sends") }
		want.err, want.status, want.wait, want.stage = "Tls_Validation", 0, 0, "none"
		want.sends += 1
		retries = want.tries
		want.tries += 1
	case end.wait != 0:
		retries = end.tries // the repeat ended at its cleanup
	}
	switch end.err {
	case "Page_Missing_Token", "Page_Cycle", "Page_Budget":
		want.tries, want.status, retries = 0, 0, 0
	}
	got_err := "" if call.err == .None else fmt.tprint(call.err)
	n, _ := stages(s)
	switch {
	case s.sends != want.sends:
		miss(s, "sends")
	case s.slept != u64(want.wait):
		miss(s, "wait")
	case got_err != want.err:
		miss(s, "err")
	case call.err != .None && call.fail.err != call.err:
		miss(s, "err")
	case call.err != .None && call.fail.attempts != want.tries:
		miss(s, "tries")
	case call.err != .None && call.fail.retries != retries:
		miss(s, "retries")
	case call.err != .None && call.fail.status != want.status:
		miss(s, "status")
	case call.fail.cleanup_failed != want.cleanup:
		miss(s, "cleanup")
	case n != (1 if want.stage == "orphaned" else 0):
		miss(s, "stage")
	case !result_ok(s, end.cfg.op, dest, call, end.pages):
		miss(s, "got")
	}
}

// replay_rows makes the call and returns the first field that differs, and where.
replay_rows :: proc(rows: []Row, mutation: Mutation) -> (field: string, at: int) {
	start := rows[0].cfg
	dir, de := os.make_directory_temp("", "s3-replay-*", context.temp_allocator)
	if de != nil { return "fixture", 0 }
	defer os.remove_all(dir)
	dest := fmt.tprintf("%s/dest", dir)
	if os.write_entire_file(dest, "old") != nil { return "fixture", 0 }

	s := Server{rows = rows, mutation = mutation, dir = dir, second = FIRST_SECOND, stage_fd = -1}
	s.fault.on_stage, s.fault.user = on_stage, &s
	cfg := s3.default_config()
	cfg.endpoint = "http://127.0.0.1:9"
	cfg.region = REGION
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.retries = start.retries
	cfg.max_pages = 3
	if start.signed {
		cfg.credentials = {CREDENTIALS.access_key_id, CREDENTIALS.secret_access_key, CREDENTIALS.session_token}
	} else {
		cfg.auth = .Anonymous
	}
	if !start.allowed && mutation != .All_Rights {
		cfg.capabilities = s3.ALL_CAPABILITIES - {.List if start.op == "list" else .Read}
	}
	c: s3.Client
	hooks := s3.Hooks{user = &s, clock = clock, sleep = sleep, transport = transport}
	if s3.client_init(&c, cfg, hooks) != .None { return "client", 0 }
	defer s3.client_destroy(&c)
	c.stage_fault = &s.fault // lifetime: `s` outlives the client
	c.cancel = &s.signal // lifetime: `s` outlives the client
	hear(&s) // the signal may come before the call

	call := make_call(&c, start.op, dest)
	defer call_destroy(&call, &c)
	check_end(&s, &call, dest)
	if s.field != "" { return s.field, s.at }
	for row, i in rows { if (row.act == "exchange" || row.act == "cancel") && i > s.at { return "sends", i } }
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
		prev := out[max(i - 1, 0)]
		switch row.act {
		case "rest": // the call has ended: nothing may change
			prev.act, prev.how, prev.fault, prev.tok, prev.more = "rest", "", "", 0, false
			if row.phase != "done" || row != prev { return nil, "state", i }
		case "refuse":
			prev.act, prev.phase, prev.err = "refuse", "done", "Policy_Denied"
			if i != 1 || row.cfg.allowed || row != prev { return nil, "state", i }
		case "exchange", "cancel":
			if prev.phase != "running" || !row.cfg.allowed { return nil, "state", i }
		}
		// A row outlives the trace: choice returned constants, so nothing is borrowed from it.
		out[i] = row
	}
	first := out[0]
	request := "head" if first.cfg.op == "file" else "get" if first.cfg.op == "bytes" else "page"
	if first != (Row{cfg = first.cfg, act = "init", request = request, stage = "none", heard = NOT_YET, phase = "running"}) {
		return nil, "initial state", 0
	}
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
		fmt.eprintln("usage: s3-replay TRACE.itf.json...")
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
