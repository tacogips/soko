#+build darwin
#+test
package main

import "core:os"
import "core:strings"
import "core:testing"

DIR :: "odin/s3/replay_parallel/traces/"
TRACES := [?]string {
	DIR + "whole_run.itf.json", DIR + "backwards_run.itf.json", DIR + "range_run.itf.json",
	DIR + "range_alone_run.itf.json", DIR + "digest_run.itf.json", DIR + "exhausted_run.itf.json",
	DIR + "changed_run.itf.json", DIR + "other_run.itf.json", DIR + "ignored_run.itf.json",
	DIR + "cancel_run.itf.json", DIR + "cancel_repeat_run.itf.json", DIR + "cancel_last_run.itf.json",
}

@(test)
checked_in_traces_agree :: proc(t: ^testing.T) {
	kinds := [?]string{"ok", "busy", "cut", "changed", "other", "ignored"}
	kind_seen: [len(kinds)]bool
	cancel_busy, cancel_idle, spare_worker, whole, ranged, repeated, exhausted := false, false, false, false, false, false, false
	for path in TRACES {
		code, field, at, _ := replay_trace(path)
		testing.expectf(t, code == 0, "%s step %d: %s (exit %d)", path, at, field, code)
		rows, problem, _ := read_rows(path)
		if !testing.expectf(t, problem == "", "%s: %s", path, problem) { continue }
		for row in rows {
			for kind, i in kinds { kind_seen[i] |= row.kind == kind }
			cancel_busy |= row.act == "cancel" && row.held != {}
			cancel_idle |= row.act == "cancel" && row.held == {}
			temporary := row.kind == "busy" || row.kind == "cut"
			repeated |= temporary && !row.stopped
			exhausted |= temporary && row.stopped
		}
		end := rows[len(rows) - 1]
		testing.expectf(t, end.phase == "done", "%s stops early", path)
		spare_worker |= end.cfg.workers > count_parts(end.cfg)
		whole |= end.cause == {} && !end.cfg.ranged
		ranged |= end.cause == {} && end.cfg.ranged
	}
	for kind, i in kinds { testing.expectf(t, kind_seen[i], "no trace has the answer %q", kind) }
	testing.expect(t, cancel_busy && cancel_idle, "a cancel with and without waiting requests")
	testing.expect(t, spare_worker, "more workers than parts")
	testing.expect(t, whole && ranged, "a whole and a ranged success")
	testing.expect(t, repeated && exhausted, "a repeat and an exhausted part")
}

// A trace may stop while the call runs. Every prefix of a right trace is right.
@(test)
prefixes_agree :: proc(t: ^testing.T) {
	for path in TRACES {
		rows, problem, _ := read_rows(path)
		if !testing.expect_value(t, problem, "") { continue }
		for n in 1 ..< len(rows) {
			code, field, at := replay_rows(rows[:n], .None)
			testing.expectf(t, code == 0, "%s cut to %d states, step %d: %s", path, n, at, field)
		}
	}
}

// Each wrong executor must be caught by the named comparison.
@(test)
wrong_executors_are_caught :: proc(t: ^testing.T) {
	cases := [?]struct {
		path:     string,
		mutation: Mutation,
		want:     string,
	} {
		{DIR + "changed_run.itf.json", .Drop_Fail, "stopped"},
		{DIR + "whole_run.itf.json", .Short_Finish, "received"},
		{DIR + "backwards_run.itf.json", .Other_Part, "held"},
		{DIR + "range_run.itf.json", .Object_Start, "error"},
		{DIR + "cancel_run.itf.json", .Deaf_Cancel, "late"},
		{DIR + "range_alone_run.itf.json", .Extra_Busy, "error"},
	}
	for item in cases {
		code, field, _, _ := replay_trace(item.path, item.mutation)
		testing.expectf(t, code == 1 && field == item.want, "%v on %s: exit %d, got %q, want %q", item.mutation, item.path, code, field, item.want)
	}
}

// Each value is compared with the shipped code, not copied from the trace.
@(test)
wrong_expectations_are_caught :: proc(t: ^testing.T) {
	cases := [?]struct {
		name, pure, call: string, // the field that each half names, "" when it cannot see the change
		back:             int, // states before the last one
		change:           proc(r: ^Row),
	} {
		{"whole_run", "given", "", 2, proc(r: ^Row) { r.given -= 1 }},
		{"whole_run", "finished", "", 2, proc(r: ^Row) { r.finished -= {1} }},
		{"whole_run", "stage", "", 2, proc(r: ^Row) { r.stage[4] = 3 }},
		{"whole_run", "", "dest", 0, proc(r: ^Row) { r.dest[4] = 3 }},
		{"whole_run", "", "dest", 0, proc(r: ^Row) { r.dest = OLD }},
		{"whole_run", "tries", "tries", 0, proc(r: ^Row) { r.tries[1] = 2 }},
		{"changed_run", "held", "held", 2, proc(r: ^Row) { r.held = {0} }},
		{"changed_run", "claimed", "", 0, proc(r: ^Row) { r.claimed = 2 }},
		{"changed_run", "", "part", 0, proc(r: ^Row) { r.cause.part = 3 }},
		{"changed_run", "", "error", 0, proc(r: ^Row) { r.cause.err = "Unavailable" }},
		{"exhausted_run", "", "attempts", 0, proc(r: ^Row) { r.cause.attempts = 1 }},
		{"cancel_run", "", "cancelled", 0, proc(r: ^Row) { r.cause.cancelled = false }},
		{"digest_run", "", "mismatch", 0, proc(r: ^Row) { r.cause.mismatch = false }},
	}
	for item in cases {
		path := strings.concatenate({DIR, item.name, ".itf.json"}, context.temp_allocator)
		rows, problem, _ := read_rows(path)
		if !testing.expect_value(t, problem, "") { continue }
		item.change(&rows[len(rows) - 1 - item.back])
		pure, _ := replay_parts(rows, .None)
		call, _, broken := replay_call(rows, .None, SHORT_LIMIT)
		testing.expectf(t, pure == item.pure && call == item.call && !broken, "%s: got %q and %q, want %q and %q", item.name, pure, call, item.pure, item.call)
	}
}

@(test)
damaged_traces_are_refused :: proc(t: ^testing.T) {
	good, err := os.read_entire_file(DIR + "changed_run.itf.json", context.temp_allocator)
	if !testing.expect(t, err == nil) { return }
	dir, de := os.make_directory_temp("", "parallel-damaged-*", context.temp_allocator)
	if !testing.expect(t, de == nil) { return }
	defer os.remove_all(dir)
	path := strings.concatenate({dir, "/trace.itf.json"}, context.temp_allocator)
	cases := [?][2]string {
		{`"kind":"changed"`, `"kind":"moved"`}, // an unknown name
		{`"kind":"changed"`, `"kind":"changed","extra":1`}, // a new field
		{`"held":`, `"kept":`}, // a renamed variable
		{`"kind":""`, `"kind":"ok"`}, // an answer in a state without one
		{`"act":"init"`, `"act":"rest"`}, // no beginning
		{`"act":"late"`, `"act":"cancel"`}, // a cancel after the stop
		{`"act":"settle"`, `"act":"rest"`}, // a rest before the end
		{`"length":{"#bigint":"5"}`, `"length":{"#bigint":"6"}`}, // a file longer than the object
		{`{"#set":[{"#bigint":"0"},{"#bigint":"1"}]}`, `{"#set":[{"#bigint":"0"},{"#bigint":"0"}]}`}, // a part twice
	}
	for item in cases {
		text, n := strings.replace(string(good), item[0], item[1], 1, context.temp_allocator)
		if !testing.expectf(t, n, "%s is not in the trace", item[0]) { continue }
		testing.expect(t, os.write_entire_file(path, text) == nil)
		code, _, _, _ := replay_trace(path)
		testing.expectf(t, code == 2, "%s became %s: exit %d", item[0], item[1], code)
	}
}
