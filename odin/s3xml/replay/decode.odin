package main

import "core:mem"
import q "../../../quint-odin"
import s3xml ".."

// Decoders of one state of ../parser.qnt. Each name is checked, and decode_action
// looks at the event only.

Op :: enum u8 {
	Init,
	Decl,
	Misc,
	Ws,
	Data,
	Start,
	Empty,
	End,
	Invalid,
	Eof,
	Stutter,
}

@(rodata)
OP_NAMES := [Op]string {
	.Init    = "init",
	.Decl    = "decl",
	.Misc    = "misc",
	.Ws      = "ws",
	.Data    = "data",
	.Start   = "start",
	.Empty   = "empty",
	.End     = "end",
	.Invalid = "invalid",
	.Eof     = "eof",
	.Stutter = "stutter",
}

// Action is one event. name is 0 for the S3 Error element, 1 for another one and
// -1 for an event without an element.
Action :: struct {
	op:   Op,
	name: int,
}

Cause :: enum u8 {
	None,
	Form,
	Limit,
}

Expected :: struct {
	phase:     s3xml.Phase,
	prev:      Maybe(s3xml.Phase), // nil before the first event
	stack:     []int, // names of the open elements; lives as long as the step
	nodes:     int,
	fresh:     bool,
	root_kind: int, // -1 before the root
	verdict:   s3xml.Verdict,
	cause:     Cause,
}

FIELDS := [?]string{"phase", "stack", "nodes", "fresh", "rootKind", "verdict", "cause", "prev", "op", "arg"}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

phase_of :: proc(s: string) -> (s3xml.Phase, q.Decode_Error) {
	switch s {
	case "prolog":   return .Prolog, nil
	case "open":     return .Open, nil
	case "closed":   return .Root_Closed, nil
	case "accepted": return .Accepted, nil
	case "failed":   return .Failed, nil
	}
	return .Failed, fault("unknown phase")
}

verdict_of :: proc(s: string) -> (s3xml.Verdict, q.Decode_Error) {
	switch s {
	case "none":          return .None, nil
	case "success":       return .Success, nil
	case "service_error": return .Service_Error, nil
	}
	return .None, fault("unknown verdict")
}

cause_of :: proc(s: string) -> (Cause, q.Decode_Error) {
	switch s {
	case "none":  return .None, nil
	case "form":  return .Form, nil
	case "limit": return .Limit, nil
	}
	return .None, fault("unknown cause")
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, FIELDS[:]) or_return
	op := q.expect_string(q.field_value(row, "op")) or_return
	act.name = q.expect_int(q.field_value(row, "arg"), int) or_return
	known := false
	for name, o in OP_NAMES {
		if name == op { act.op, known = o, true }
	}
	if !known { return {}, fault("unknown op") }
	#partial switch act.op {
	case .Start, .Empty, .End:
		if act.name != 0 && act.name != 1 { return {}, fault("unknown element name") }
	case:
		if act.name != -1 { return {}, fault("a name without an element") }
	}
	return act, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, FIELDS[:]) or_return
	e.phase = phase_of(q.expect_string(q.field_value(row, "phase")) or_return) or_return
	prev := q.expect_string(q.field_value(row, "prev")) or_return
	if prev != "none" { e.prev = phase_of(prev) or_return }
	e.nodes = q.expect_int(q.field_value(row, "nodes"), int) or_return
	e.fresh = q.expect_bool(q.field_value(row, "fresh")) or_return
	e.root_kind = q.expect_int(q.field_value(row, "rootKind"), int) or_return
	if e.root_kind < -1 || e.root_kind > 1 { return {}, fault("unknown root kind") }
	e.verdict = verdict_of(q.expect_string(q.field_value(row, "verdict")) or_return) or_return
	e.cause = cause_of(q.expect_string(q.field_value(row, "cause")) or_return) or_return
	items := q.expect_list(q.field_value(row, "stack")) or_return
	e.stack = q.alloc_slice(int, len(items), a) or_return
	for item, i in items { e.stack[i] = q.expect_int(item, int) or_return }
	return e, nil
}
