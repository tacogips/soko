#+test
#+build darwin
package main

import "core:testing"

TRACES :: "odin/objectfs/replay/traces/"

@(test)
objectfs_traces :: proc(t: ^testing.T) {
	for path, i in ([]string{TRACES + "happy_path.itf.json", TRACES + "failure_remnant.itf.json",
		TRACES + "readonly_seeded.itf.json"}) {
		code, field := replay_trace(path, i)
		testing.expectf(t, code == 0, "%s: %s (exit %d)", path, field, code)
	}
}

// Each wrong executor must be caught by the named comparison.
@(test)
objectfs_trace_controls :: proc(t: ^testing.T) {
	cases := [?]struct {
		mutation: Mutation,
		want:     string,
	} {
		{.List_Drops_First, "out_keys"},
		{.Commit_Touches_Other_Bucket, "committed"},
	}
	for item, i in cases {
		code, field := replay_trace(TRACES + "happy_path.itf.json", 100 + i, item.mutation)
		testing.expectf(t, code == 1 && field == item.want, "%v escaped: exit %d, got %q, want %q",
			item.mutation, code, field, item.want)
	}
}
