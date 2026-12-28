#+test
package main

import "core:os"
import "core:strings"
import "core:testing"
import q "../../../quint-odin"
import tc "../../tracecheck"
import s3xml ".."

DIR :: "odin/s3xml/replay/traces/"
RUNS := [?]string {
	"nested_run", "declared_run", "error_child_run", "depth_run", "depth_empty_run", "nodes_run",
	"nodes_edge_run", "mismatch_run", "crossed_run", "late_decl_run", "text_before_run", "text_after_run",
	"second_root_run", "stray_end_run", "unclosed_run", "nothing_run", "invalid_run",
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
			f := tc.run(driver(), text, count)
			defer q.destroy_failure(&f)
			testing.expectf(t, f.kind == .None, "%s cut to %d states, step %d: %v %s %v", name, count, f.step, f.kind, f.detail, f.diffs)
		}
	}
}

@(test)
traces_cover_the_model :: proc(t: ^testing.T) {
	ops: bit_set[Op]
	verdicts: bit_set[s3xml.Verdict]
	causes: bit_set[Cause]
	depth_met, depth_exceeded, nodes_met, nodes_exceeded := false, false, false, false
	for name in RUNS {
		tr: q.Trace
		if !testing.expect(t, q.parse_trace(&tr, transmute([]u8)load(t, name), context.allocator) == nil, name) { continue }
		defer q.destroy_trace(&tr)
		for v in tr.states {
			row := v.(q.Record)
			act, ae := decode_action(row, context.temp_allocator)
			e, ee := decode_expected(row, context.temp_allocator)
			if !testing.expect(t, ae == nil && ee == nil, name) { continue }
			ops += {act.op}
			verdicts += {e.verdict}
			causes += {e.cause}
			deep, many := len(e.stack) == MODEL_DEPTH, e.nodes == MODEL_NODES
			depth_met |= deep && e.phase == .Open
			nodes_met |= many && e.phase == .Accepted
			depth_exceeded |= deep && !many && e.cause == .Limit
			nodes_exceeded |= many && !deep && e.cause == .Limit
		}
	}
	testing.expect_value(t, ops, ~bit_set[Op]{})
	testing.expect_value(t, verdicts, ~bit_set[s3xml.Verdict]{})
	testing.expect_value(t, causes, ~bit_set[Cause]{})
	testing.expect(t, depth_met && depth_exceeded, "the depth limit is met exactly and exceeded")
	testing.expect(t, nodes_met && nodes_exceeded, "the node limit is met exactly and exceeded")
}

// ---- wrong executors: each differs from the shipped step in one thing

wide_limits :: proc(s: ^State, act: Action) -> bool {
	s.m.max_depth, s.m.max_nodes = MODEL_DEPTH + 1, MODEL_NODES + 1
	return apply_step(s, act)
}

no_error_root :: proc(s: ^State, act: Action) -> bool {
	defer s.m.root_error = false
	return apply_step(s, act)
}

error_root_forgotten_at_the_end :: proc(s: ^State, act: Action) -> bool {
	if act.op == .Eof { s.m.root_error = false }
	return apply_step(s, act)
}

every_end_matches :: proc(s: ^State, act: Action) -> bool {
	act := act
	if act.op == .End && len(s.names) > 0 { act.name = s.names[len(s.names) - 1] }
	return apply_step(s, act)
}

declaration_is_a_comment :: proc(s: ^State, act: Action) -> bool {
	act := act
	if act.op == .Decl { act.op = .Misc }
	return apply_step(s, act)
}

parsed_with_default_limits :: proc(s: ^State, act: Action) -> bool {
	ok := apply_step(s, act)
	parse(s, s3xml.MAX_DEPTH, s3xml.MAX_NODES)
	return ok
}

other_root_name :: proc(s: ^State, act: Action) -> bool {
	ok := apply_step(s, act)
	if act.op == .Empty && act.name == 0 {
		resize(&s.text, len(s.text) - len("/>"))
		append(&s.text, "s/>")
		parse(s, MODEL_DEPTH, MODEL_NODES)
	}
	return ok
}

last_element_lost :: proc(s: ^State, act: Action) -> bool {
	before := len(s.text)
	ok := apply_step(s, act)
	if len(s.names) == 0 && act.op == .Empty && before > 0 {
		resize(&s.text, before)
		parse(s, MODEL_DEPTH, MODEL_NODES)
	}
	return ok
}

@(test)
wrong_executors_are_caught :: proc(t: ^testing.T) {
	cases := [?]struct {
		name, trace: string,
		step:        proc(s: ^State, act: Action) -> bool,
		at:          int,
		field:       string,
	} {
		{"wide_limits", "depth_run", wide_limits, 3, "phase"},
		{"wide_limits", "nodes_run", wide_limits, 4, "phase"},
		{"no_error_root", "declared_run", no_error_root, 3, "rootKind"},
		{"error_root_forgotten_at_the_end", "declared_run", error_root_forgotten_at_the_end, 6, "verdict"},
		{"every_end_matches", "mismatch_run", every_end_matches, 3, "phase"},
		{"declaration_is_a_comment", "late_decl_run", declaration_is_a_comment, 2, "phase"},
		{"parsed_with_default_limits", "depth_run", parsed_with_default_limits, 3, "document"},
		{"other_root_name", "declared_run", other_root_name, 3, "document verdict"},
		{"last_element_lost", "second_root_run", last_element_lost, 2, "document"},
	}
	for c in cases {
		d := driver()
		d.apply_step = c.step
		f := tc.run(d, load(t, c.trace))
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
		f := tc.run(driver(), text)
		defer q.destroy_failure(&f)
		testing.expectf(t, f.kind == c.kind && (c.field == "" || tc.has(f, c.field)), "%s became %s in %s: %v %s %v", c.old, c.new, c.trace, f.kind, f.detail, f.diffs)
	}
}

@(test)
changed_expectations_are_caught :: proc(t: ^testing.T) {
	check_changes(t, {
		{"nested_run", 5, `"phase":"accepted"`, `"phase":"closed"`, "phase", .State_Mismatch},
		{"nested_run", 5, `"verdict":"success"`, `"verdict":"none"`, "verdict", .State_Mismatch},
		{"nested_run", 5, `"rootKind":{"#bigint":"1"}`, `"rootKind":{"#bigint":"0"}`, "document verdict", .State_Mismatch},
		{"nested_run", 5, `"nodes":{"#bigint":"2"}`, `"nodes":{"#bigint":"3"}`, "document nodes", .State_Mismatch},
		{"nested_run", 1, `"stack":[{"#bigint":"1"}]`, `"stack":[{"#bigint":"0"}]`, "stack", .State_Mismatch},
		{"nested_run", 1, `"fresh":false`, `"fresh":true`, "fresh", .State_Mismatch},
		{"nested_run", 2, `"prev":"open"`, `"prev":"prolog"`, "prev", .State_Mismatch},
		{"depth_run", 3, `"cause":"limit"`, `"cause":"form"`, "document", .State_Mismatch},
		{"depth_run", 3, `"cause":"limit"`, `"cause":"none"`, "cause", .State_Mismatch},
		{"mismatch_run", 3, `"cause":"form"`, `"cause":"limit"`, "document", .State_Mismatch},
	})
}

@(test)
damaged_traces_are_refused :: proc(t: ^testing.T) {
	check_changes(t, {
		{"nested_run", 1, `"op":"start"`, `"op":"begin"`, "", .Decode}, // an unknown action
		{"nested_run", 1, `"arg":{"#bigint":"1"}`, `"arg":{"#bigint":"2"}`, "", .Decode}, // an unknown element
		{"nested_run", 5, `"arg":{"#bigint":"-1"}`, `"arg":{"#bigint":"1"}`, "", .Decode}, // an element without need
		{"nested_run", 1, `"phase":"open"`, `"phase":"opened"`, "", .Decode}, // an unknown phase
		{"nested_run", 1, `"fresh":false,`, ``, "", .Parse}, // a missing field
		{"nested_run", 1, `"fresh":false`, `"fresh":false,"extra":1`, "", .Parse}, // an extra field
		{"nested_run", 1, `"fresh":false`, `"fresh":false,"fresh":false`, "", .Parse}, // a repeated field
		{"nested_run", 1, `"fresh":false`, `"fresh":0`, "", .Decode}, // another type
		{"declared_run", 0, `"op":"init"`, `"op":"ws"`, "", .Action_Rejected}, // no beginning
		{"declared_run", 2, `"op":"misc"`, `"op":"init"`, "", .Action_Rejected}, // a second beginning
		{"declared_run", 2, `"op":"misc"`, `"op":"stutter"`, "", .Action_Rejected}, // a rest before the end
		{"nested_run", 6, `"op":"stutter"`, `"op":"ws"`, "", .Action_Rejected}, // an event after the end
	})
	for bad in ([?]string{"", "{not json", `{"states":[]}`, `{"states":[1]}`, `[]`}) {
		f := tc.run(driver(), bad)
		defer q.destroy_failure(&f)
		testing.expectf(t, f.kind == .Parse || f.kind == .Bad_Trace, "%q: %v", bad, f.kind)
	}
}
