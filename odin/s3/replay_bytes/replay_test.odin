#+build darwin
#+test
package main

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

DIR :: "odin/s3/replay_bytes/traces/"
RUNS := [?]string {
	"whole_run", "backwards_run", "alone_run", "repeated_run", "taken_run", "lost_run", "denied_run", "untagged_run",
	"unsent_run", "alone_fails_run", "cancel_run", "cancel_last_run",
}

path_of :: proc(name: string) -> string {
	return strings.concatenate({DIR, name, ".itf.json"}, context.temp_allocator)
}

@(test)
no_piece_equals_another :: proc(t: ^testing.T) {
	testing.expect(t, mem.compare(memory[:UNIT], memory[UNIT:][:UNIT]) != 0)
	testing.expect(t, memory[0] != memory[UNIT] && memory[0] != memory[2 * UNIT] && memory[UNIT] != memory[2 * UNIT])
}

@(test)
checked_in_traces_agree_and_cover_the_model :: proc(t: ^testing.T) {
	answers := [?]string{"ok", "busy", "lost", "denied", "untagged"}
	errors := [?]string{"", "Unavailable", "Access_Denied", "Invalid_Response", "Invalid_Input", "Precondition_Failed"}
	effects := [?]string{"None", "Commit_Unknown", "Committed"}
	aborts := [?]string{"Unneeded", "Succeeded", "Failed"}
	acts := [?]string{"init", "answer", "late", "cancel", "commit", "clean", "rest"}
	answer_seen: [len(answers)]bool
	error_seen: [len(errors)]bool
	effect_seen: [len(effects)]bool
	abort_seen: [len(aborts)]bool
	act_seen: [len(acts)]bool
	workers: bit_set[0 ..= 3]
	for name in RUNS {
		code, field, at, _ := replay_trace(path_of(name))
		testing.expectf(t, code == 0, "%s step %d: %s (exit %d)", name, at, field, code)
		rows, problem, _ := read_rows(path_of(name))
		if !testing.expectf(t, problem == "", "%s: %s", name, problem) { continue }
		for row in rows {
			for x, i in answers { answer_seen[i] |= row.act == "answer" && row.kind == x }
			for x, i in acts { act_seen[i] |= row.act == x }
		}
		end := rows[len(rows) - 1]
		testing.expectf(t, end.phase == "done", "%s stops early", name)
		for x, i in errors { error_seen[i] |= end.err == x }
		for x, i in effects { effect_seen[i] |= end.effect == x }
		for x, i in aborts { abort_seen[i] |= end.abort == x }
		workers += {end.cfg.workers}
	}
	for x, i in answers { testing.expectf(t, answer_seen[i], "no trace has the answer %q", x) }
	for x, i in acts { testing.expectf(t, act_seen[i], "no trace has the action %q", x) }
	for x, i in errors { testing.expectf(t, error_seen[i], "no trace has the error %q", x) }
	for x, i in effects { testing.expectf(t, effect_seen[i], "no trace has the effect %q", x) }
	for x, i in aborts { testing.expectf(t, abort_seen[i], "no trace has the abort %q", x) }
	testing.expect_value(t, workers, bit_set[0 ..= 3]{1, 2, 3})
}

// A trace may stop while the call runs. Every beginning of a right trace is right. Each third of
// the traces is a test of its own, so that they run at the same time.
prefixes_agree :: proc(t: ^testing.T, third: int) {
	for name, i in RUNS {
		if i % 3 != third { continue }
		rows, problem, _ := read_rows(path_of(name))
		if !testing.expect_value(t, problem, "") { continue }
		for n in 1 ..< len(rows) {
			field, at := replay_rows(rows[:n], .None)
			testing.expectf(t, field == "", "%s cut to %d states, step %d: %s", name, n, at, field)
		}
	}
}

@(test)
prefixes_agree_0 :: proc(t: ^testing.T) { prefixes_agree(t, 0) }

@(test)
prefixes_agree_1 :: proc(t: ^testing.T) { prefixes_agree(t, 1) }

@(test)
prefixes_agree_2 :: proc(t: ^testing.T) { prefixes_agree(t, 2) }

// Two controls are noticed only because nothing happens any more. The wait for a lost report must be
// long enough for the request that comes first, also on a busy machine.
HELD_LIMIT :: 2 * time.Second
TOLD_LIMIT :: 10 * time.Second

// Each wrong executor must be caught by the named comparison.
@(test)
wrong_executors_are_caught :: proc(t: ^testing.T) {
	cases := [?]struct {
		name:     string,
		mutation: Mutation,
		want:     string,
		limit:    time.Duration,
	} {
		{"taken_run", .Condition_Dropped, "object", LIMIT},
		{"whole_run", .Other_Piece, "stored", LIMIT},
		{"whole_run", .Other_Part, "held", HELD_LIMIT},
		{"whole_run", .Deaf_Hook, "told", TOLD_LIMIT},
		{"cancel_run", .Deaf_Cancel, "told", LIMIT},
		{"alone_run", .Extra_Busy, "tries", LIMIT},
		{"lost_run", .Always_Removed, "abort", LIMIT},
	}
	for item in cases {
		code, field, _, _ := replay_trace(path_of(item.name), item.mutation, item.limit)
		testing.expectf(t, code == 1 && field == item.want, "%v escaped: exit %d, got %q, want %q", item.mutation, code, field, item.want)
	}
}

// Each value is compared with the shipped code, not copied from the trace. The halves run at the
// same time.
wrong_expectations_are_caught :: proc(t: ^testing.T, half: int) {
	cases := [?]struct {
		name, want: string,
		at:         int, // the state that is changed, and with `on` every later one
		on:         bool,
		change:     proc(r: ^Row),
	} {
		{"whole_run", "tries", 1, true, proc(r: ^Row) { r.tries[0] = 2 }},
		{"whole_run", "given", 1, true, proc(r: ^Row) { r.given = 2 }},
		{"whole_run", "acked", 2, false, proc(r: ^Row) { r.acked -= {1} }},
		{"whole_run", "stored", 2, true, proc(r: ^Row) { r.stored[1] = 0 }},
		{"whole_run", "told", 3, false, proc(r: ^Row) { r.told -= {0} }},
		{"whole_run", "held", 0, false, proc(r: ^Row) { r.held = {0, 1, 2} }},
		{"whole_run", "object", 4, true, proc(r: ^Row) { r.object = "theirs" }},
		{"whole_run", "made", 4, true, proc(r: ^Row) { r.made[2] = 1 }},
		{"whole_run", "open", 4, true, proc(r: ^Row) { r.open = true }},
		{"whole_run", "err", 4, true, proc(r: ^Row) { r.err = "Unavailable" }},
		{"whole_run", "effect", 4, true, proc(r: ^Row) { r.effect = "Commit_Unknown" }},
		{"taken_run", "refused", 4, true, proc(r: ^Row) { r.refused = false }},
		{"taken_run", "err", 4, true, proc(r: ^Row) { r.err = "Unavailable" }},
		{"lost_run", "effect", 4, true, proc(r: ^Row) { r.effect = "None" }},
		{"lost_run", "abort", 5, false, proc(r: ^Row) { r.abort = "Succeeded" }},
		{"denied_run", "part", 1, true, proc(r: ^Row) { r.part = 1 }},
		{"denied_run", "err", 1, true, proc(r: ^Row) { r.err = "Unavailable" }},
		{"unsent_run", "given", 2, true, proc(r: ^Row) { r.claimed = 3 }},
		{"cancel_run", "cancelled", 5, false, proc(r: ^Row) { r.cancelled = false }},
		{"cancel_run", "part", 5, false, proc(r: ^Row) { r.part = 1 }},
	}
	for item, i in cases {
		if i % 2 != half { continue }
		rows, problem, _ := read_rows(path_of(item.name))
		if !testing.expect_value(t, problem, "") { continue }
		for &row, n in rows { if n == item.at || item.on && n > item.at { item.change(&row) } }
		field, _ := replay_rows(rows, .None, HELD_LIMIT if item.want == "held" else LIMIT)
		testing.expectf(t, field == item.want, "%d, %s: got %q, want %q", i, item.name, field, item.want)
	}
}

@(test)
wrong_expectations_are_caught_0 :: proc(t: ^testing.T) { wrong_expectations_are_caught(t, 0) }

@(test)
wrong_expectations_are_caught_1 :: proc(t: ^testing.T) { wrong_expectations_are_caught(t, 1) }

@(test)
damaged_traces_are_refused :: proc(t: ^testing.T) {
	dir, de := os.make_directory_temp("", "bytes-damaged-*", context.temp_allocator)
	if !testing.expect(t, de == nil) { return }
	defer os.remove_all(dir)
	path := strings.concatenate({dir, "/trace.itf.json"}, context.temp_allocator)
	cases := [?][3]string {
		{"denied_run", `"kind":"denied"`, `"kind":"forbidden"`}, // an unknown name
		{"denied_run", `"kind":"denied"`, `"kind":"denied","extra":1`}, // a new field
		{"denied_run", `"told":`, `"heard":`}, // a renamed variable
		{"denied_run", `"act":"init"`, `"act":"rest"`}, // no beginning
		{"denied_run", `"act":"late"`, `"act":"answer"`}, // an answer after the stop
		{"denied_run", `"act":"clean"`, `"act":"commit"`}, // a completion after a failure
		{"denied_run", `"kind":"busy"`, `"kind":"lost"`}, // not a late answer of the model
		{"denied_run", `"given":{"#bigint":"3"}`, `"given":{"#bigint":"2"}`}, // another beginning
		{"denied_run", `"workers":{"#bigint":"3"}`, `"workers":{"#bigint":"2"}`}, // another configuration
		{"denied_run", `[{"#bigint":"2"},{"#bigint":"1"}]`, `[{"#bigint":"1"},{"#bigint":"1"}]`}, // a part twice
		{"denied_run", `"open":true`, `"open":false`}, // no upload at the beginning
		{"cancel_run", `"kind":"ok"`, `"kind":""`}, // an answer without a kind
		{"cancel_run", `"act":"cancel"`, `"act":"clean"`}, // removed while the call runs
		{"alone_run", `"act":"commit"`, `"act":"cancel"`}, // one worker cannot be cancelled here
	}
	for item in cases {
		good, err := os.read_entire_file(path_of(item[0]), context.temp_allocator)
		if !testing.expect(t, err == nil) { continue }
		text, n := strings.replace(string(good), item[1], item[2], 1, context.temp_allocator)
		if !testing.expectf(t, n, "%s is not in %s", item[1], item[0]) { continue }
		testing.expect(t, os.write_entire_file(path, text) == nil)
		code, _, _, _ := replay_trace(path)
		testing.expectf(t, code == 2, "%s became %s: exit %d", item[1], item[2], code)
	}
}
