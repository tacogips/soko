// Replays traces of ../specs/cache.qnt on the real get_object_cached. One trace is a series of calls
// for one object and one cache directory, with a scripted clock, sleep and transport. The trace
// supplies what the world does (`last`, and `retries`); every other value is compared with what the
// client did.
//
// Exit status: 0 every trace agrees, 1 a mismatch, 2 usage or an invalid trace.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import q "../../../quint-odin"
import s3 ".."

error_name :: proc(e: s3.Error) -> string { return "" if e == .None else fmt.tprint(e) }

trouble_name :: proc(e: s3.Cache_Trouble) -> string { return "" if e == .None else fmt.tprint(e) }

// replay_rows makes the calls and returns the first field that differs, and where.
replay_rows :: proc(rows: []Row, mutation: Mutation) -> (field: string, at: int) {
	root, re := os.make_directory_temp("", "cache-replay-*", context.temp_allocator)
	if re != nil { return "directory", 0 }
	defer os.remove_all(root)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	allocator := mem.tracking_allocator(&track)

	w := World{rows = rows, mutation = mutation, version = 1, dir = strings.concatenate({root, "/cache"}, context.temp_allocator)}
	cfg := s3.default_config()
	cfg.endpoint = "http://127.0.0.1:9"
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.credentials = {"EXAMPLE", "fixture-only", nil}
	cfg.retries = rows[0].retries
	c: s3.Client
	if s3.client_init(&c, cfg, {user = &w, clock = clock, sleep = sleep, transport = transport}, allocator) != .None { return "client", 0 }
	k: s3.Cache
	if s3.cache_open(&k, w.dir, {}, allocator) != .None { miss(&w, "open") }
	life(&w, &c, &k)
	s3.cache_close(&k)
	s3.client_destroy(&c)
	if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 { miss(&w, "memory") }
	return w.field, w.at if w.field != "" else 0
}

life :: proc(w: ^World, c: ^s3.Client, k: ^s3.Cache) {
	for w.at + 1 < len(w.rows) && w.field == "" {
		w.at += 1
		switch w.rows[w.at].act {
		case "call":
			call(w, c, k)
		case "replace":
			replace(w)
		case "damage":
			damage(w, c, k)
		}
		if w.version != w.rows[w.at].version && w.mutation != .Never_Replaced { miss(w, "version") }
		// Between an answer and its store the trace says nothing about what the client did on the disk.
		if w.rows[w.at].phase != "write" { check_disk(w) }
	}
}

// fault_of looks ahead to the store of the call that begins now.
fault_of :: proc(w: ^World) -> s3.Stage_Fault {
	if w.mutation == .No_Fault { return {} }
	for row in w.rows[w.at + 1:] {
		if row.act == "call" { break }
		if row.act != "store" { continue }
		switch row.how {
		case "sync":   return {point = .Sync, remaining = 1}
		case "close":  return {point = .Close, remaining = 1}
		case "rename": return {point = .Rename, remaining = 1}
		// A program that dies before the rename leaves the same files as one whose rename and
		// removal both fail.
		case "jammed", "killed_early": return {point = .Rename, remaining = 1, deny_cleanup = true}
		}
		break
	}
	return {}
}

// call makes one call. The transport takes the answers from the trace.
call :: proc(w: ^World, c: ^s3.Client, k: ^s3.Cache) {
	w.sent, w.ending = 0, false
	fault := fault_of(w)
	c.stage_fault = &fault // lifetime: until the end of this procedure
	defer c.stage_fault = nil
	f: s3.Failure
	defer s3.failure_destroy(&f)
	r, e := s3.get_object_cached(c, k, "example-bucket", "object" if w.mutation != .Other_Key else "other", {}, &f)
	defer s3.cached_result_destroy(&r, c.allocator)
	if w.field != "" { return }

	compared := true // that the trace says how the store ended
	if w.rows[w.at].phase == "write" {
		if w.at + 1 < len(w.rows) { w.at += 1 } else { compared = false }
	}
	end := w.rows[w.at]
	want := end.err
	if w.ending { want = "Tls_Validation" } // the client sent one request more than the trace answers
	if w.ending != (end.phase == "ask") || w.sent != end.sends + (1 if w.ending else 0) { miss(w, "sends") }
	if error_name(e) != want { miss(w, "err") }
	if e != .None {
		if f.err != e || f.operation != .Get_Object { miss(w, "failure") }
		if f.attempts != end.tries + (1 if w.ending else 0) { miss(w, "tries") }
		if r.data != nil || r.meta != {} || r.hit || r.stored || r.trouble != .None { miss(w, "out") }
		return
	}
	if f != {} { miss(w, "failure") }
	if end.act == "store" && (end.how == "killed_early" || end.how == "killed_late") { return } // nobody got the result
	if end.out < 1 || string(r.data) != TEXTS[max(end.out, 1) - 1] || r.meta.etag != fmt.tprintf("v%d", end.out) { miss(w, "out") }
	if r.hit != end.hit { miss(w, "hit") }
	if !compared { return }
	if r.stored != end.stored { miss(w, "stored") }
	if trouble_name(r.trouble) != end.trouble { miss(w, "trouble") }
}

damage :: proc(w: ^World, c: ^s3.Client, k: ^s3.Cache) {
	path := look(w).entry
	row := w.rows[w.at]
	switch row.how {
	case "remove":
		if os.remove(path) != nil { miss(w, "damage") }
	case "flip", "cut":
		if w.mutation == .No_Flip { return }
		data, e := os.read_entire_file(path, context.temp_allocator)
		if e != nil || len(data) == 0 {
			miss(w, "damage")
			return
		}
		place := w.at * 37 % len(data) // another place in every trace
		if row.how == "cut" { data = data[:place] } else { data[place] ~= 0x20 }
		if os.write_entire_file(path, data) != nil { miss(w, "damage") }
	case "alien":
		// The real entry of another object, under the name of ours.
		aside := strings.concatenate({w.dir, "-aside"}, context.temp_allocator)
		if os.rename(path, aside) != nil { miss(w, "damage") }
		w.alien = true
		r, e := s3.get_object_cached(c, k, "example-bucket", "elsewhere")
		w.alien = false
		if e != .None || !r.stored { miss(w, "damage") }
		s3.cached_result_destroy(&r, c.allocator)
		if os.rename(look(w).entry, path) != nil || os.remove(aside) != nil { miss(w, "damage") }
	}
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
	NOTHING :: Entry{"none", 0}
	if out[0] != (Row{retries = out[0].retries, version = 1, disk = NOTHING, before = NOTHING, phase = "idle", act = "init"}) { return nil, "initial state", 0 }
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
		fmt.eprintln("usage: cache-replay TRACE.itf.json...")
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
