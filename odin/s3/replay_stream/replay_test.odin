#+test
package main

import "core:os"
import "core:strings"
import "core:testing"

DIR :: "odin/s3/replay_stream/traces/"
RUNS := [?]string {
	"whole_run", "fresh_run", "cut_run", "cut_last_run", "spent_run", "garbled_run", "garbled_early_run",
	"short_run", "large_run", "range_run", "range_other_run", "changed_run", "gone_run", "same_run", "trust_run",
	"stop_run", "stop_last_run", "refuse_run", "unsized_run", "empty_run", "empty_refuse_run",
}

path_of :: proc(name: string) -> string {
	return strings.concatenate({DIR, name, ".itf.json"}, context.temp_allocator)
}

@(test)
checked_in_traces_agree :: proc(t: ^testing.T) {
	acts := [?]string{"refuse", "accept", "piece", "break", "end", "rest"}
	hows := [?]string{"dial", "trust", "busy", "gone", "changed", "same", "other", "large", "cut", "garbled"}
	says := [?]string{"go", "stop", "refuse"}
	act_seen: [len(acts)]bool
	how_seen: [len(hows)]bool
	say_seen: [len(says)]bool
	for name in RUNS {
		code, field, at, _ := replay_trace(path_of(name))
		testing.expectf(t, code == 0, "%s step %d: %s (exit %d)", name, at, field, code)
		rows, problem, _ := read_rows(path_of(name))
		if !testing.expectf(t, problem == "", "%s: %s", name, problem) { continue }
		for row in rows {
			for x, i in acts { act_seen[i] |= row.act == x }
			for x, i in hows { how_seen[i] |= row.how == x }
			for x, i in says { say_seen[i] |= row.say == x }
		}
		testing.expectf(t, rows[len(rows) - 1].phase == "done", "%s stops early", name)
	}
	for x, i in acts { testing.expectf(t, act_seen[i], "no trace has the action %q", x) }
	for x, i in hows { testing.expectf(t, how_seen[i], "no trace has %q", x) }
	for x, i in says { testing.expectf(t, say_seen[i], "no caller says %q", x) }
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
		{"whole_run", .Piece_Lost, "heard"},
		{"fresh_run", .Other_Version, "heard"},
		{"stop_run", .Never_Stops, "say"},
		{"refuse_run", .Never_Stops, "heard"},
		{"short_run", .No_Length, "err"},
		{"large_run", .No_Max, "decision"},
		{"whole_run", .Half_Sleep, "wait"},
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
		{"cut_run", "err", proc(r: ^Row) { r.err = "Invalid_Response" }},
		{"whole_run", "err", proc(r: ^Row) { r.err = "Unavailable" }},
		{"cut_run", "delivered", proc(r: ^Row) { r.n_heard = 0 }},
		{"whole_run", "delivered", proc(r: ^Row) { r.n_heard = 2 }},
		{"cut_run", "heard", proc(r: ^Row) { r.heard[0].i = 1 }},
		{"fresh_run", "told", proc(r: ^Row) { r.told[0] = 1 }},
		{"fresh_run", "told", proc(r: ^Row) { r.tell_try = 1 }},
		{"spent_run", "told", proc(r: ^Row) { r.told[0], r.n_told, r.tell_try = 1, 1, 1 }},
		{"spent_run", "tries", proc(r: ^Row) { r.tries = 1 }},
		{"gone_run", "status", proc(r: ^Row) { r.status = 503 }},
		{"spent_run", "wait", proc(r: ^Row) { r.wait = 50 }},
		{"stop_run", "cancelled", proc(r: ^Row) { r.cancelled = false }},
	}
	for item in cases {
		rows, problem, _ := read_rows(path_of(item.name))
		if !testing.expect_value(t, problem, "") { continue }
		if rows[len(rows) - 1].act == "rest" { rows = rows[:len(rows) - 1] }
		item.change(&rows[len(rows) - 1])
		field, _ := replay_rows(rows, .None)
		testing.expectf(t, field == item.want, "%s: got %q, want %q", item.name, field, item.want)
	}
}

@(test)
damaged_traces_are_refused :: proc(t: ^testing.T) {
	good, err := os.read_entire_file(path_of("whole_run"), context.temp_allocator)
	if !testing.expect(t, err == nil) { return }
	dir, de := os.make_directory_temp("", "stream-damaged-*", context.temp_allocator)
	if !testing.expect(t, de == nil) { return }
	defer os.remove_all(dir)
	path := strings.concatenate({dir, "/trace.itf.json"}, context.temp_allocator)
	cases := [?][2]string {
		{`"how":"busy"`, `"how":"slow"`}, // an unknown name
		{`"how":"busy"`, `"how":"busy","extra":1`}, // a new field
		{`"how":"busy"`, `"how":"cut"`}, // a break without a body
		{`"told":`, `"heardOf":`}, // a renamed variable
		{`"act":"init"`, `"act":"rest"`}, // no beginning
		{`"act":"accept"`, `"act":"end"`}, // an end without a body
		{`"say":"go"`, `"say":""`}, // a piece that nobody answers
		{`"retries":{"#bigint":"1"}`, `"retries":{"#bigint":"2"}`}, // another configuration
		{`"sent":{"#bigint":"2"}`, `"sent":{"#bigint":"3"}`}, // a piece is left out
	}
	for item in cases {
		text, n := strings.replace(string(good), item[0], item[1], 1, context.temp_allocator)
		if !testing.expectf(t, n, "%s is not in the trace", item[0]) { continue }
		testing.expect(t, os.write_entire_file(path, text) == nil)
		code, _, _, _ := replay_trace(path)
		testing.expectf(t, code == 2, "%s became %s: exit %d", item[0], item[1], code)
	}
}
