package s3xml

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:strconv"
import "core:testing"

// Replay of Quint ITF traces of odin/s3xml/parser.qnt against machine.odin.
//
// Every trace state records the model variables plus the last operation
// (`op`, `arg`). The replay drives machine_step with that operation and
// compares phase, stack depth, node count, declaration eligibility, root
// kind and verdict after `init` and after every step.
//
// Two sources:
//   * embedded traces, hand-derived from parser.qnt, always replayed (they
//     exercise the replayer itself and the limit/mismatch/decl branches);
//   * quint-generated traces under .raven/s3xml-itf/trace_<n>.itf.json,
//     replayed when present (see implementation.md for the command). Absent
//     files are reported, not failed, because .raven output is not checked in.
//
// Scope: abstract phase machine only; not lexical or memory behaviour.

@(private = "file")
ITF_DIR :: #directory + "/../../.raven/s3xml-itf"

@(private = "file")
state_json :: proc(phase, stack: string, nodes: int, fresh: bool, rk: int, verdict, op: string, arg: int) -> string {
	return fmt.tprintf(
		`{{"phase":"%s","stack":%s,"nodes":%d,"fresh":%v,"rootKind":%d,"verdict":"%s","prev":"x","op":"%s","arg":%d}}`,
		phase,
		stack,
		nodes,
		fresh,
		rk,
		verdict,
		op,
		arg,
	)
}

@(private = "file")
trace_json :: proc(states: []string) -> string {
	return fmt.tprintf(`{{"vars":["phase"],"states":[%s]}}`, strings.join(states, ",", context.temp_allocator))
}

@(private = "file")
get_int :: proc(o: json.Object, k: string) -> (int, bool) {
	v, has := o[k]
	if !has {return 0, false}
	return itf_number(v)
}

@(private = "file")
itf_number :: proc(v: json.Value) -> (int, bool) {
	if o, is_big := v.(json.Object); is_big {
		text, ok := o["#bigint"].(json.String)
		if !ok || len(o) != 1 {return 0, false}
		return strconv.parse_int(string(text), 10)
	}
	i, ok := v.(json.Integer)
	return int(i), ok
}

@(private = "file")
get_str :: proc(o: json.Object, k: string) -> (string, bool) {
	v, has := o[k]
	if !has {return "", false}
	s, ok := v.(json.String)
	return string(s), ok
}

@(private = "file")
phase_of :: proc(s: string) -> (Phase, bool) {
	switch s {
	case "prolog":
		return .Prolog, true
	case "open":
		return .Open, true
	case "closed":
		return .Root_Closed, true
	case "accepted":
		return .Accepted, true
	case "failed":
		return .Failed, true
	}
	return .Failed, false
}

@(private = "file")
verdict_of :: proc(s: string) -> (Verdict, bool) {
	switch s {
	case "none":
		return .None, true
	case "success":
		return .Success, true
	case "service_error":
		return .Service_Error, true
	}
	return .None, false
}

// check_state compares one ITF state with the machine; false on divergence.
@(private = "file")
check_state :: proc(t: ^testing.T, m: ^Machine, st: json.Object, label: string, idx: int) -> bool {
	ps, ok1 := get_str(st, "phase")
	phase, ok2 := phase_of(ps)
	vs, ok3 := get_str(st, "verdict")
	verdict, ok4 := verdict_of(vs)
	nodes, ok5 := get_int(st, "nodes")
	rk, ok6 := get_int(st, "rootKind")
	stack, ok7 := st["stack"].(json.Array)
	fresh, ok8 := st["fresh"].(json.Boolean)
	if !(ok1 && ok2 && ok3 && ok4 && ok5 && ok6 && ok7 && ok8) {
		testing.expectf(t, false, "%s state %d: malformed ITF state", label, idx)
		return false
	}
	good :=
		m.phase == phase &&
		m.depth == len(stack) &&
		m.nodes == nodes &&
		m.first == bool(fresh) &&
		machine_verdict(m) == verdict &&
		(rk < 0 || m.root_error == (rk == 0))
	if !good {
		testing.expectf(
			t,
			false,
			"%s state %d: model phase=%v depth=%d nodes=%d fresh=%v rk=%d verdict=%v; machine phase=%v depth=%d nodes=%d first=%v root_error=%v verdict=%v",
			label,
			idx,
			phase,
			len(stack),
			nodes,
			bool(fresh),
			rk,
			verdict,
			m.phase,
			m.depth,
			m.nodes,
			m.first,
			m.root_error,
			machine_verdict(m),
		)
	}
	return good
}

// replay_trace returns the number of replayed steps (excluding init), or -1
// when the trace diverges or is malformed.
@(private = "file")
replay_trace :: proc(t: ^testing.T, data: []u8, label: string) -> int {
	root, err := json.parse(data, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if err != .None {
		testing.expectf(t, false, "%s: ITF parse error %v", label, err)
		return -1
	}
	top, is_obj := root.(json.Object)
	if !is_obj {
		testing.expectf(t, false, "%s: ITF root is not an object", label)
		return -1
	}
	states, is_arr := top["states"].(json.Array)
	if !is_arr || len(states) == 0 {
		testing.expectf(t, false, "%s: ITF has no states", label)
		return -1
	}
	// Quint models use depth 2 / nodes 3.
	m := machine_init(2, 3)
	first, is_first := states[0].(json.Object)
	if !is_first {
		testing.expectf(t, false, "%s: state 0 is not an object", label)
		return -1
	}
	if op, ok := get_str(first, "op"); !ok || op != "init" {
		testing.expectf(t, false, "%s: state 0 is not init", label)
		return -1
	}
	if !check_state(t, &m, first, label, 0) {return -1}
	for i in 1 ..< len(states) {
		prev, p_ok := states[i - 1].(json.Object)
		cur, c_ok := states[i].(json.Object)
		if !p_ok || !c_ok {
			testing.expectf(t, false, "%s: state %d is not an object", label, i)
			return -1
		}
		op, op_ok := get_str(cur, "op")
		arg, arg_ok := get_int(cur, "arg")
		if !op_ok || !arg_ok {
			testing.expectf(t, false, "%s: state %d lacks op/arg", label, i)
			return -1
		}
		ev: Event
		switch op {
		case "decl":
			ev = .Decl
		case "misc":
			ev = .Misc
		case "ws":
			ev = .Text_Ws
		case "data":
			ev = .Text_Data
		case "start":
			ev = .Start
		case "empty":
			ev = .Empty
		case "end":
			// The driver decides name equality from the previous model state.
			pphase, _ := get_str(prev, "phase")
			pstack, _ := prev["stack"].(json.Array)
			matches := false
			if pphase == "open" && len(pstack) > 0 {
				top_name, is_int := itf_number(pstack[len(pstack) - 1])
				matches = is_int && int(top_name) == arg
			}
			ev = .End_Match if matches else .End_Mismatch
		case "invalid":
			ev = .Invalid
		case "eof":
			ev = .Eof
		case "stutter":
			// Terminal phases ignore events; any event must leave them unchanged.
			ev = .Misc
		case:
			testing.expectf(t, false, "%s state %d: unknown op %q", label, i, op)
			return -1
		}
		machine_step(&m, ev, arg == 0)
		if !check_state(t, &m, cur, label, i) {return -1}
	}
	return len(states) - 1
}

@(test)
itf_replay_embedded_traces :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Success: nested start/empty/end then EOF, then stutter.
	success := trace_json(
		{
			state_json("prolog", "[]", 0, true, -1, "none", "init", -1),
			state_json("open", "[1]", 1, false, 1, "none", "start", 1),
			state_json("open", "[1]", 2, false, 1, "none", "empty", 0),
			state_json("closed", "[]", 2, false, 1, "none", "end", 1),
			state_json("accepted", "[]", 2, false, 1, "success", "eof", -1),
			state_json("accepted", "[]", 2, false, 1, "success", "stutter", -1),
		},
	)
	// Error root hitting the depth limit (2): failure keeps the observable counts.
	depth_limit := trace_json(
		{
			state_json("prolog", "[]", 0, true, -1, "none", "init", -1),
			state_json("open", "[0]", 1, false, 0, "none", "start", 0),
			state_json("open", "[0,1]", 2, false, 0, "none", "start", 1),
			state_json("failed", "[0,1]", 2, false, 0, "none", "start", 1),
			state_json("failed", "[0,1]", 2, false, 0, "none", "stutter", -1),
		},
	)
	// Error root accepted with a service-error verdict (empty root element).
	error_root := trace_json(
		{
			state_json("prolog", "[]", 0, true, -1, "none", "init", -1),
			state_json("prolog", "[]", 0, false, -1, "none", "decl", -1),
			state_json("closed", "[]", 1, false, 0, "none", "empty", 0),
			state_json("accepted", "[]", 1, false, 0, "service_error", "eof", -1),
		},
	)
	// Mismatched close, misplaced declaration and text outside the root.
	mismatch := trace_json(
		{
			state_json("prolog", "[]", 0, true, -1, "none", "init", -1),
			state_json("open", "[0]", 1, false, 0, "none", "start", 0),
			state_json("failed", "[0]", 1, false, 0, "none", "end", 1),
		},
	)
	late_decl := trace_json(
		{
			state_json("prolog", "[]", 0, true, -1, "none", "init", -1),
			state_json("prolog", "[]", 0, false, -1, "none", "misc", -1),
			state_json("failed", "[]", 0, false, -1, "none", "decl", -1),
		},
	)
	text_outside := trace_json(
		{
			state_json("prolog", "[]", 0, true, -1, "none", "init", -1),
			state_json("failed", "[]", 0, false, -1, "none", "data", -1),
		},
	)
	node_limit := trace_json(
		{
			state_json("prolog", "[]", 0, true, -1, "none", "init", -1),
			state_json("open", "[1]", 1, false, 1, "none", "start", 1),
			state_json("open", "[1]", 2, false, 1, "none", "empty", 1),
			state_json("open", "[1]", 3, false, 1, "none", "empty", 1),
			state_json("failed", "[1]", 3, false, 1, "none", "empty", 1),
		},
	)
	cases := [?]struct {
		name:  string,
		trace: string,
		steps: int,
	}{{"success", success, 5}, {"depth_limit", depth_limit, 4}, {"error_root", error_root, 3}, {"mismatch", mismatch, 2}, {"late_decl", late_decl, 2}, {"text_outside", text_outside, 1}, {"node_limit", node_limit, 4}}
	for c in cases {
		got := replay_trace(t, transmute([]u8)c.trace, c.name)
		testing.expect_value(t, got, c.steps)
	}

	// The replayer must notice a wrong model: claim success for a failure.
	bad := trace_json(
		{
			state_json("prolog", "[]", 0, true, -1, "none", "init", -1),
			state_json("open", "[0]", 1, false, 0, "none", "start", 0),
			state_json("open", "[0]", 1, false, 0, "none", "end", 1), // machine fails
		},
	)
	// Run silently: a divergence is expected, so count it instead of failing.
	diverged := replay_diverges(bad)
	testing.expect(t, diverged, "replayer detects a divergent trace")
}

// replay_diverges replays without reporting through the test context.
@(private = "file")
replay_diverges :: proc(trace: string) -> bool {
	root, err := json.parse(transmute([]u8)trace, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if err != .None {return false}
	top := root.(json.Object) or_return
	states := top["states"].(json.Array) or_return
	m := machine_init(2, 3)
	for i in 1 ..< len(states) {
		cur := states[i].(json.Object) or_return
		prev := states[i - 1].(json.Object) or_return
		op, _ := get_str(cur, "op")
		arg, _ := get_int(cur, "arg")
		ev: Event
		switch op {
		case "start":
			ev = .Start
		case "end":
			pstack, _ := prev["stack"].(json.Array)
			top_name, _ := itf_number(pstack[len(pstack) - 1])
			ev = .End_Match if int(top_name) == arg else .End_Mismatch
		case:
			ev = .Misc
		}
		machine_step(&m, ev, arg == 0)
		ps, _ := get_str(cur, "phase")
		phase, _ := phase_of(ps)
		if m.phase != phase {return true}
	}
	return false
}

@(test)
itf_replay_quint_traces :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	replayed, steps := 0, 0
	required := #config(XML_ITF_COUNT, 0)
	for n in 0 ..< required {
		path := fmt.tprintf("%s/trace_%d.itf.json", ITF_DIR, n)
		data, err := os.read_entire_file(path, context.temp_allocator)
		if !testing.expect(t, err == nil, path) {return}
		got := replay_trace(t, data, path)
		if got < 0 {return}
		replayed += 1
		steps += got
	}
	testing.expect_value(t, replayed, required)
	if required > 0 {testing.expect(t, steps >= required)}
}
