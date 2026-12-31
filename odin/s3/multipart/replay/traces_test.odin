#+build darwin
#+test
package main

import "core:os"
import "core:strings"
import "core:testing"
import q "../../../../quint-odin"
import tc "../../../tracecheck"
import s3 "../.."

DIR :: "odin/s3/multipart/replay/traces/"
RUNS := [?]string {
	"single_run", "carry_run", "reverse_run", "cap_run", "overflow_run", "denied_run", "changed_run",
	"retry_run", "exhausted_run", "cancel_run", "lost_create_run", "lost_complete_run", "abort_failed_run",
	"commit_local_run", "commit_local_single_run", "idle_cancel_create_run", "idle_cancel_single_run",
	"idle_cancel_complete_run", "cancel_retryable_complete_run", "cancel_commit_wins_run", "serial_probe_run",
	"end_input_run", "read_failed_run", "bad_reader_run", "only_exists_run", "only_own_run", "only_spent_run",
	"only_cancel_run", "only_single_run", "only_made_run", "bytes_run",
	"cut_create_run", "cut_create_unsent_run", "cut_complete_run", "cut_complete_unsent_run", "cut_single_run",
}

load :: proc(t: ^testing.T, name: string) -> string {
	path := strings.concatenate({DIR, name, ".itf.json"}, context.temp_allocator)
	data, err := os.read_entire_file(path, context.temp_allocator)
	testing.expectf(t, err == nil, "cannot read %s", path)
	return string(data)
}

// A trace may stop anywhere, so every beginning of a right trace is right.
@(test)
test_checked_in_traces_and_prefixes_agree :: proc(t: ^testing.T) {
	for name in RUNS {
		text := load(t, name)
		n := tc.states(text)
		testing.expectf(t, n > 1, "%s has %d states", name, n)
		for count in 1 ..= n {
			f := tc.run(driver(), text, count)
			defer q.destroy_failure(&f)
			testing.expectf(t, f.kind == .None, "%s cut to %d states, step %d: %v %s %v", name, count, f.step, f.kind, f.detail, f.diffs)
		}
	}
}

@(test)
test_traces_cover_the_controller :: proc(t: ^testing.T) {
	ops: bit_set[s3.Ctl_Op]
	causes: bit_set[s3.Ctl_Cause]
	effects: bit_set[s3.Upload_Effect]
	aborts: bit_set[s3.Upload_Abort]
	for name in RUNS {
		tr: q.Trace
		if !testing.expect(t, q.parse_trace(&tr, transmute([]u8)load(t, name), context.allocator) == nil, name) { continue }
		defer q.destroy_trace(&tr)
		for v in tr.states {
			row := v.(q.Record)
			act, ae := decode_action(row, context.temp_allocator)
			e, ee := decode_expected(row, context.temp_allocator)
			if !testing.expect(t, ae == nil && ee == nil, name) { continue }
			if ev, ok := act.(s3.Ctl_Event); ok { ops += {ev.op} }
			for c in s3.Ctl_Cause { if cause_name(c) == e.cause { causes += {c} } }
			for x in s3.Upload_Effect { if effect_name(x) == e.effect { effects += {x} } }
			for a in s3.Upload_Abort { if abort_name(a) == e.abort { aborts += {a} } }
		}
	}
	testing.expect_value(t, ~ops, bit_set[s3.Ctl_Op]{})
	testing.expect_value(t, ~causes, bit_set[s3.Ctl_Cause]{})
	testing.expect_value(t, ~effects, bit_set[s3.Upload_Effect]{})
	testing.expect_value(t, ~aborts, bit_set[s3.Upload_Abort]{})
}

// ---- wrong executors: each differs from the shipped step in one thing

Step :: proc(s: ^State, act: Action) -> bool

// swapped gives the controller a changed event.
swapped :: proc(s: ^State, act: Action, change: proc(ev: ^s3.Ctl_Event)) -> bool {
	ev, ok := act.(s3.Ctl_Event)
	if ok { change(&ev) }
	return ok && apply_step(s, ev)
}

busy_cancel :: proc(s: ^State, act: Action) -> bool {
	return swapped(s, act, proc(ev: ^s3.Ctl_Event) { if ev.op == .Cancel { ev.flag = false } })
}

lost_is_rejected :: proc(s: ^State, act: Action) -> bool {
	return swapped(s, act, proc(ev: ^s3.Ctl_Event) { if ev.op == .Create_Result && ev.res == .Lost { ev.res = .Rejected } })
}

other_part :: proc(s: ^State, act: Action) -> bool {
	return swapped(s, act, proc(ev: ^s3.Ctl_Event) { if ev.op == .Part_Ack { ev.part = 3 - ev.part } })
}

commit_is_success :: proc(s: ^State, act: Action) -> bool {
	return swapped(s, act, proc(ev: ^s3.Ctl_Event) { if ev.op == .Commit_Local { ev.op, ev.res = .Complete_Result, .Ok } })
}

abort_is_done :: proc(s: ^State, act: Action) -> bool {
	return swapped(s, act, proc(ev: ^s3.Ctl_Event) { if ev.op == .Abort_Result { ev.res = .Ok } })
}

no_retries :: proc(s: ^State, act: Action) -> bool {
	cfg, ok := act.(s3.Ctl_Config)
	cfg.retries = 0
	return ok && apply_init(s, cfg)
}

// The controller is not told that the signal ended the request.
cut_is_plain :: proc(s: ^State, act: Action) -> bool {
	return swapped(s, act, proc(ev: ^s3.Ctl_Event) { if ev.op == .Complete_Result { ev.flag = false } })
}

// Every part is counted twice.
acked_twice :: proc(s: ^State, act: Action) -> bool {
	before := s.c.acked_bytes
	if !apply_step(s, act) { return false }
	s.c.acked_bytes += s.c.acked_bytes - before
	return true
}

not_create_only :: proc(s: ^State, act: Action) -> bool {
	cfg, ok := act.(s3.Ctl_Config)
	cfg.create_only = false
	return ok && apply_init(s, cfg)
}

@(test)
test_wrong_executors_are_caught :: proc(t: ^testing.T) {
	cases := [?]struct {
		name, trace: string,
		init, step:  Step,
		at:          int,
		field:       string,
	} {
		{"busy_cancel", "idle_cancel_create_run", apply_init, busy_cancel, 4, "phase"},
		{"lost_is_rejected", "lost_create_run", apply_init, lost_is_rejected, 3, "session"},
		{"other_part", "reverse_run", apply_init, other_part, 6, "acked_set"},
		{"commit_is_success", "commit_local_run", apply_init, commit_is_success, 10, "failed"},
		{"no_retries", "retry_run", no_retries, apply_step, 3, "phase"},
		{"abort_is_done", "abort_failed_run", apply_init, abort_is_done, 11, "abort"},
		{"acked_twice", "reverse_run", apply_init, acked_twice, 6, "acked_bytes"},
		{"cut_is_plain", "cut_complete_run", apply_init, cut_is_plain, 10, "cause"},
		{"not_create_only", "only_own_run", not_create_only, apply_step, 0, "create_only"},
	}
	for c in cases {
		d := driver()
		d.apply_init, d.apply_step = c.init, c.step
		f := tc.run(d, load(t, c.trace))
		defer q.destroy_failure(&f)
		testing.expectf(t, f.kind == .State_Mismatch && f.step == c.at && tc.has(f, c.field), "%s on %s: %v at step %d, %v; want %s at %d", c.name, c.trace, f.kind, f.step, f.diffs, c.field, c.at)
	}
}

Change :: struct {
	trace:    string,
	state:    int,
	old, new: string,
	field:    string, // expected difference; empty when kind says it all
	kind:     q.Failure_Kind,
}

check_changes :: proc(t: ^testing.T, cases: []Change) {
	for c in cases {
		text, ok := tc.changed(load(t, c.trace), c.state, c.old, c.new)
		if !testing.expectf(t, ok, "%s state %d has no %s", c.trace, c.state, c.old) { continue }
		f := tc.run(driver(), text)
		defer q.destroy_failure(&f)
		testing.expectf(t, f.kind == c.kind && (c.field == "" || tc.has(f, c.field)), "%s became %s in %s: %v %s %v", c.old, c.new, c.trace, f.kind, f.detail, f.diffs)
	}
}

@(test)
test_changed_expectations_are_caught :: proc(t: ^testing.T) {
	check_changes(t, {
		{"retry_run", 3, `"req_retries":{"#bigint":"1"}`, `"req_retries":{"#bigint":"0"}`, "req_retries", .State_Mismatch},
		{"retry_run", 6, `[{"#bigint":"1"},{"#bigint":"1"}]`, `[{"#bigint":"1"},{"#bigint":"0"}]`, "part_tries[1]", .State_Mismatch},
		{"reverse_run", 6, `"acked_set":{"#set":[{"#bigint":"2"}]}`, `"acked_set":{"#set":[{"#bigint":"1"}]}`, "acked_set", .State_Mismatch},
		{"lost_complete_run", 10, `"effect":"commit_unknown"`, `"effect":"none"`, "effect", .State_Mismatch},
		{"lost_complete_run", 10, `"phase":"aborting"`, `"phase":"failed"`, "phase", .State_Mismatch},
		{"commit_local_run", 10, `"session":"disarmed"`, `"session":"armed"`, "session", .State_Mismatch},
		{"carry_run", 4, `"carry":true`, `"carry":false`, "carry", .State_Mismatch},
		{"changed_run", 10, `"cause":"source_changed"`, `"cause":"source_io"`, "cause", .State_Mismatch},
		{"only_own_run", 10, `"write":"unknown"`, `"write":"none"`, "write", .State_Mismatch},
		{"only_own_run", 11, `"effect":"commit_unknown"`, `"effect":"none"`, "effect", .State_Mismatch},
		{"only_exists_run", 7, `"acked_bytes":{"#bigint":"3"}`, `"acked_bytes":{"#bigint":"2"}`, "acked_bytes", .State_Mismatch},
	})
}

@(test)
test_damaged_traces_are_refused :: proc(t: ^testing.T) {
	check_changes(t, {
		{"single_run", 1, `"op":"authorize"`, `"op":"allow"`, "", .Decode}, // an unknown action
		{"single_run", 1, `"in_res":"ok"`, `"in_res":"fine"`, "", .Decode}, // an unknown result
		{"single_run", 1, `"carry":false,`, ``, "", .Decode}, // a missing field of the record
		{"single_run", 1, `"carry":false`, `"carry":false,"extra":1`, "", .Decode}, // an extra one
		{"single_run", 1, `"carry":false`, `"carry":false,"carry":false`, "", .Parse}, // a repeated one
		{"single_run", 1, `"in_flag2":false,`, ``, "", .Parse}, // a missing variable
		{"single_run", 1, `"acked_set":{"#set":[]}`, `"acked_set":{"#set":[{"#bigint":"31"}]}`, "", .Decode}, // no such part
		{"single_run", 1, `[{"#bigint":"3"},{"#bigint":"0"}]`, `[{"#bigint":"4"},{"#bigint":"0"}]`, "", .Decode}, // no such part
		{"single_run", 1, `"create_only":false,`, ``, "", .Decode}, // a missing field that is new
		{"single_run", 0, `"op":"init"`, `"op":"authorize"`, "", .Action_Rejected}, // no beginning
		{"single_run", 2, `"op":"probe"`, `"op":"init"`, "", .Action_Rejected}, // a second beginning
		{"single_run", 2, `"op":"probe"`, `"op":"begin_complete"`, "", .Action_Rejected}, // not possible here
	})
}
