#+build darwin
#+test
package main

import "core:os"
import "core:strings"
import "core:testing"

DIR :: "odin/s3/replay/traces/"
TRACES := [?]string {
	DIR + "bytes_retry.itf.json", DIR + "bytes_exhausted_run.itf.json", DIR + "bytes_changed_run.itf.json",
	DIR + "bytes_bad_run.itf.json", DIR + "bytes_slow_run.itf.json", DIR + "bytes_clock_run.itf.json",
	DIR + "bytes_gone_run.itf.json", DIR + "denied_run.itf.json",
	DIR + "file_saved_run.itf.json", DIR + "file_same_run.itf.json", DIR + "file_changed_run.itf.json",
	DIR + "file_orphan.itf.json", DIR + "file_rename_run.itf.json", DIR + "file_moved_run.itf.json",
	DIR + "file_unsaved_run.itf.json", DIR + "list_budget_run.itf.json",
	DIR + "list_whole_run.itf.json", DIR + "list_cycle.itf.json", DIR + "list_missing_run.itf.json",
	DIR + "list_gone_run.itf.json", DIR + "list_trust_run.itf.json",
	DIR + "bytes_stopped_run.itf.json",
	DIR + "bytes_cancel_first_run.itf.json",
	DIR + "bytes_cancel_wait_run.itf.json",
	DIR + "file_stopped_run.itf.json",
	DIR + "file_cancel_wait_run.itf.json",
	DIR + "list_cancel_run.itf.json",
}

@(test)
checked_in_traces_agree :: proc(t: ^testing.T) {
	ops := [?]string{"bytes", "file", "list"}
	hows := [?]string{"clock", "dial", "cut", "busy", "big", "slow", "gone", "changed", "moved", "same", "trust", "bad", "stopped", "ok"}
	faults := [?]string{"", "unlink", "rename", "both"}
	errors := [?]string {
		"Policy_Denied", "Clock", "Http_Error", "Not_Found_Object", "Not_Found_Bucket", "Precondition_Failed",
		"Redirect_Refused", "Not_Modified", "Tls_Validation", "Invalid_Response", "Unavailable",
		"Page_Missing_Token", "Page_Cycle", "Page_Budget", "File_Io", "Invalid_Input",
	}
	succeeded, failed: [len(ops)]bool
	how_seen: [len(hows)]bool
	fault_seen: [len(faults)]bool
	error_seen: [len(errors)]bool
	for path in TRACES {
		code, field, at, _ := replay_trace(path)
		testing.expectf(t, code == 0, "%s step %d: %s (exit %d)", path, at, field, code)
		rows, problem, _ := read_rows(path)
		if !testing.expectf(t, problem == "", "%s: %s", path, problem) { continue }
		for row in rows {
			for h, i in hows { how_seen[i] |= row.how == h }
			for f, i in faults { fault_seen[i] |= row.act == "exchange" && row.fault == f }
			for e, i in errors { error_seen[i] |= row.err == e }
		}
		end := rows[len(rows) - 1]
		testing.expectf(t, end.phase == "done", "%s stops early", path)
		for op, i in ops {
			succeeded[i] |= end.cfg.op == op && end.err == ""
			failed[i] |= end.cfg.op == op && end.err != ""
		}
	}
	for op, i in ops { testing.expectf(t, succeeded[i] && failed[i], "%s needs a success and an error", op) }
	for h, i in hows { testing.expectf(t, how_seen[i], "no trace has %q", h) }
	for f, i in faults { testing.expectf(t, fault_seen[i], "no trace has the fault %q", f) }
	for e, i in errors { testing.expectf(t, error_seen[i], "no trace ends with %q", e) }
}

// A trace may stop while the call runs. Every prefix of a right trace is right.
@(test)
prefixes_agree :: proc(t: ^testing.T) {
	for path in TRACES {
		rows, problem, _ := read_rows(path)
		if !testing.expect_value(t, problem, "") { continue }
		for n in 1 ..< len(rows) {
			field, at := replay_rows(rows[:n], .None)
			testing.expectf(t, field == "", "%s cut to %d states, step %d: %s", path, n, at, field)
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
		{DIR + "bytes_changed_run.itf.json", .Final_As_Busy, "sends"},
		{DIR + "file_changed_run.itf.json", .Gate_Ignored, "wrote"},
		{DIR + "bytes_retry.itf.json", .Old_Signature, "signature"},
		{DIR + "list_whole_run.itf.json", .Half_Sleep, "wait"},
		{DIR + "file_saved_run.itf.json", .Dirty_Stage, "stage"},
		{DIR + "denied_run.itf.json", .All_Rights, "sends"},
		// The client goes on after a removal that should have failed.
		{DIR + "file_orphan.itf.json", .Removal_Works, "sends"},
		{DIR + "file_rename_run.itf.json", .Removal_Works, "cleanup"},
		{DIR + "list_whole_run.itf.json", .Wrong_Token, "token"},
		{DIR + "bytes_cancel_wait_run.itf.json", .Unheard, "sends"},
		{DIR + "bytes_stopped_run.itf.json", .Unheard, "sends"},
	}
	for item in cases {
		code, field, _, _ := replay_trace(item.path, item.mutation)
		testing.expectf(t, code == 1 && field == item.want, "%v on %s: exit %d, got %q, want %q", item.mutation, item.path, code, field, item.want)
	}
}

// Each value of the last state is compared with the client, not copied from the trace.
@(test)
wrong_expectations_are_caught :: proc(t: ^testing.T) {
	cases := [?]struct {
		path, field: string,
		change:      proc(r: ^Row),
	} {
		{"bytes_retry", "sends", proc(r: ^Row) { r.sends += 1 }},
		{"bytes_retry", "err", proc(r: ^Row) { r.err = "Unavailable" }},
		{"bytes_retry", "wait", proc(r: ^Row) { r.wait = 50 }},
		{"bytes_exhausted_run", "tries", proc(r: ^Row) { r.tries = 1 }},
		{"bytes_changed_run", "status", proc(r: ^Row) { r.status = 503 }},
		{"file_orphan", "cleanup", proc(r: ^Row) { r.cleanup = false }},
		{"file_orphan", "stage", proc(r: ^Row) { r.stage = "none" }},
		{"file_orphan", "wrote", proc(r: ^Row) { r.wrote = "" }},
		{"list_whole_run", "got", proc(r: ^Row) { r.pages = 2 }},
	}
	for item in cases {
		path := strings.concatenate({DIR, item.path, ".itf.json"}, context.temp_allocator)
		rows, problem, _ := read_rows(path)
		if !testing.expect_value(t, problem, "") { continue }
		item.change(&rows[len(rows) - 1])
		field, _ := replay_rows(rows, .None)
		testing.expectf(t, field == item.field, "%s: got %q, want %q", item.path, field, item.field)
	}
}

@(test)
damaged_traces_are_refused :: proc(t: ^testing.T) {
	good, err := os.read_entire_file(DIR + "bytes_retry.itf.json", context.temp_allocator)
	if !testing.expect(t, err == nil) { return }
	dir, de := os.make_directory_temp("", "s3-damaged-*", context.temp_allocator)
	if !testing.expect(t, de == nil) { return }
	defer os.remove_all(dir)
	path := strings.concatenate({dir, "/trace.itf.json"}, context.temp_allocator)
	cases := [?][2]string {
		{`"how":"big"`, `"how":"bigger"`}, // an unknown name
		{`"how":"big"`, `"how":"big","extra":1`}, // a new field
		{`"wrote":""`, `"wrotten":""`}, // a renamed variable
		{`"fault":""`, `"fault":"unlink"`}, // a fault in a state that is no exchange
		{`"phase":"running"`, `"phase":"done"`}, // an exchange after the end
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
