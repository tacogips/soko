#+test
#+build darwin
package main

import "core:testing"

TRACES :: "odin/publish/replay/traces/"
DURABLE :: TRACES + "durable_run.itf.json"
REMNANT :: TRACES + "cleanup_remnant.itf.json"

@(test)
publication_traces :: proc(t: ^testing.T) {
	for path in ([]string{DURABLE, REMNANT, TRACES + "parent_sync_failed_run.itf.json",
		TRACES + "remove_run.itf.json", TRACES + "plain_may_tear_run.itf.json", TRACES + "cleanup_removed.itf.json", "tests/regression/publish_unlink_absent.itf.json"}) {
		field, state, _ := replay_trace(path)
		testing.expectf(t, field == "", "%s state %d: %s", path, state, field)
	}
}

@(test)
publication_trace_controls :: proc(t: ^testing.T) {
	cases := [?]struct{path: string, mutation: Mutation, want: string}{
		{DURABLE, .Parent, "nameDisk"},
		{DURABLE, .Ancestor, "links"},
		{DURABLE, .Data, "dataDisk"},
		{DURABLE, .Plain_S3, "dataDisk"},
		{TRACES + "cleanup_removed.itf.json", .Discard, "stage"},
		{DURABLE, .Plain_Objectfs, "objectfs syncs"},
	}
	for item in cases {
		field, _, _ := replay_trace(item.path, item.mutation)
		testing.expectf(t, field == item.want, "%v escaped: got %q, want %q", item.mutation, field, item.want)
	}
}
