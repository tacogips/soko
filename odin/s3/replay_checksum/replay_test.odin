#+build darwin
#+test
package main

import "core:os"
import "core:strings"
import "core:testing"

DIR :: "odin/s3/replay_checksum/traces/"
NAMES := [?]string {
	"bytes", "file", "parts", "damaged_bytes", "damaged_file", "damaged_part", "wrong_value", "none", "composite",
	"composite_file", "bad_head", "bad_bytes", "off", "range", "changed", "spent", "during", "lost",
}

path_of :: proc(name: string) -> string {
	return strings.concatenate({DIR, name, "_run.itf.json"}, context.temp_allocator)
}

@(test)
checked_in_traces_agree :: proc(t: ^testing.T) {
	seen: map[string]bool
	defer delete(seen)
	for name in NAMES {
		code, field, at, _ := replay_trace(path_of(name))
		testing.expectf(t, code == 0, "%s step %d: %s (exit %d)", name, at, field, code)
		rows, problem, _ := read_rows(path_of(name))
		if !testing.expectf(t, problem == "", "%s: %s", name, problem) { continue }
		c := rows[0].cfg
		seen[c.how], seen[c.ask] = true, true
		for row in rows {
			seen[row.act], seen[row.kind] = true, true
			if row.act == "answer" && c.ask == "whole" { seen[c.says[row.pinned]] = true }
			if row.act == "pin" && row.said == "bad" { seen["bad head"] = true }
		}
		end := rows[len(rows) - 1]
		testing.expectf(t, end.phase == "done", "%s stops early", name)
		seen[end.out.seen], seen[end.out.err] = true, true
		seen["restart"] |= end.out.err == "" && end.left < c.restarts
		seen["left"] |= end.out.differs && end.left > 0
	}
	wanted := [?]string {
		"bytes", "file", "parts", "off", "whole", "range", "init", "change", "pin", "answer", "rest",
		"ok", "cut", "damaged", "changed", "none", "right", "wrong", "bad", "bad head", "restart", "left",
		"Not_Checked", "Verified", "None_Sent", "Not_Whole", "Invalid_Response", "Unavailable", "Precondition_Failed",
	}
	for name in wanted { testing.expectf(t, seen[name], "no trace has %q", name) }
}

// A trace may stop while the call runs. Every prefix of a right trace is right.
@(test)
prefixes_agree :: proc(t: ^testing.T) {
	for name in NAMES {
		rows, problem, _ := read_rows(path_of(name))
		if !testing.expect_value(t, problem, "") { continue }
		for n in 1 ..< len(rows) {
			code, field, at := replay_rows(rows[:n], .None)
			testing.expectf(t, code == 0, "%s cut to %d states, step %d: %s", name, n, at, field)
		}
	}
}

// Each wrong executor must be caught by the named comparison.
@(test)
wrong_executors_are_caught :: proc(t: ^testing.T) {
	cases := [?]struct {
		name:     string,
		mutation: Mutation,
		want:     string,
	} {
		{"damaged_bytes", .Undamaged, "err"},
		{"damaged_file", .Undamaged, "err"},
		{"damaged_part", .Undamaged, "err"},
		{"off", .Undamaged, "dest"},
		{"changed", .First_Value, "err"},
		{"bytes", .Silent, "seen"},
		{"file", .Silent, "seen"},
		{"bad_head", .Silent, "request"}, // the client goes on
		{"composite", .Full, "seen"},
		{"composite_file", .Full, "seen"},
		{"off", .Ask, "request"},
		{"bytes", .Do_Not_Ask, "request"},
		{"file", .Do_Not_Ask, "request"},
		{"parts", .Do_Not_Ask, "request"},
	}
	for item in cases {
		code, field, _, _ := replay_trace(path_of(item.name), item.mutation)
		testing.expectf(t, code == 1 && field == item.want, "%v on %s: exit %d, got %q, want %q", item.mutation, item.name, code, field, item.want)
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
		{"wrong_value", "err", 0, proc(r: ^Row) { r.out.err = "" }},
		{"spent", "err", 0, proc(r: ^Row) { r.out.err = "Unavailable" }},
		{"file", "seen", 0, proc(r: ^Row) { r.out.seen = "None_Sent" }},
		{"composite", "seen", 0, proc(r: ^Row) { r.out.seen = "Verified" }},
		{"range", "seen", 0, proc(r: ^Row) { r.out.seen = "Verified" }},
		{"lost", "seen", 0, proc(r: ^Row) { r.out.seen = "None_Sent" }},
		{"wrong_value", "differs", 0, proc(r: ^Row) { r.out.differs = false }},
		{"bad_bytes", "differs", 0, proc(r: ^Row) { r.out.differs = true }},
		{"bad_head", "differs", 0, proc(r: ^Row) { r.out.differs = true }},
		{"bytes", "differs", 0, proc(r: ^Row) { r.out.differs = true }},
		{"bytes", "dest", 0, proc(r: ^Row) { r.dest.at[1] = 11 }},
		{"bytes", "dest", 0, proc(r: ^Row) { r.dest = {1, {0 = OLD}} }},
		{"file", "dest", 0, proc(r: ^Row) { r.dest = {1, {0 = OLD}} }},
		{"off", "dest", 0, proc(r: ^Row) { r.dest.at[1] = 1 }},
		{"damaged_file", "dest", 0, proc(r: ^Row) { r.dest = {2, {0, 501}} }},
		{"damaged_bytes", "dest", 0, proc(r: ^Row) { r.dest = {2, {0, 501}} }},
		{"changed", "left", 0, proc(r: ^Row) { r.left = 1 }},
		{"damaged_file", "left", 0, proc(r: ^Row) { r.left = 0 }},
		{"changed", "result", 0, proc(r: ^Row) { r.pinned = 0 }},
		{"changed", "pinned", 2, proc(r: ^Row) { r.pinned = 0 }},
		{"lost", "tries", 1, proc(r: ^Row) { r.tries = 0 }},
		{"parts", "request", 1, proc(r: ^Row) { r.stage.n = 0 }},
	}
	for item in cases {
		rows, problem, _ := read_rows(path_of(item.name))
		if !testing.expect_value(t, problem, "") { continue }
		item.change(&rows[len(rows) - 1 - item.back])
		code, field, _ := replay_rows(rows, .None)
		testing.expectf(t, code == 1 && field == item.want, "%s: exit %d, got %q, want %q", item.name, code, field, item.want)
	}
}

@(test)
damaged_traces_are_refused :: proc(t: ^testing.T) {
	good, err := os.read_entire_file(path_of("changed"), context.temp_allocator)
	if !testing.expect(t, err == nil) { return }
	dir, de := os.make_directory_temp("", "checksum-damaged-*", context.temp_allocator)
	if !testing.expect(t, de == nil) { return }
	defer os.remove_all(dir)
	path := strings.concatenate({dir, "/trace.itf.json"}, context.temp_allocator)
	cases := [?][2]string {
		{`"kind":"changed"`, `"kind":"moved"`}, // an unknown name
		{`"kind":"changed"`, `"kind":"changed","extra":1`}, // a new field
		{`"kind":"changed"`, `"kind":"ok"`}, // the pinned version is gone
		{`"kind":"ok"`, `"kind":"changed"`}, // it is still there
		{`"kind":""`, `"kind":"ok"`}, // an answer in a state without one
		{`"misses":`, `"failures":`}, // a renamed variable
		{`"act":"init"`, `"act":"rest"`}, // no beginning
		{`"act":"pin"`, `"act":"rest"`}, // a rest before the end
		{`"act":"pin"`, `"act":"change"`}, // nothing was replaced
		{`"says1":"right"`, `"says1":"wrong"`}, // the call changes on its way
		{`"seen":""`, `"seen":"Seen"`},
		{`"differs":false`, `"differs":0`},
		{`"changes":{"#bigint":"0"}`, `"changes":{"#bigint":"1"}`}, // a change before the beginning
		{`"dest":[{"#bigint":"-2"}]`, `"dest":[{"#bigint":"-1"}]`}, // no such unit
		{`"dest":[{"#bigint":"-2"}]`, `"dest":[]`}, // a file that is not the old one
	}
	for item in cases {
		text, n := strings.replace(string(good), item[0], item[1], 1, context.temp_allocator)
		if !testing.expectf(t, n, "%s is not in the trace", item[0]) { continue }
		testing.expect(t, os.write_entire_file(path, text) == nil)
		code, _, _, _ := replay_trace(path)
		testing.expectf(t, code == 2, "%s became %s: exit %d", item[0], item[1], code)
	}
}
