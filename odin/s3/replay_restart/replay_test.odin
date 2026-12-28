#+build darwin
#+test
package main

import "core:os"
import "core:strings"
import "core:testing"

DIR :: "odin/s3/replay_restart/traces/"
TRACES := [?]string {
	DIR + "calm_run.itf.json", DIR + "off_run.itf.json", DIR + "file_run.itf.json",
	DIR + "shapes_run.itf.json", DIR + "range_run.itf.json", DIR + "no_range_run.itf.json",
	DIR + "back_run.itf.json", DIR + "spent_run.itf.json", DIR + "missing_run.itf.json",
	DIR + "lost_run.itf.json", DIR + "jammed_run.itf.json", DIR + "jammed_cut_run.itf.json",
}

@(test)
checked_in_traces_agree :: proc(t: ^testing.T) {
	kinds := [?]string{"ok", "cut", "missing", "changed", "other"}
	kind_seen: [len(kinds)]bool
	successes: [MAX_RESTARTS + 1]bool
	file, parts, spent, jammed, reshaped := false, false, false, false, false
	for path in TRACES {
		code, field, at, _ := replay_trace(path)
		testing.expectf(t, code == 0, "%s step %d: %s (exit %d)", path, at, field, code)
		rows, problem, _ := read_rows(path)
		if !testing.expectf(t, problem == "", "%s: %s", path, problem) { continue }
		c := rows[0].cfg
		shape := 0 // number of pieces of the last round
		for row in rows {
			for kind, i in kinds { kind_seen[i] |= row.kind == kind }
			if row.act == "pin" && row.phase == "get" {
				pieces := count_pieces(c, row.pinned)
				reshaped |= shape != 0 && pieces != shape
				shape = pieces
			}
		}
		end := rows[len(rows) - 1]
		testing.expectf(t, end.phase == "done", "%s stops early", path)
		file |= c.how == "file"
		parts |= c.how == "parts"
		spent |= c.restarts > 0 && end.left == 0 && end.cause.err == "Precondition_Failed"
		jammed |= end.cause.dirty && end.left > 0 && end.cause.err == "Precondition_Failed"
		if end.cause == {} { successes[end.used] = true }
	}
	for kind, i in kinds { testing.expectf(t, kind_seen[i], "no trace has the answer %q", kind) }
	for seen, n in successes { testing.expectf(t, seen, "no success after %d restarts", n) }
	testing.expect(t, file && parts, "both calls")
	testing.expect(t, spent, "a spent budget")
	testing.expect(t, jammed, "a change whose stage cannot be removed")
	testing.expect(t, reshaped, "a round with another number of pieces")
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
		{DIR + "file_run.itf.json", .Old_Stage, "stage"},
		{DIR + "file_run.itf.json", .Old_Stage_Unseen, "dest"},
		{DIR + "shapes_run.itf.json", .Old_Stage, "stage"},
		{DIR + "shapes_run.itf.json", .Old_Stage_Unseen, "error"},
		{DIR + "shapes_run.itf.json", .One_Less, "error"},
		{DIR + "spent_run.itf.json", .One_More, "request"},
		{DIR + "range_run.itf.json", .New_Bytes, "events"}, // the changed piece was the last one
		{DIR + "jammed_run.itf.json", .Clean, "request"},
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
		back:       int, // states before the last one
		change:     proc(r: ^Row),
	} {
		{"shapes_run", "heads", 0, proc(r: ^Row) { r.heads += 1 }},
		{"shapes_run", "heads", 3, proc(r: ^Row) { r.heads += 1 }},
		{"shapes_run", "used", 0, proc(r: ^Row) { r.used -= 1 }},
		{"shapes_run", "left", 0, proc(r: ^Row) { r.left += 1 }},
		{"shapes_run", "dest", 0, proc(r: ^Row) { r.dest[2] = 2 }},
		{"shapes_run", "dest", 0, proc(r: ^Row) { r.dest = OLD }},
		{"shapes_run", "result", 0, proc(r: ^Row) { r.pinned = 0 }},
		{"shapes_run", "piece", 1, proc(r: ^Row) { r.piece = 0 }},
		{"shapes_run", "stage", 1, proc(r: ^Row) { r.stage[1] = 1 }},
		{"shapes_run", "pinned", 2, proc(r: ^Row) { r.pinned = 1 }},
		{"lost_run", "tries", 1, proc(r: ^Row) { r.tries = 0 }},
		{"missing_run", "part", 0, proc(r: ^Row) { r.cause.part = 1 }},
		{"missing_run", "error", 0, proc(r: ^Row) { r.cause.err = "Unavailable" }},
		{"spent_run", "used", 0, proc(r: ^Row) { r.used = 1 }},
		{"jammed_run", "files", 0, proc(r: ^Row) { r.cause.dirty = false }},
	}
	for item in cases {
		path := strings.concatenate({DIR, item.name, ".itf.json"}, context.temp_allocator)
		rows, problem, _ := read_rows(path)
		if !testing.expect_value(t, problem, "") { continue }
		item.change(&rows[len(rows) - 1 - item.back])
		code, field, _ := replay_rows(rows, .None)
		testing.expectf(t, code == 1 && field == item.want, "%s: exit %d, got %q, want %q", item.name, code, field, item.want)
	}
}

@(test)
damaged_traces_are_refused :: proc(t: ^testing.T) {
	good, err := os.read_entire_file(DIR + "off_run.itf.json", context.temp_allocator)
	if !testing.expect(t, err == nil) { return }
	dir, de := os.make_directory_temp("", "restart-damaged-*", context.temp_allocator)
	if !testing.expect(t, de == nil) { return }
	defer os.remove_all(dir)
	path := strings.concatenate({dir, "/trace.itf.json"}, context.temp_allocator)
	cases := [?][2]string {
		{`"kind":"changed"`, `"kind":"moved"`}, // an unknown name
		{`"kind":"changed"`, `"kind":"changed","extra":1`}, // a new field
		{`"kind":"changed"`, `"kind":"ok"`}, // the pinned version is gone
		{`"heads":`, `"requests":`}, // a renamed variable
		{`"kind":""`, `"kind":"ok"`}, // an answer in a state without one
		{`"act":"init"`, `"act":"rest"`}, // no beginning
		{`"act":"pin"`, `"act":"rest"`}, // a rest before the end
		{`"act":"change","kind":"","version":{"#bigint":"1"}`, `"act":"change","kind":"","version":{"#bigint":"2"}`}, // another version
		{`"changes":{"#bigint":"0"}`, `"changes":{"#bigint":"1"}`}, // a change before the beginning
		{`[{"#bigint":"1"},{"#bigint":"-2"}]`, `[{"#bigint":"0"},{"#bigint":"-2"}]`}, // a unit twice
	}
	for item in cases {
		text, n := strings.replace(string(good), item[0], item[1], 1, context.temp_allocator)
		if !testing.expectf(t, n, "%s is not in the trace", item[0]) { continue }
		testing.expect(t, os.write_entire_file(path, text) == nil)
		code, _, _, _ := replay_trace(path)
		testing.expectf(t, code == 2, "%s became %s: exit %d", item[0], item[1], code)
	}
}
