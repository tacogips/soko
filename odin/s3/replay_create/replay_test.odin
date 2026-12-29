#+build darwin
#+test
package main

import "core:os"
import "core:strings"
import "core:testing"

DIR :: "odin/s3/replay_create/traces/"
RUNS := [?]string {
	"made_run", "small_run", "exists_run", "small_exists_run", "rival_run", "own_run", "small_own_run",
	"lost_run", "gone_run", "conflict_run", "unknown_run", "spent_run", "cancel_run", "denied_run",
}

path_of :: proc(name: string) -> string {
	return strings.concatenate({DIR, name, ".itf.json"}, context.temp_allocator)
}

@(test)
checked_in_traces_agree :: proc(t: ^testing.T) {
	hows := [?]string{"answer", "embedded", "lost", "busy", "deny", "conflict", "unknown"}
	refusals := [?]string{"None", "Exists", "Conflict", "Unsupported"}
	effects := [?]string{"None", "Commit_Unknown", "Committed"}
	aborts := [?]string{"Unneeded", "Succeeded", "Failed", "Unknown"}
	how_seen: [len(hows)]bool
	refusal_seen: [len(refusals)]bool
	effect_seen: [len(effects)]bool
	abort_seen: [len(aborts)]bool
	for name in RUNS {
		code, field, at, _ := replay_trace(path_of(name))
		testing.expectf(t, code == 0, "%s step %d: %s (exit %d)", name, at, field, code)
		rows, problem, _ := read_rows(path_of(name))
		if !testing.expectf(t, problem == "", "%s: %s", name, problem) { continue }
		for row in rows { for h, i in hows { how_seen[i] |= row.act == "commit" && row.how == h } }
		end := rows[len(rows) - 1]
		testing.expectf(t, end.phase == "done", "%s stops early", name)
		for x, i in refusals { refusal_seen[i] |= end.refusal == x }
		for x, i in effects { effect_seen[i] |= end.effect == x }
		for x, i in aborts { abort_seen[i] |= end.abort == x }
	}
	for x, i in hows { testing.expectf(t, how_seen[i], "no trace has %q", x) }
	for x, i in refusals { testing.expectf(t, refusal_seen[i], "no trace has the refusal %q", x) }
	for x, i in effects { testing.expectf(t, effect_seen[i], "no trace has the effect %q", x) }
	for x, i in aborts { testing.expectf(t, abort_seen[i], "no trace has the abort %q", x) }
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
		{"exists_run", .Condition_Dropped, "object"},
		{"own_run", .Not_Create_Only, "effect"},
		{"small_run", .Busy_Without_Document, "attempts"},
		{"small_run", .Busy_Does_Work, "object"},
		{"own_run", .Always_Removed, "abort"},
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
		back:       int, // states before the last one
		change:     proc(r: ^Row),
	} {
		{"exists_run", "refusal", 0, proc(r: ^Row) { r.refusal = "Conflict" }},
		{"exists_run", "err", 0, proc(r: ^Row) { r.err = "Http_Error" }},
		{"exists_run", "abort", 0, proc(r: ^Row) { r.abort = "Unknown" }},
		{"exists_run", "object", 1, proc(r: ^Row) { r.store = "ours" }},
		{"own_run", "effect", 0, proc(r: ^Row) { r.effect = "None" }},
		{"own_run", "applied", 2, proc(r: ^Row) { r.applied = false }},
		{"own_run", "open", 2, proc(r: ^Row) { r.open = true }},
		{"own_run", "replaced", 1, proc(r: ^Row) { r.replaced = true }},
		{"cancel_run", "cancelled", 0, proc(r: ^Row) { r.cancelled = false }},
		{"made_run", "effect", 0, proc(r: ^Row) { r.effect = "Commit_Unknown" }},
		{"made_run", "err", 0, proc(r: ^Row) { r.err = "Unavailable" }},
		{"spent_run", "attempts", 0, proc(r: ^Row) { r.attempts = 1 }},
		{"small_run", "attempts", 1, proc(r: ^Row) { r.phase = "done" }},
	}
	for item in cases {
		rows, problem, _ := read_rows(path_of(item.name))
		if !testing.expect_value(t, problem, "") { continue }
		item.change(&rows[len(rows) - 1 - item.back])
		if rows[len(rows) - 1].act == "rest" { rows = rows[:len(rows) - 1]; item.change(&rows[len(rows) - 1]) }
		if item.name == "small_run" { rows = rows[:len(rows) - 1] }
		field, _ := replay_rows(rows, .None)
		testing.expectf(t, field == item.want, "%s: got %q, want %q", item.name, field, item.want)
	}
}

@(test)
damaged_traces_are_refused :: proc(t: ^testing.T) {
	good, err := os.read_entire_file(path_of("own_run"), context.temp_allocator)
	if !testing.expect(t, err == nil) { return }
	dir, de := os.make_directory_temp("", "create-damaged-*", context.temp_allocator)
	if !testing.expect(t, de == nil) { return }
	defer os.remove_all(dir)
	path := strings.concatenate({dir, "/trace.itf.json"}, context.temp_allocator)
	cases := [?][2]string {
		{`"how":"busy"`, `"how":"slow"`}, // an unknown name
		{`"how":"busy"`, `"how":"busy","extra":1`}, // a new field
		{`"how":"busy"`, `"how":"deny"`}, // work that this answer cannot hide
		{`"refusal":`, `"reason":`}, // a renamed variable
		{`"act":"init"`, `"act":"rest"`}, // no beginning
		{`"act":"commit"`, `"act":"clean"`}, // removed while the call runs
		{`"act":"clean"`, `"act":"commit"`}, // a request after the refusal
		{`"applied":false`, `"applied":true`}, // done before the beginning
		{`"retries":{"#bigint":"2"}`, `"retries":{"#bigint":"1"}`}, // another configuration
	}
	for item in cases {
		text, n := strings.replace(string(good), item[0], item[1], 1, context.temp_allocator)
		if !testing.expectf(t, n, "%s is not in the trace", item[0]) { continue }
		testing.expect(t, os.write_entire_file(path, text) == nil)
		code, _, _, _ := replay_trace(path)
		testing.expectf(t, code == 2, "%s became %s: exit %d", item[0], item[1], code)
	}
}
