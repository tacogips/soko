#+test
#+build darwin
package main

import "core:testing"

TRACES :: "odin/objectfs/replay_listing/traces/"
OMITTED :: TRACES + "omitted_run.itf.json"

@(test)
listing_traces :: proc(t: ^testing.T) {
	for path in ([]string{OMITTED, TRACES + "strict_run.itf.json", TRACES + "vanished_page_run.itf.json",
		TRACES + "blocked_run.itf.json", TRACES + "drain_run.itf.json"}) {
		code, field, step, _ := replay_trace(path)
		testing.expectf(t, code == 0, "%s step %d: %s (exit %d)", path, step, field, code)
	}
}

// Each wrong executor must be caught by the named comparison.
@(test)
listing_trace_controls :: proc(t: ^testing.T) {
	cases := [?]struct {
		path:     string,
		mutation: Mutation,
		want:     string,
	} {
		{OMITTED, .Entries, "entries"},
		{OMITTED, .Omitted, "omitted"},
		{TRACES + "strict_run.itf.json", .Strict, "error"},
		{TRACES + "vanished_page_run.itf.json", .Token, "token"},
		{OMITTED, .Contents, "contents"},
	}
	for item in cases {
		code, field, _, _ := replay_trace(item.path, item.mutation)
		testing.expectf(t, code == 1 && field == item.want, "%v escaped: exit %d, got %q, want %q",
			item.mutation, code, field, item.want)
	}
}
