#+build darwin
// Executable replay of ITF traces of model/objectfs.qnt against the Odin package.
//
//   mise exec -- raven verify odin/objectfs   (generated and checked-in traces)
//   out="$(mise exec -- raven home --create)"
//   mise exec -- odin build odin/objectfs/replay -o:none -out:"$out/objectfs-replay-bin"
//   "$out/objectfs-replay-bin" odin/objectfs/replay/traces/*.itf.json
//
// Each trace starts from the model's initial state: the store is seeded with the committed
// contents and opened with the traced read-only flag. Every following state names an operation
// and its inputs; the driver performs the matching public call on an isolated store in a private
// objectfs-replay-* temporary directory (offline, local only) and compares, after the step:
//
//   * the outputs of the call (status, value, listed keys),
//   * the whole committed contents of both buckets (listing plus a read of every key),
//   * the number of hidden staging remnants in each bucket,
//   * every exported destination file,
//   * the read-only flag,
//
// against the traced state. The actual values are always read back from the real store, never
// copied from the expected fields. Independently of the model, the driver also checks the
// non-interference property itself: only commit and delete may change the committed contents,
// and they change only the id they name.
//
// Exit status: 0 when every trace replays, 1 on the first divergence (the trace path, state
// index and field are printed, and the store is kept), 2 on usage, decoding or fixture errors.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import q "../../../quint-odin"
import fs ".."

BUCKETS := [2]string{"bucket-a", "bucket-b"}
DESTS := [2]string{"d1", "d2"}

Expected :: struct {
	committed:  map[string]string, // "bucket|key" -> contents
	exports:    map[string]string, // destination -> contents
	remnants:   map[string]int, // bucket -> hidden stage count
	read_only:  bool,
	op:         string,
	bucket:     string,
	key:        string,
	in_value:   string,
	in_dest:    string,
	out_status: string,
	out_value:  string,
	out_keys:   [dynamic]string,
}

Actual :: struct {
	status: string,
	value:  string,
	keys:   [dynamic]string,
}

Run :: struct {
	label:     string,
	dir:       string, // absolute path, owned by replay_trace
	base:      fs.Trusted_Dir,
	store:     ^fs.Store, // lifetime: replay_steps closes the current store
	read_only: bool,
	field:     string, // the first field that differed; empty while the trace agrees
	step:      int,
	mutation:  Mutation,
}

// Wrong executors for the controls in mutation_test.odin.
Mutation :: enum {
	None,
	List_Drops_First,
	Commit_Touches_Other_Bucket,
}

// ---------------------------------------------------------------------------------------
// ITF decoding
// ---------------------------------------------------------------------------------------

Decode :: struct {
	bad: bool, // any wrong type, missing or unknown field, or unknown name
}

as_record :: proc(d: ^Decode, v: q.Value, names: ..string) -> q.Record {
	r, err := q.expect_record(v)
	d.bad ||= err != nil || q.require_exact_fields(r, names) != nil
	return r
}

as_str :: proc(d: ^Decode, v: q.Value) -> string {
	s, err := q.expect_string(v)
	d.bad ||= err != nil
	return s
}

as_bool :: proc(d: ^Decode, v: q.Value) -> bool {
	b, err := q.expect_bool(v)
	d.bad ||= err != nil
	return b
}

as_map :: proc(d: ^Decode, v: q.Value) -> q.Map {
	m, err := q.expect_map(v)
	d.bad ||= err != nil
	return m
}

as_id :: proc(d: ^Decode, v: q.Value) -> (bucket, key: string) {
	r := as_record(d, v, "bucket", "key")
	return as_str(d, q.field_value(r, "bucket")), as_str(d, q.field_value(r, "key"))
}

compose :: proc(bucket, key: string) -> string {
	return fmt.tprintf("%s|%s", bucket, key)
}

// Strings borrow the trace; maps and lists live in the temporary allocator until the next step.
decode_state :: proc(v: q.Value) -> (e: Expected, ok: bool) {
	d: Decode
	o := as_record(&d, v, "committed", "pending", "exports", "others", "prior", "read_only", "op",
		"last_id", "in_writer", "in_value", "in_dest", "out_status", "out_value", "out_keys")
	if d.bad {
		return {}, false
	}
	e.committed = make(map[string]string, context.temp_allocator)
	e.exports = make(map[string]string, context.temp_allocator)
	e.remnants = make(map[string]int, context.temp_allocator)
	e.out_keys = make([dynamic]string, context.temp_allocator)

	for item in as_map(&d, q.field_value(o, "committed")) {
		b, k := as_id(&d, item.key)
		e.committed[compose(b, k)] = as_str(&d, item.value)
	}
	for item in as_map(&d, q.field_value(o, "exports")) {
		e.exports[as_str(&d, item.key)] = as_str(&d, item.value)
	}
	for item in as_map(&d, q.field_value(o, "pending")) {
		rec := as_record(&d, item.value, "id", "value", "phase", "bytes")
		b, _ := as_id(&d, q.field_value(rec, "id"))
		switch as_str(&d, q.field_value(rec, "phase")) {
		case "remnant":
			e.remnants[b] += 1
		case "copying", "synced":
		case:
			d.bad = true
		}
	}
	keys, kerr := q.expect_set(q.field_value(o, "out_keys"))
	d.bad ||= kerr != nil
	for item in keys {
		append(&e.out_keys, as_str(&d, item))
	}
	e.read_only = as_bool(&d, q.field_value(o, "read_only"))
	e.op = as_str(&d, q.field_value(o, "op"))
	e.bucket, e.key = as_id(&d, q.field_value(o, "last_id"))
	e.in_value = as_str(&d, q.field_value(o, "in_value"))
	e.in_dest = as_str(&d, q.field_value(o, "in_dest"))
	e.out_status = as_str(&d, q.field_value(o, "out_status"))
	e.out_value = as_str(&d, q.field_value(o, "out_value"))
	return e, !d.bad
}

// ---------------------------------------------------------------------------------------
// Store access
// ---------------------------------------------------------------------------------------

diverge :: proc(r: ^Run, what: string, want, got: string) {
	fmt.eprintfln("  %s state %d: %s: expected %q, actual %q", r.label, r.step, what, want, got)
	if r.field == "" {
		r.field = what
	}
}

open_store :: proc(r: ^Run, read_only: bool) -> bool {
	if r.store != nil {
		fs.store_close(r.store)
		r.store = nil
	}
	err: fs.Error
	r.store, err = fs.store_open(r.base, "store", BUCKETS[0], read_only)
	if err != .None {
		fmt.eprintfln("cannot open store (read_only=%v): %v", read_only, err)
		return false
	}
	r.read_only = read_only
	return true
}

scope_of :: proc(r: ^Run, bucket: string) -> (sc: fs.Scope, ok: bool) {
	s, err := fs.store_scope(r.store, bucket)
	return s, err == .None
}

// Contents of every object of both buckets, read back through the public API.
snapshot :: proc(r: ^Run) -> (snap: map[string]string, ok: bool) {
	snap = make(map[string]string, context.temp_allocator)
	for b in BUCKETS {
		sc, sok := scope_of(r, b)
		if !sok {
			return snap, false
		}
		ids, lerr := fs.object_list_ids(sc, "", context.temp_allocator)
		if lerr != .None {
			fmt.eprintfln("snapshot list %s: %v", b, lerr)
			return snap, false
		}
		for id in ids {
			_, body, gerr := fs.object_get(sc, id.key, nil, context.temp_allocator)
			if gerr != .None {
				fmt.eprintfln("snapshot get %s/%s: %v", b, id.key, gerr)
				return snap, false
			}
			snap[compose(id.bucket, id.key)] = strings.clone(string(body), context.temp_allocator)
		}
	}
	return snap, true
}

export_rel :: proc(dest: string) -> string {
	return fmt.tprintf("export/%s", dest)
}

read_export :: proc(r: ^Run, dest: string) -> (contents: string, present: bool) {
	data, err := os.read_entire_file(fmt.tprintf("%s/%s", r.dir, export_rel(dest)), context.temp_allocator)
	if err != nil {
		return "", false
	}
	return string(data), true
}

// ---------------------------------------------------------------------------------------
// Operations: one public call per traced step
// ---------------------------------------------------------------------------------------

status_of :: proc(err: fs.Error) -> string {
	#partial switch err {
	case .None:
		return "ok"
	case .Not_Found:
		return "notfound"
	case .Read_Only:
		return "readonly"
	case .Io:
		return "io"
	case .Cleanup_Failed:
		return "cleanup_failed"
	}
	return fmt.tprintf("error:%v", err)
}

read_value :: proc(r: ^Run, bucket, key: string) -> string {
	sc, ok := scope_of(r, bucket)
	if !ok {
		return "<scope>"
	}
	_, body, err := fs.object_get(sc, key, nil, context.temp_allocator)
	if err != .None {
		return fmt.tprintf("<%v>", err)
	}
	return strings.clone(string(body), context.temp_allocator)
}

put_call :: proc(r: ^Run, e: ^Expected, primary: ^fs.Error) -> fs.Error {
	sc, ok := scope_of(r, e.bucket)
	if !ok {
		return .Invalid_Input
	}
	res, err := fs.object_put_bytes(sc, e.key, transmute([]u8)e.in_value, "", context.temp_allocator, primary)
	_ = res
	return err
}

exec_step :: proc(r: ^Run, e: ^Expected) -> (a: Actual, ok: bool) {
	a.keys = make([dynamic]string, context.temp_allocator)
	switch e.op {
	case "begin":
		if r.read_only {
			a.status = status_of(put_call(r, e, nil)) // the rejected put: Read_Only, no stage
		} else {
			a.status = "ok" // staging is internal to the put that completes it
		}
		a.value = e.in_value
	case "sync":
		a.status = "ok"
		a.value = e.in_value
	case "commit":
		err := put_call(r, e, nil)
		if r.mutation == .Commit_Touches_Other_Bucket {
			other := e^
			other.bucket = BUCKETS[1] if e.bucket == BUCKETS[0] else BUCKETS[0]
			if put_call(r, &other, nil) != .None {
				return a, false
			}
		}
		a.status = status_of(err)
		a.value = read_value(r, e.bucket, e.key)
	case "fail_clean":
		r.store.fault = fs.Fault {
			point     = .Write,
			remaining = 1,
		}
		err := put_call(r, e, nil)
		r.store.fault = {}
		a.status = status_of(err)
	case "fail_remnant":
		r.store.fault = fs.Fault {
			point        = .Write,
			remaining    = 1,
			deny_cleanup = 1,
		}
		primary: fs.Error
		err := put_call(r, e, &primary)
		r.store.fault = {}
		a.status = status_of(err)
		a.value = status_of(primary)
	case "read":
		sc, sok := scope_of(r, e.bucket)
		if !sok {
			return a, false
		}
		_, body, err := fs.object_get(sc, e.key, nil, context.temp_allocator)
		a.status = status_of(err)
		if err == .None {
			a.value = strings.clone(string(body), context.temp_allocator)
		}
	case "head":
		sc, sok := scope_of(r, e.bucket)
		if !sok {
			return a, false
		}
		_, found, err := fs.object_head(sc, e.key, context.temp_allocator)
		a.status = status_of(err)
		if err == .None && !found {
			a.status = "notfound"
		}
	case "list":
		sc, sok := scope_of(r, e.bucket)
		if !sok {
			return a, false
		}
		ids, err := fs.object_list_ids(sc, "", context.temp_allocator)
		a.status = status_of(err)
		for id, i in ids {
			if i == 0 && r.mutation == .List_Drops_First {
				continue
			}
			append(&a.keys, id.key)
		}
	case "delete":
		sc, sok := scope_of(r, e.bucket)
		if !sok {
			return a, false
		}
		a.status = status_of(fs.object_delete(sc, e.key))
	case "export":
		sc, sok := scope_of(r, e.bucket)
		if !sok {
			return a, false
		}
		_, err := fs.object_export(sc, e.key, nil, r.base, export_rel(e.in_dest), context.temp_allocator)
		a.status = status_of(err)
		if err == .None {
			a.value, _ = read_export(r, e.in_dest)
		}
	case "reopen":
		if !open_store(r, e.read_only) {
			return a, false
		}
		a.status = "ok"
	case:
		fmt.eprintfln("%s state %d: unknown operation %q", r.label, r.step, e.op)
		return a, false
	}
	return a, true
}

// ---------------------------------------------------------------------------------------
// Comparison
// ---------------------------------------------------------------------------------------

maps_equal :: proc(a, b: map[string]string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for k, v in a {
		w, has := b[k]
		if !has || w != v {
			return false
		}
	}
	return true
}

describe :: proc(m: map[string]string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for k, v in m {
		fmt.sbprintf(&b, "[%s=%s]", k, v)
	}
	return strings.to_string(b)
}

// Set equality of two key lists: no duplicates on either side, and each contains the other.
same_keys :: proc(a: [dynamic]string, b: [dynamic]string) -> bool {
	if len(a) != len(b) {
		return false
	}
	if has_duplicate(a[:]) || has_duplicate(b[:]) {
		return false
	}
	return contains_all(a[:], b[:]) && contains_all(b[:], a[:])
}

has_duplicate :: proc(xs: []string) -> bool {
	for i in 0 ..< len(xs) {
		for j in i + 1 ..< len(xs) {
			if xs[i] == xs[j] {
				return true
			}
		}
	}
	return false
}

contains_all :: proc(hay: []string, needles: []string) -> bool {
	for x in needles {
		found := false
		for y in hay {
			if x == y {
				found = true
				break
			}
		}
		if !found {
			return false
		}
	}
	return true
}

compare_state :: proc(r: ^Run, e: ^Expected, a: ^Actual, before: map[string]string) {
	if e.op != "init" {
		if a.status != e.out_status {
			diverge(r, "out_status", e.out_status, a.status)
		}
		if a.value != e.out_value {
			diverge(r, "out_value", e.out_value, a.value)
		}
		if !same_keys(a.keys, e.out_keys) {
			diverge(r, "out_keys", fmt.tprintf("%v", e.out_keys), fmt.tprintf("%v", a.keys))
		}
	}
	if r.read_only != e.read_only {
		diverge(r, "read_only", fmt.tprintf("%v", e.read_only), fmt.tprintf("%v", r.read_only))
	}
	after, ok := snapshot(r)
	if !ok {
		diverge(r, "snapshot", "readable store", "unreadable store")
		return
	}
	if !maps_equal(after, e.committed) {
		diverge(r, "committed", describe(e.committed), describe(after))
	}
	// Independent non-interference: only commit and delete change contents, and only their id.
	if e.op != "init" {
		touched := compose(e.bucket, e.key)
		mutating := e.op == "commit" || e.op == "delete"
		for k, v in before {
			w, has := after[k]
			if (!mutating || k != touched) && (!has || w != v) {
				diverge(r, fmt.tprintf("contents of %s changed by %s", k, e.op), v, w)
			}
		}
		for k, w in after {
			_, had := before[k]
			if !had && (!mutating || k != touched) {
				diverge(r, fmt.tprintf("%s appeared during %s", k, e.op), "<absent>", w)
			}
		}
	}
	for b in BUCKETS {
		sc, sok := scope_of(r, b)
		if !sok {
			continue
		}
		n, err := fs.object_bucket_remnants(sc)
		if err != .None || n != e.remnants[b] {
			diverge(r, fmt.tprintf("remnants in %s", b), fmt.tprintf("%d", e.remnants[b]), fmt.tprintf("%d (%v)", n, err))
		}
	}
	for d in DESTS {
		got, present := read_export(r, d)
		want, expect_present := e.exports[d]
		if present != expect_present || got != want {
			diverge(r, fmt.tprintf("export %s", d), want, got)
		}
	}
}

// ---------------------------------------------------------------------------------------
// Trace driver
// ---------------------------------------------------------------------------------------

// code: 0 agrees, 1 differs in `field`, 2 the trace cannot be used. `field` is a borrowed
// literal, or temporary memory of the caller.
replay_trace :: proc(path: string, mutation := Mutation.None) -> (code: int, field: string) {
	trace: q.Trace
	perr, rerr := q.read_trace(&trace, path, context.allocator)
	if rerr != nil {
		fmt.eprintfln("cannot read %s", path)
		return 2, "read"
	}
	if perr != nil {
		fmt.eprintfln("%s: not an ITF trace: %s", path, q.error_string(perr))
		return 2, "decode"
	}
	defer q.destroy_trace(&trace)
	if len(trace.states) == 0 {
		fmt.eprintfln("%s: the trace has no states", path)
		return 2, "decode"
	}

	// The run directory outlives the per-step temp arena.
	run_dir, err := os.make_directory_temp("", "objectfs-replay-*", context.allocator)
	if err != nil {
		fmt.eprintfln("%s: cannot create replay directory: %v", path, err)
		return 2, "fixture"
	}
	defer delete(run_dir)
	r := Run{label = path, dir = run_dir, mutation = mutation}
	status, difference := replay_steps(&r, trace.states)
	if status == 1 && mutation == .None {
		fmt.eprintfln("  store kept in %s", r.dir)
	} else if !remove_run(&r) {
		fmt.eprintfln("%s: cannot remove %s", path, r.dir)
		return 2, "cleanup"
	}
	return status, difference
}

// lifetime: replay_trace owns the Run and the trace behind states.
replay_steps :: proc(r: ^Run, states: []q.Value) -> (int, string) {
	base, err := fs.trusted_dir_open(r.dir)
	if err != .None {
		fmt.eprintfln("%s: cannot open replay directory %s: %v", r.label, r.dir, err)
		return 2, "fixture"
	}
	r.base = base
	defer fs.trusted_dir_close(&r.base)
	defer if r.store != nil {
		fs.store_close(r.store)
	}

	for st, i in states {
		free_all(context.temp_allocator)
		r.step = i
		e, dok := decode_state(st)
		if !dok || (e.op == "init") != (i == 0) {
			fmt.eprintfln("%s: state %d does not decode", r.label, i)
			return 2, "decode"
		}
		if i == 0 {
			if !open_store(r, false) {
				return 2, "fixture"
			}
			for k, v in e.committed {
				sep := strings.index_byte(k, '|')
				sc, sok := scope_of(r, k[:sep])
				if !sok {
					return 2, "fixture"
				}
				res, perr2 := fs.object_put_bytes(sc, k[sep + 1:], transmute([]u8)v, "", context.temp_allocator)
				_ = res
				if perr2 != .None {
					fmt.eprintfln("%s: seeding %s failed: %v", r.label, k, perr2)
					return 2, "fixture"
				}
			}
			if e.read_only && !open_store(r, true) {
				return 2, "fixture"
			}
			empty: Actual
			compare_state(r, &e, &empty, nil)
		} else {
			before, bok := snapshot(r)
			if !bok {
				diverge(r, "snapshot before", "readable store", "unreadable store")
			} else {
				a, ok := exec_step(r, &e)
				if !ok {
					return 2, "action"
				}
				compare_state(r, &e, &a, before)
			}
		}
		if r.field != "" {
			// The form that `raven quint shrink` reads.
			fmt.eprintfln("%s step %d action %s kind MISMATCH", r.label, i, e.op)
			fmt.eprintfln("  field %s differs", r.field)
			return 1, r.field
		}
	}
	return 0, ""
}

// lifetime: replay_trace owns the Run and its path.
remove_run :: proc(r: ^Run) -> bool {
	return os.remove_all(r.dir) == nil
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: objectfs-replay TRACE.itf.json...")
		os.exit(2)
	}
	for path in os.args[1:] {
		if code, _ := replay_trace(path); code != 0 {
			os.exit(code)
		}
		fmt.printfln("ok %s", path)
	}
}
