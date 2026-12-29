#+test
package main

import "core:os"
import "core:strings"
import "core:testing"

DIR :: "odin/s3/replay_cache/traces/"
RUNS := [?]string {
	"hit_run", "changed_run", "during_run", "damaged_run", "cut_run", "alien_run", "removed_run", "other_run", "other_fails_run",
	"blank_run", "odd_run", "weak_run", "deaf_run", "denied_run", "spent_run", "write_run", "jammed_run", "killed_early_run", "killed_late_run",
}

path_of :: proc(name: string) -> string {
	return strings.concatenate({DIR, name, ".itf.json"}, context.temp_allocator)
}

@(test)
checked_in_traces_agree :: proc(t: ^testing.T) {
	acts := [?]string{"call", "answer", "store", "replace", "damage"} // "rest" changes nothing: raven verify has it
	kinds := [?]string{
		"serve", "weak", "deaf", "other", "blank", "odd", "busy", "lost", "gone", "denied",
		"ok", "sync", "close", "rename", "jammed", "killed_early", "killed_late", "flip", "cut", "alien", "remove",
	}
	act_seen: [len(acts)]bool
	kind_seen: [len(kinds)]bool
	for name in RUNS {
		code, field, at, _ := replay_trace(path_of(name))
		testing.expectf(t, code == 0, "%s step %d: %s (exit %d)", name, at, field, code)
		rows, problem, _ := read_rows(path_of(name))
		if !testing.expectf(t, problem == "", "%s: %s", name, problem) { continue }
		for row in rows {
			for x, i in acts { act_seen[i] |= row.act == x }
			for x, i in kinds { kind_seen[i] |= row.how == x }
		}
		testing.expectf(t, rows[len(rows) - 1].phase == "idle", "%s stops early", name)
	}
	for x, i in acts { testing.expectf(t, act_seen[i], "no trace has the action %q", x) }
	for x, i in kinds { testing.expectf(t, kind_seen[i], "no trace has %q", x) }
}

// A trace may stop while a call runs. Every prefix of a right trace is right.
@(test)
prefixes_agree :: proc(t: ^testing.T) {
	for name in RUNS {
		rows, problem, _ := read_rows(path_of(name))
		if !testing.expect_value(t, problem, "") { continue }
		for n in 1 ..< len(rows) {
			field, at := replay_rows(rows[:n], .None)
			testing.expectf(t, field == "", "%s cut to %d states, step %d: %s", name, n, at, field)
		}
	}
}

// Each wrong world must be caught by the named comparison.
@(test)
wrong_executors_are_caught :: proc(t: ^testing.T) {
	cases := [?]struct {
		name:     string,
		mutation: Mutation,
		want:     string,
	} {
		{"changed_run", .Always_Same, "out"},
		{"hit_run", .Never_Same, "hit"},
		{"damaged_run", .No_Flip, "asked"}, // the tag of the entry is sent
		{"cut_run", .No_Flip, "asked"},
		{"jammed_run", .No_Fault, "stored"},
		{"killed_early_run", .No_Fault, "left"}, // the result is thrown away: only the disk shows it
		{"changed_run", .Never_Replaced, "out"},
		{"hit_run", .Other_Key, "request"},
	}
	for item in cases {
		code, field, _, _ := replay_trace(path_of(item.name), item.mutation)
		testing.expectf(t, code == 1 && field == item.want, "%v on %s: exit %d, got %q, want %q", item.mutation, item.name, code, field, item.want)
	}
}

// Each value of the last state is compared with the client, not copied from the trace.
@(test)
wrong_expectations_are_caught :: proc(t: ^testing.T) {
	cases := [?]struct {
		name, want: string,
		change:     proc(r: ^Row),
	} {
		{"changed_run", "out", proc(r: ^Row) { r.out = 1 }},
		{"hit_run", "hit", proc(r: ^Row) { r.hit = false }},
		{"hit_run", "err", proc(r: ^Row) { r.err = "Unavailable" }},
		{"spent_run", "err", proc(r: ^Row) { r.err = "" }},
		{"spent_run", "tries", proc(r: ^Row) { r.tries = 1 }},
		{"spent_run", "sends", proc(r: ^Row) { r.sends = 1 }},
		{"other_fails_run", "tries", proc(r: ^Row) { r.tries = 2 }},
		{"damaged_run", "stored", proc(r: ^Row) { r.stored = false }},
		{"damaged_run", "trouble", proc(r: ^Row) { r.trouble = "" }},
		{"jammed_run", "trouble", proc(r: ^Row) { r.trouble = "Write_Failed" }},
		{"jammed_run", "left", proc(r: ^Row) { r.left = 0 }},
		{"jammed_run", "disk", proc(r: ^Row) { r.disk.v = 2 }},
		{"write_run", "disk", proc(r: ^Row) { r.disk = {"bad", 0} }},
		{"changed_run", "version", proc(r: ^Row) { r.version = 1 }},
	}
	for item in cases {
		rows, problem, _ := read_rows(path_of(item.name))
		if !testing.expect_value(t, problem, "") { continue }
		item.change(&rows[len(rows) - 1])
		field, _ := replay_rows(rows, .None)
		testing.expectf(t, field == item.want, "%s: got %q, want %q", item.name, field, item.want)
	}
}

@(test)
damaged_traces_are_refused :: proc(t: ^testing.T) {
	dir, de := os.make_directory_temp("", "cache-damaged-*", context.temp_allocator)
	if !testing.expect(t, de == nil) { return }
	defer os.remove_all(dir)
	path := strings.concatenate({dir, "/trace.itf.json"}, context.temp_allocator)
	cases := [?][3]string {
		{"changed_run", `"how":"serve"`, `"how":"slow"`}, // an unknown name
		{"changed_run", `"how":"serve"`, `"how":"serve","extra":1`}, // a new field
		{"changed_run", `"act":"answer"`, `"act":"rest"`}, // a kind that its action does not have
		{"changed_run", `"act":"answer","how":"serve"`, `"act":"store","how":"ok"`}, // a store without an answer
		{"changed_run", `"left":`, `"rest":`}, // a renamed variable
		{"changed_run", `"act":"init"`, `"act":"call"`}, // no beginning
		{"changed_run", `"act":"replace"`, `"act":"rest"`}, // the object changes on its own
		{"changed_run", `"version":{"#bigint":"2"}`, `"version":{"#bigint":"1"}`}, // a replacement that changes nothing
		{"changed_run", `"disk":{"v":{"#bigint":"1"},"what":"good"}`, `"disk":{"v":{"#bigint":"0"},"what":"good"}`}, // whole, but of no version
		{"damaged_run", `"how":"flip"`, `"how":"remove"`}, // the entry is still there
		{"other_run", `"how":"other"`, `"how":"blank"`}, // for a version that is not the present one
		{"odd_run", `"how":"odd"`, `"how":"deaf"`}, // without a condition
	}
	for item in cases {
		good, err := os.read_entire_file(path_of(item[0]), context.temp_allocator)
		if !testing.expect(t, err == nil) { continue }
		text, n := strings.replace(string(good), item[1], item[2], 1, context.temp_allocator)
		if !testing.expectf(t, n, "%s is not in the trace", item[1]) { continue }
		testing.expect(t, os.write_entire_file(path, text) == nil)
		code, _, _, _ := replay_trace(path)
		testing.expectf(t, code == 2, "%s became %s: exit %d", item[1], item[2], code)
	}
}
