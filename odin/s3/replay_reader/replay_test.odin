#+test
package main

import "core:os"
import "core:strings"
import "core:testing"

DIR :: "odin/s3/replay_reader/traces/"
RUNS := [?]string {
	"joined_run", "long_run", "empty_run", "spent_run", "changed_run", "ignored_run", "lost_run", "tail_run", "tail_again_run",
	"tail_more_run", "tail_failed_run", "tail_early_run", "tail_batch_run", "weak_run", "unsized_run", "gone_run",
}

path_of :: proc(name: string) -> string {
	return strings.concatenate({DIR, name, ".itf.json"}, context.temp_allocator)
}

@(test)
checked_in_traces_agree :: proc(t: ^testing.T) {
	acts := [?]string{"open", "call", "answer", "replace", "rest"}
	kinds := [?]string{
		"ok", "weak", "unsized", "gone", "joined", "long", "empty", "one", "early", "tail4", "tail2",
		"serve", "ignored", "busy", "cut",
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
			for x, i in kinds { kind_seen[i] |= row.kind == x }
		}
		testing.expectf(t, rows[len(rows) - 1].phase != "running", "%s stops early", name)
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
		{"joined_run", .New_As_Old, "out"},
		{"changed_run", .New_As_Old, "err"},
		{"tail_run", .New_As_Old, "out"},
		{"joined_run", .Shifted, "out"},
		{"long_run", .Never_Busy, "sent"},
		{"joined_run", .Wide_Limits, "range"},
		{"ignored_run", .Never_Replaced, "err"},
		{"tail_run", .Batch_Only, "sent"},
	}
	for item in cases {
		code, field, _, _ := replay_trace(path_of(item.name), item.mutation)
		testing.expectf(t, code == 1 && field == item.want, "%v on %s: exit %d, got %q, want %q", item.mutation, item.name, code, field, item.want)
	}
}

// Each value of the last state is compared with the reader, not copied from the trace.
@(test)
wrong_expectations_are_caught :: proc(t: ^testing.T) {
	cases := [?]struct {
		name, want: string,
		change:     proc(r: ^Row),
	} {
		{"joined_run", "out", proc(r: ^Row) { r.out[1].of[1].i = 2 }},
		{"joined_run", "out", proc(r: ^Row) { r.out[4].of[0].v = 2 }},
		{"joined_run", "out", proc(r: ^Row) { r.n_out = 4 }},
		{"joined_run", "err", proc(r: ^Row) { r.err = "Unavailable" }},
		{"spent_run", "err", proc(r: ^Row) { r.err = "Precondition_Failed" }},
		{"spent_run", "out", proc(r: ^Row) { r.n_out = 1 }},
		{"spent_run", "sent", proc(r: ^Row) { r.sent = 2 }},
		{"spent_run", "tries", proc(r: ^Row) { r.tries = 1 }},
		{"spent_run", "part", proc(r: ^Row) { r.n_got = 0 }},
		{"tail_more_run", "kept", proc(r: ^Row) { r.kept.len = 2 }},
		{"tail_more_run", "kept", proc(r: ^Row) { r.bytes.of[0].i = 5 }},
		{"tail_more_run", "sent", proc(r: ^Row) { r.sent = 0 }},
		{"changed_run", "now", proc(r: ^Row) { r.now = 1 }},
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
	good, err := os.read_entire_file(path_of("changed_run"), context.temp_allocator)
	if !testing.expect(t, err == nil) { return }
	dir, de := os.make_directory_temp("", "reader-damaged-*", context.temp_allocator)
	if !testing.expect(t, de == nil) { return }
	defer os.remove_all(dir)
	path := strings.concatenate({dir, "/trace.itf.json"}, context.temp_allocator)
	cases := [?][2]string {
		{`"kind":"serve"`, `"kind":"slow"`}, // an unknown name
		{`"kind":"serve"`, `"kind":"serve","extra":1`}, // a new field
		{`"act":"answer"`, `"act":"rest"`}, // a kind that its action does not have
		{`"kind":"joined"`, `"kind":"long"`}, // another call than the one that runs
		{`"spans":[{"at":{"#bigint":"0"}`, `"spans":[{"at":{"#bigint":"1"}`}, // other requests than the table
		{`"kept":`, `"tail":`}, // a renamed variable
		{`"act":"init"`, `"act":"open"`}, // no beginning
		{`"act":"replace"`, `"act":"answer"`}, // the object changes on its own
		{`"now":{"#bigint":"2"}`, `"now":{"#bigint":"1"}`}, // a replacement that changes nothing
		{`"phase":"idle"`, `"phase":"closed"`}, // a call on a reader that is not open
	}
	for item in cases {
		text, n := strings.replace(string(good), item[0], item[1], 1, context.temp_allocator)
		if !testing.expectf(t, n, "%s is not in the trace", item[0]) { continue }
		testing.expect(t, os.write_entire_file(path, text) == nil)
		code, _, _, _ := replay_trace(path)
		testing.expectf(t, code == 2, "%s became %s: exit %d", item[0], item[1], code)
	}
}
