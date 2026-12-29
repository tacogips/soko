#+test
package main

import "core:testing"

DIR :: "odin/s3/replay_effect/traces/"
TRACES := [?]string {
	DIR + "own_write_run.itf.json", DIR + "rival_run.itf.json", DIR + "cut_run.itf.json",
	DIR + "delete_run.itf.json", DIR + "exhausted_run.itf.json", DIR + "recovered_run.itf.json",
	DIR + "denied_run.itf.json", DIR + "copy_run.itf.json", DIR + "copy_inside_run.itf.json",
	DIR + "copy_late_run.itf.json", DIR + "copy_garbled_run.itf.json",
	DIR + "make_run.itf.json", DIR + "make_taken_run.itf.json", DIR + "make_new_run.itf.json",
	DIR + "drop_run.itf.json", DIR + "drop_filled_run.itf.json", DIR + "drop_empty_run.itf.json",
}

@(test)
effect_traces :: proc(t: ^testing.T) {
	hows := [?]string{"dial", "lost", "cut", "busy", "deny", "answer", "late", "inside", "garbled"}
	kinds := [?]string{"put", "create", "replace", "delete", "copy", "make", "drop"}
	how_seen: [len(hows)]bool
	kind_seen: [len(kinds)]bool
	for path in TRACES {
		code, field, at, _ := replay_trace(path)
		testing.expectf(t, code == 0, "%s step %d: %s (exit %d)", path, at, field, code)
		rows, problem, _ := read_rows(path)
		testing.expectf(t, problem == "", "%s: %s", path, problem)
		for row in rows {
			for h, i in hows { how_seen[i] |= row.how == h }
			for k, i in kinds { kind_seen[i] |= row.cfg.kind == k }
		}
	}
	for h, i in hows { testing.expectf(t, how_seen[i], "no trace has %q", h) }
	for k, i in kinds { testing.expectf(t, kind_seen[i], "no trace has %q", k) }
}

// Each wrong executor must be caught by the named comparison.
@(test)
effect_trace_controls :: proc(t: ^testing.T) {
	cases := [?]struct {
		path:     string,
		mutation: Mutation,
		want:     string,
	} {
		{DIR + "own_write_run.itf.json", .Lost_As_Dial, "effect"},
		{DIR + "cut_run.itf.json", .Cut_Without_Status, "effect"},
		{DIR + "recovered_run.itf.json", .One_Retry_Less, "attempts"},
		{DIR + "own_write_run.itf.json", .Condition_Dropped, "status"},
		{DIR + "recovered_run.itf.json", .Busy_Does_Work, "object"},
		{DIR + "copy_run.itf.json", .Late_Without_Document, "attempts"},
		{DIR + "copy_inside_run.itf.json", .Inside_Is_Temporary, "attempts"},
		{DIR + "make_run.itf.json", .Conflict_As_Done, "status"},
		{DIR + "drop_filled_run.itf.json", .Filled_Is_Removed, "object"},
		{DIR + "drop_run.itf.json", .Lost_As_Dial, "effect"},
	}
	for item in cases {
		code, field, _, _ := replay_trace(item.path, item.mutation)
		testing.expectf(t, code == 1 && field == item.want, "%v escaped: exit %d, got %q, want %q", item.mutation, code, field, item.want)
	}
}
