#+test
package main

import "core:strings"
import "core:testing"

DIR :: "odin/s3/replay_batch/traces/"
RUNS := [?]string {
	"all_run", "some_run", "temporary_run", "silent_run", "both_run", "stranger_run",
	"lost_run", "late_run", "inside_run", "garbled_run", "denied_run", "spent_run",
}

path_of :: proc(name: string) -> string {
	return strings.concatenate({DIR, name, ".itf.json"}, context.temp_allocator)
}

@(test)
checked_in_traces_agree :: proc(t: ^testing.T) {
	hows := [?]string{"dial", "lost", "cut", "busy", "deny", "late", "inside", "garbled", "answer"}
	says := [?]string{"deleted", "denied", "failed", "silent", "both"}
	how_seen: [len(hows)]bool
	say_seen: [len(says)]bool
	for name in RUNS {
		code, field, at, _ := replay_trace(path_of(name))
		testing.expectf(t, code == 0, "%s step %d: %s (exit %d)", name, at, field, code)
		rows, problem, _ := read_rows(path_of(name))
		if !testing.expectf(t, problem == "", "%s: %s", name, problem) { continue }
		testing.expectf(t, rows[len(rows) - 1].phase == "done", "%s stops early", name)
		for row in rows {
			for h, i in hows { how_seen[i] |= row.how == h }
			for w, i in says { say_seen[i] |= row.say[0] == w || row.say[1] == w }
		}
	}
	for h, i in hows { testing.expectf(t, how_seen[i], "no trace has %q", h) }
	for w, i in says { testing.expectf(t, say_seen[i], "no trace says %q", w) }
}

// A trace may stop while the call runs. Every prefix of a right trace is right.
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

// Each wrong executor must be caught by the named comparison.
@(test)
wrong_executors_are_caught :: proc(t: ^testing.T) {
	cases := [?]struct {
		name:     string,
		mutation: Mutation,
		want:     string,
	} {
		{"all_run", .Drops_Entry, "err"},
		{"temporary_run", .Failed_As_Denied, "err"},
		{"lost_run", .Lost_As_Dial, "effect"},
		{"late_run", .One_Retry_Less, "attempts"},
		{"some_run", .Deletes_All, "objects"},
	}
	for item in cases {
		code, field, _, _ := replay_trace(path_of(item.name), item.mutation)
		testing.expectf(t, code == 1 && field == item.want, "%v escaped: exit %d, got %q, want %q", item.mutation, code, field, item.want)
	}
}

// Each value is compared with the shipped code, not copied from the trace.
@(test)
wrong_expectations_are_caught :: proc(t: ^testing.T) {
	cases := [?]struct {
		name, want: string,
		change:     proc(r: ^Row),
	} {
		{"some_run", "err", proc(r: ^Row) { r.err = "Unavailable" }},
		{"some_run", "effect", proc(r: ^Row) { r.effect = "Unknown" }},
		{"some_run", "outcome", proc(r: ^Row) { r.outcome[1] = "Unclear" }},
		{"some_run", "key effect", proc(r: ^Row) { r.effects[1] = "Unknown" }},
		{"some_run", "did", proc(r: ^Row) { r.did[1] = true }},
		{"some_run", "objects", proc(r: ^Row) { r.store[0] = true }},
		{"some_run", "status", proc(r: ^Row) { r.status = 403 }},
		{"some_run", "attempts", proc(r: ^Row) { r.attempts = 2 }},
		{"inside_run", "report", proc(r: ^Row) { r.outcome, r.effects = {"Failed", "Failed"}, {"None", "None"} }},
	}
	for item in cases {
		rows, problem, _ := read_rows(path_of(item.name))
		if !testing.expect_value(t, problem, "") { continue }
		item.change(&rows[len(rows) - 1])
		field, _ := replay_rows(rows, .None)
		testing.expectf(t, field == item.want, "%s: got %q, want %q", item.name, field, item.want)
	}
}
