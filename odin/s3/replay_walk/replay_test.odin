#+build darwin
#+test
package main

import "core:os"
import "core:strings"
import "core:testing"

DIR :: "odin/s3/replay_walk/traces/"
TRACES := [?]string {
	DIR + "whole_run.itf.json", DIR + "stray_run.itf.json", DIR + "cycle_run.itf.json", DIR + "missing_run.itf.json",
	DIR + "pages_run.itf.json", DIR + "entries_run.itf.json", DIR + "entries_edge_run.itf.json",
	DIR + "tokens_run.itf.json", DIR + "size_run.itf.json", DIR + "room_run.itf.json",
	DIR + "room_edge_run.itf.json", DIR + "spent_run.itf.json", DIR + "gone_run.itf.json", DIR + "garbage_run.itf.json",
}

@(test)
checked_in_traces_agree :: proc(t: ^testing.T) {
	errors := [?]string{"Limit", "Page_Budget", "Page_Missing_Token", "Page_Cycle", "Not_Found_Bucket", "Invalid_Response"}
	error_seen: [len(errors)]bool
	Edge :: enum {Pages, Entries, Tokens, Response, Room} // Room is less than the response limit
	met, exceeded: [Edge]bool
	whole := false
	for path in TRACES {
		code, field, at, _ := replay_trace(path)
		testing.expectf(t, code == 0, "%s step %d: %s (exit %d)", path, at, field, code)
		rows, problem, _ := read_rows(path)
		if !testing.expectf(t, problem == "", "%s: %s", path, problem) { continue }
		for row, i in rows {
			for e, j in errors { error_seen[j] |= row.err == e }
			if row.act != "page" { continue }
			prev, p := rows[i - 1], row.page
			// The sums of this page beside each limit.
			next := 1 if p.more && p.tok != 0 else 0
			narrow := prev.room < row.cfg.response
			sums := [Edge][2]int {
				.Pages    = {prev.pages + 1 + next, row.cfg.pages},
				.Entries  = {prev.entries + p.objects + p.prefixes, row.cfg.entries},
				.Tokens   = {prev.tokens + next * len(TOKENS[p.tok].raw), row.cfg.tokens},
				.Response = {0 if narrow else p.size, prev.room},
				.Room     = {p.size if narrow else 0, prev.room},
			}
			for sum, edge in sums {
				met[edge] |= row.err == "" && sum[0] == sum[1]
				exceeded[edge] |= row.err != "" && sum[0] > sum[1]
			}
		}
		end := rows[len(rows) - 1]
		testing.expectf(t, end.phase == "done", "%s stops early", path)
		whole |= end.err == "" && end.pages > 1 && listed(end.out, false) > 0
	}
	for e, i in errors { testing.expectf(t, error_seen[i], "no trace ends with %q", e) }
	for edge in Edge {
		testing.expectf(t, met[edge], "no trace meets the limit of %v exactly", edge)
		testing.expectf(t, exceeded[edge], "no trace exceeds the limit of %v", edge)
	}
	testing.expect(t, whole, "no success has several pages and a common prefix")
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
		{DIR + "cycle_run.itf.json", .Forget_Tokens, "error"},
		{DIR + "whole_run.itf.json", .Cheap_Page, "decoded"},
		{DIR + "whole_run.itf.json", .Wrong_Token, "token"},
		{DIR + "whole_run.itf.json", .Backwards, "out"},
		{DIR + "stray_run.itf.json", .Lost_Prefix, "out"},
		{DIR + "missing_run.itf.json", .Always_Last, "error"},
		{DIR + "size_run.itf.json", .Limit_Ignored, "error"},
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
		name, walk, list: string, // the field that each half names, "" when it cannot see the change
		back:             int, // states before the last one
		change:           proc(r: ^Row),
	} {
		{"whole_run", "pages", "pages", 0, proc(r: ^Row) { r.pages += 1 }},
		{"whole_run", "entries", "", 0, proc(r: ^Row) { r.entries -= 1 }},
		{"whole_run", "decoded", "", 0, proc(r: ^Row) { r.bytes += 1 }},
		{"whole_run", "token_bytes", "", 1, proc(r: ^Row) { r.tokens -= 1 }},
		{"whole_run", "room", "room", 1, proc(r: ^Row) { r.room -= 1 }},
		{"whole_run", "seen", "token", 1, proc(r: ^Row) { r.used.at[r.used.n - 1] = 3 }},
		{"whole_run", "", "out", 0, proc(r: ^Row) { r.out.n -= 1; r.out.at[r.out.n] = 0 }},
		{"whole_run", "", "given", 0, proc(r: ^Row) { r.given.at[0] = 2 }},
		{"cycle_run", "error", "error", 0, proc(r: ^Row) { r.err = "Page_Budget" }},
		{"gone_run", "error", "error", 0, proc(r: ^Row) { r.err = "" }},
	}
	for item in cases {
		path := strings.concatenate({DIR, item.name, ".itf.json"}, context.temp_allocator)
		rows, problem, _ := read_rows(path)
		if !testing.expect_value(t, problem, "") { continue }
		item.change(&rows[len(rows) - 1 - item.back])
		walk, _ := replay_walk(rows, .None)
		list, _, broken := replay_list(rows, .None)
		testing.expectf(t, walk == item.walk && list == item.list && !broken, "%s: got %q and %q, want %q and %q", item.name, walk, list, item.walk, item.list)
	}
}

@(test)
damaged_traces_are_refused :: proc(t: ^testing.T) {
	good, err := os.read_entire_file(DIR + "gone_run.itf.json", context.temp_allocator)
	if !testing.expect(t, err == nil) { return }
	dir, de := os.make_directory_temp("", "walk-damaged-*", context.temp_allocator)
	if !testing.expect(t, de == nil) { return }
	defer os.remove_all(dir)
	path := strings.concatenate({dir, "/trace.itf.json"}, context.temp_allocator)
	cases := [?][2]string {
		{`"why":"gone"`, `"why":"lost"`}, // an unknown name
		{`"why":"gone"`, `"why":"gone","extra":1`}, // a new field
		{`"room":`, `"space":`}, // a renamed variable
		{`"why":""`, `"why":"gone"`}, // a reason in a state that did not fail
		{`"text":{"#bigint":"1"}`, `"text":{"#bigint":"2"}`}, // text without markup
		{`"phase":"running"`, `"phase":"done"`}, // no running start
		{`"act":"init"`, `"act":"rest"`}, // no beginning
	}
	for item in cases {
		text, n := strings.replace(string(good), item[0], item[1], 1, context.temp_allocator)
		if !testing.expectf(t, n, "%s is not in the trace", item[0]) { continue }
		testing.expect(t, os.write_entire_file(path, text) == nil)
		code, _, _, _ := replay_trace(path)
		testing.expectf(t, code == 2, "%s became %s: exit %d", item[0], item[1], code)
	}
}
