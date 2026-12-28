#+test
package main

import "core:os"
import "core:strings"
import "core:testing"
import q "../../../quint-odin"
import tc "../../tracecheck"

DIR :: "odin/sigv4/replay/traces/"
RUNS := [?]string{"tokenIsolationTest", "presignTokenTest", "expiryTest", "postSignFailureTest"}

Step :: proc(h: ^Harness, a: Action) -> bool

// driver_with is the driver of main with another step.
driver_with :: proc(step: Step) -> q.Driver(Harness, Expected, Action) {
	return {
		name            = "sigv4",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
}

load :: proc(t: ^testing.T, name: string) -> string {
	path := strings.concatenate({DIR, name, ".itf.json"}, context.temp_allocator)
	data, err := os.read_entire_file(path, context.temp_allocator)
	testing.expectf(t, err == nil, "cannot read %s", path)
	return string(data)
}

// A trace may stop anywhere, so every beginning of a right trace is right.
@(test)
checked_in_traces_and_prefixes_agree :: proc(t: ^testing.T) {
	for name in RUNS {
		text := load(t, name)
		n := tc.states(text)
		testing.expectf(t, n > 1, "%s has %d states", name, n)
		for count in 1 ..= n {
			f := tc.run(driver_with(apply_step), text, count)
			defer q.destroy_failure(&f)
			testing.expectf(t, f.kind == .None, "%s cut to %d states, step %d: %v %s %v", name, count, f.step, f.kind, f.detail, f.diffs)
		}
	}
}

// ---- wrong executors. The runner repeats the inputs (in_*), so each executor
// puts them back: only something observed on the real call may catch it.

token_dropped :: proc(h: ^Harness, a: Action) -> bool {
	v, ok := a.(Action_Validate)
	if !ok { return apply_step(h, a) }
	given := v.tok
	v.tok = false
	ok = apply_step(h, v)
	h.in_token = given
	return ok
}

token_kept :: proc(h: ^Harness, a: Action) -> bool {
	v, ok := a.(Action_Validate)
	if !ok || h.calls == 0 { return apply_step(h, a) }
	given := v.tok
	v.tok = true
	ok = apply_step(h, v)
	h.in_token = given
	return ok
}

authorization_kept :: proc(h: ^Harness, a: Action) -> bool {
	ok := apply_step(h, a)
	if _, strip := a.(Action_Strip_Auth); strip { h.stripped = false }
	return ok
}

caller_head_written :: proc(h: ^Harness, a: Action) -> bool {
	ok := apply_step(h, a)
	if _, called := a.(Action_Validate); called { h.hbuf[0].value = "bytes=0-1" }
	return ok
}

second_call_signs_headers :: proc(h: ^Harness, a: Action) -> bool {
	v, ok := a.(Action_Validate)
	if !ok || h.calls == 0 { return apply_step(h, a) }
	v.o = "sign_headers"
	ok = apply_step(h, v)
	h.op = .Presign
	return ok
}

zero_expiry_is_the_default :: proc(h: ^Harness, a: Action) -> bool {
	v, ok := a.(Action_Validate)
	if !ok || v.exp != "zero" { return apply_step(h, a) }
	v.exp = "valid"
	ok = apply_step(h, v)
	h.in_expiry = "zero"
	return ok
}

failure_ignored :: proc(h: ^Harness, a: Action) -> bool {
	if _, fails := a.(Action_Compute_Fail); fails { return apply_step(h, Action_Finish{}) }
	return apply_step(h, a)
}

@(test)
wrong_executors_are_caught :: proc(t: ^testing.T) {
	cases := [?]struct {
		name, trace: string,
		step:        Step,
		at:          int,
		field:       string,
	} {
		{"token_dropped", "tokenIsolationTest", token_dropped, 2, "canon_token"},
		{"token_kept", "tokenIsolationTest", token_kept, 8, "canon_token"},
		{"authorization_kept", "tokenIsolationTest", authorization_kept, 3, "canon_has_signature"},
		{"caller_head_written", "tokenIsolationTest", caller_head_written, 1, "head_id"},
		{"second_call_signs_headers", "tokenIsolationTest", second_call_signs_headers, 10, "result"},
		{"zero_expiry_is_the_default", "expiryTest", zero_expiry_is_the_default, 1, "phase"},
		{"failure_ignored", "postSignFailureTest", failure_ignored, 4, "phase"},
	}
	for c in cases {
		f := tc.run(driver_with(c.step), load(t, c.trace))
		defer q.destroy_failure(&f)
		testing.expectf(t, f.kind == .State_Mismatch && f.step == c.at && tc.has(f, c.field), "%s on %s: %v at step %d, %v; want %s at %d", c.name, c.trace, f.kind, f.step, f.diffs, c.field, c.at)
	}
}

Change :: struct {
	trace:    string,
	state:    int,
	old, new: string,
	field:    string, // expected difference; empty when kind says it all
	kind:     q.Failure_Kind,
}

check_changes :: proc(t: ^testing.T, cases: []Change) {
	for c in cases {
		text, ok := tc.changed(load(t, c.trace), c.state, c.old, c.new)
		if !testing.expectf(t, ok, "%s state %d has no %s", c.trace, c.state, c.old) { continue }
		f := tc.run(driver_with(apply_step), text)
		defer q.destroy_failure(&f)
		testing.expectf(t, f.kind == c.kind && (c.field == "" || tc.has(f, c.field)), "%s became %s in %s: %v %s %v", c.old, c.new, c.trace, f.kind, f.detail, f.diffs)
	}
}

@(test)
changed_expectations_are_caught :: proc(t: ^testing.T) {
	check_changes(t, {
		{"tokenIsolationTest", 2, `"canon_token":true`, `"canon_token":false`, "canon_token", .State_Mismatch},
		{"tokenIsolationTest", 4, `"digest":{"#bigint":"2"}`, `"digest":{"#bigint":"1"}`, "digest", .State_Mismatch},
		{"tokenIsolationTest", 5, `"result":"head"`, `"result":"url"`, "result", .State_Mismatch},
		{"tokenIsolationTest", 5, `"out_token":true`, `"out_token":false`, "out_token", .State_Mismatch},
		{"tokenIsolationTest", 10, `"out_token":false`, `"out_token":true`, "out_token", .State_Mismatch},
		{"tokenIsolationTest", 6, `"prev_returned_token":true`, `"prev_returned_token":false`, "prev_returned_token", .State_Mismatch},
		{"expiryTest", 1, `"phase":"rejected"`, `"phase":"validated"`, "phase", .State_Mismatch},
	})
}

@(test)
damaged_traces_are_refused :: proc(t: ^testing.T) {
	check_changes(t, {
		{"expiryTest", 1, `"tag":"Validate"`, `"tag":"Check"`, "", .Decode}, // an unknown action
		{"expiryTest", 1, `"exp":"zero",`, ``, "", .Decode}, // an input is missing
		{"expiryTest", 1, `"exp":"zero"`, `"exp":"zero","extra":1`, "", .Decode}, // one too many
		{"expiryTest", 1, `"exp":"zero"`, `"exp":"zero","exp":"zero"`, "", .Parse}, // one twice
		{"expiryTest", 1, `"canon_token":false,`, ``, "", .Parse}, // a missing variable
		{"expiryTest", 1, `"exp":"zero"`, `"exp":"soon"`, "", .Action_Rejected}, // an unknown input value
		{"postSignFailureTest", 0, `"tag":"Init"`, `"tag":"Reset"`, "", .Action_Rejected}, // no beginning
		{"postSignFailureTest", 2, `"tag":"Canonicalize"`, `"tag":"Init"`, "", .Action_Rejected}, // a second one
	})
}
