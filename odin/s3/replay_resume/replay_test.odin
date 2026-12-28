#+build darwin
#+test
package main

import "core:os"
import "core:strings"
import "core:testing"

DIR :: "odin/s3/replay_resume/traces/"
TRACES := [?]string {
	DIR + "again_run.itf.json", DIR + "dead_run.itf.json", DIR + "lost_bytes_run.itf.json",
	DIR + "lost_entry_run.itf.json", DIR + "changed_run.itf.json", DIR + "shorter_run.itf.json",
	DIR + "back_run.itf.json", DIR + "range_run.itf.json", DIR + "digest_run.itf.json", DIR + "left_run.itf.json",
	DIR + "fault_run.itf.json",
}

@(test)
checked_in_traces_agree :: proc(t: ^testing.T) {
	events := [?][2]string {
		{"change", ""}, {"call", ""}, {"answer", "ok"}, {"answer", "cut"}, {"answer", "changed"},
		{"die", ""}, {"settle", ""}, {"settle", "left"}, {"settle", "fault"}, {"lose", ""},
	}
	event_seen: [len(events)]bool
	reused: [PARTS]bool // the first, a middle and the last part of a call
	after: [MAX_CALLS]bool // a success after so many failed calls
	lost: [2]bool // an entry, bytes
	wrong := false
	for path in TRACES {
		code, field, at, _ := replay_trace(path)
		testing.expectf(t, code == 0, "%s step %d: %s (exit %d)", path, at, field, code)
		rows, problem, _ := read_rows(path)
		if !testing.expectf(t, problem == "", "%s: %s", path, problem) { continue }
		failures := 0
		for row in rows {
			for event, i in events { event_seen[i] |= row.last.act == event[0] && row.last.kind == event[1] }
			if row.last.act == "lose" { lost[1 if row.last.data else 0] = true }
			if row.phase != "idle" || row.last.act == "change" || row.last.act == "lose" || row.calls == 0 { continue }
			if row.err != "" {
				failures += 1
				wrong |= row.err == "Invalid_Response"
				continue
			}
			after[failures] = true
			failures = 0
			for k, p in row.kept {
				if k { reused[0 if p == 0 else 2 if p == parts_of(row.name) - 1 else 1] = true }
			}
		}
		testing.expectf(t, rows[len(rows) - 1].phase == "idle", "%s stops early", path)
	}
	for event, i in events { testing.expectf(t, event_seen[i], "no trace has the event %v", event) }
	for seen, n in after { testing.expectf(t, seen, "no success after %d failed calls", n) }
	testing.expect(t, reused[0] && reused[1], "the first part and a middle one are taken from the disk")
	testing.expect(t, reused[2], "the last part is taken from the disk")
	testing.expect(t, lost[0] && lost[1] && wrong, "lost bytes, a lost entry and a wrong digest")
}

// A trace may stop while a call runs. Every prefix of a right trace is right.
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
		{DIR + "lost_bytes_run.itf.json", .No_Damage, "request"},
		{DIR + "lost_entry_run.itf.json", .No_Damage, "request"},
		{DIR + "again_run.itf.json", .More_Damage, "request"},
		{DIR + "changed_run.itf.json", .Same_Tag, "request"},
		{DIR + "dead_run.itf.json", .Wipe, "request"},
		{DIR + "left_run.itf.json", .No_Deny, "leftover"},
		{DIR + "fault_run.itf.json", .No_Deny, "error"},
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
		name, want: string,
		at:         int,
		change:     proc(r: ^Row),
	} {
		{"again_run", "dest", 7, proc(r: ^Row) { r.dest[2] = 12 }},
		{"again_run", "dest", 7, proc(r: ^Row) { r.dest = OLD }},
		{"again_run", "gets", 7, proc(r: ^Row) { r.gets[1] = true }},
		{"again_run", "gets", 5, proc(r: ^Row) { r.gets = {} }},
		{"again_run", "kept", 5, proc(r: ^Row) { r.kept[1] = false }},
		{"again_run", "reused", 7, proc(r: ^Row) { r.kept[1] = false }},
		{"again_run", "result", 7, proc(r: ^Row) { r.shown = 10 }},
		{"again_run", "request", 5, proc(r: ^Row) { r.at = 0 }},
		{"again_run", "data", 4, proc(r: ^Row) { r.data[2] = 2 }},
		{"again_run", "files", 4, proc(r: ^Row) { r.data, r.table = NOTHING, NO_ENTRY }},
		{"again_run", "error", 4, proc(r: ^Row) { r.err = "Precondition_Failed" }},
		{"again_run", "part", 4, proc(r: ^Row) { r.at = 1 }},
		{"digest_run", "error", 5, proc(r: ^Row) { r.err = "" }},
		{"digest_run", "files", 5, proc(r: ^Row) { r.data = {0, 1, 2} }},
		{"fault_run", "error", 5, proc(r: ^Row) { r.err = "" }},
		{"fault_run", "data", 5, proc(r: ^Row) { r.data[2] = 12 }},
		{"left_run", "files", 5, proc(r: ^Row) { r.table = NO_ENTRY }},
		{"left_run", "files", 5, proc(r: ^Row) { r.last.kind = "" }},
	}
	for item in cases {
		path := strings.concatenate({DIR, item.name, ".itf.json"}, context.temp_allocator)
		rows, problem, _ := read_rows(path)
		if !testing.expect_value(t, problem, "") { continue }
		item.change(&rows[item.at])
		code, field, _ := replay_rows(rows, .None)
		testing.expectf(t, code == 1 && field == item.want, "%s state %d: exit %d, got %q, want %q", item.name, item.at, code, field, item.want)
	}
}

@(test)
damaged_traces_are_refused :: proc(t: ^testing.T) {
	good, err := os.read_entire_file(DIR + "lost_bytes_run.itf.json", context.temp_allocator)
	if !testing.expect(t, err == nil) { return }
	dir, de := os.make_directory_temp("", "resume-damaged-*", context.temp_allocator)
	if !testing.expect(t, de == nil) { return }
	defer os.remove_all(dir)
	path := strings.concatenate({dir, "/trace.itf.json"}, context.temp_allocator)
	cases := [?][2]string {
		{`"kind":"ok"`, `"kind":"fine"`}, // an unknown name
		{`"kind":"ok"`, `"kind":"ok","extra":1`}, // a new field
		{`"kind":"ok"`, `"kind":"changed"`}, // the object is still the same
		{`"kind":"ok"`, `"kind":"left"`}, // not an answer
		{`"calls":`, `"count":`}, // a renamed variable
		{`"act":"init"`, `"act":"rest"`}, // no beginning
		{`"act":"call"`, `"act":"rest"`}, // a rest before the last call
		{`"act":"die"`, `"act":"settle"`}, // a part is missing
		{`"act":"lose"`, `"act":"die"`}, // no call is running
		{`"calls":{"#bigint":"0"}`, `"calls":{"#bigint":"1"}`}, // a call before the beginning
		{`"gets":{"#set":[{"#bigint":"0"}]}`, `"gets":{"#set":[{"#bigint":"0"},{"#bigint":"0"}]}`}, // a part twice
		{`"fresh":{"#set":[{"#bigint":"0"},{"#bigint":"1"}]}`, `"fresh":{"#set":[{"#bigint":"3"}]}`}, // no such part
	}
	for item in cases {
		text, n := strings.replace(string(good), item[0], item[1], 1, context.temp_allocator)
		if !testing.expectf(t, n, "%s is not in the trace", item[0]) { continue }
		testing.expect(t, os.write_entire_file(path, text) == nil)
		code, _, _, _ := replay_trace(path)
		testing.expectf(t, code == 2, "%s became %s: exit %d", item[0], item[1], code)
	}
}
