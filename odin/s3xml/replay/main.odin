// Replays traces of ../parser.qnt on the shipped code, in two ways:
//
//   * each event is one machine_step of a real Machine with the limits of the
//     model, and every field of the machine is compared;
//   * the text of all events so far is given to the real parse_document with the
//     same limits, and its failure, verdict and number of nodes are compared.
//
// The trace supplies the events only. Whether a closing tag matches is decided
// from the names this runner has opened itself.
package main

import "core:mem"
import "core:os"
import q "../../../quint-odin"
import s3xml ".."

// Limits of the model (parser.qnt: MAX_DEPTH and MAX_NODES).
MODEL_DEPTH :: 2
MODEL_NODES :: 3

State :: struct {
	m:       s3xml.Machine,
	stepped: bool, // what the last machine_step returned
	prev:    Maybe(s3xml.Phase),
	names:   [dynamic]int, // open elements
	text:    [dynamic]u8, // the document so far

	// What parse_document said about text.
	doc:         s3xml.Failure,
	doc_verdict: s3xml.Verdict,
	doc_nodes:   int,
}

cleanup :: proc(s: ^State) {
	delete(s.names)
	delete(s.text)
	s^ = {}
}

// text_of is the document text of an event.
text_of :: proc(act: Action) -> string {
	is_error := act.name == 0
	switch act.op {
	case .Init, .Eof:     return ""
	case .Decl:           return `<?xml version="1.0"?>`
	case .Misc, .Stutter: return "<!--c-->"
	case .Ws:             return " "
	case .Data:           return "x"
	case .Start:          return "<Error>" if is_error else "<a>"
	case .Empty:          return "<Error/>" if is_error else "<a/>"
	case .End:            return "</Error>" if is_error else "</a>"
	case .Invalid:        return "<!DOCTYPE a>"
	}
	return ""
}

// event_of is the machine event. A terminal machine ignores the .Misc of a stutter.
event_of :: proc(s: ^State, act: Action) -> s3xml.Event {
	switch act.op {
	case .Decl:                  return .Decl
	case .Init, .Misc, .Stutter: return .Misc
	case .Ws:                    return .Text_Ws
	case .Data:                  return .Text_Data
	case .Start:                 return .Start
	case .Empty:                 return .Empty
	case .End:
		matches := len(s.names) > 0 && s.names[len(s.names) - 1] == act.name
		return .End_Match if matches else .End_Mismatch
	case .Invalid:               return .Invalid
	case .Eof:                   return .Eof
	}
	return .Invalid
}

// parse gives the text to the real parser and keeps its answer.
parse :: proc(s: ^State, max_depth, max_nodes: int) {
	d, f := s3xml.parse_document(s.text[:], context.allocator, max_depth, max_nodes)
	s.doc, s.doc_verdict, s.doc_nodes = f, d.verdict, len(d.nodes)
	if f == .None { s3xml.document_destroy(&d) }
}

apply_init :: proc(s: ^State, act: Action) -> bool {
	if act.op != .Init { return false }
	err: mem.Allocator_Error
	s.names, err = make([dynamic]int, context.allocator)
	if err != nil { return false }
	s.text, err = make([dynamic]u8, context.allocator)
	if err != nil { return false }
	s.m = s3xml.machine_init(MODEL_DEPTH, MODEL_NODES)
	s.stepped = true
	parse(s, MODEL_DEPTH, MODEL_NODES)
	return true
}

apply_step :: proc(s: ^State, act: Action) -> bool {
	ended := s.m.phase == .Accepted || s.m.phase == .Failed
	if act.op == .Init || (act.op == .Stutter) != ended { return false }
	s.prev = s.m.phase
	ev := event_of(s, act)
	s.stepped = s3xml.machine_step(&s.m, ev, act.name == 0)
	if s.stepped {
		#partial switch ev {
		case .Start:
			if _, err := append(&s.names, act.name); err != nil { return false }
		case .End_Match:
			pop(&s.names)
		}
	}
	text := text_of(act)
	if n, err := append(&s.text, text); err != nil || n != len(text) { return false }
	parse(s, MODEL_DEPTH, MODEL_NODES)
	return true
}

// expected_document is what parse_document must say about the text of a state.
expected_document :: proc(e: Expected) -> (f: s3xml.Failure, v: s3xml.Verdict, nodes: int) {
	switch e.phase {
	case .Prolog, .Open:
		return .Malformed, .None, 0 // the document is cut
	case .Root_Closed, .Accepted:
		return .None, .Service_Error if e.root_kind == 0 else .Success, e.nodes
	case .Failed:
		return .Limit if e.cause == .Limit else .Malformed, .None, 0
	}
	return .Malformed, .None, 0
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	m := &s.m
	root_kind := -1
	if m.nodes > 0 { root_kind = 0 if m.root_error else 1 }
	cause := Cause.None
	if m.limit_hit {
		cause = .Limit
	} else if m.phase == .Failed {
		cause = .Form
	}
	ok := q.check_field(diffs, "phase", e.phase, m.phase)
	ok = q.check_field(diffs, "prev", e.prev, s.prev) && ok
	ok = q.check_field(diffs, "stepped", e.phase != .Failed, s.stepped) && ok
	ok = q.check_field(diffs, "depth", len(e.stack), m.depth) && ok
	ok = q.check_list(diffs, "stack", e.stack, s.names[:]) && ok
	ok = q.check_field(diffs, "nodes", e.nodes, m.nodes) && ok
	ok = q.check_field(diffs, "fresh", e.fresh, m.first) && ok
	ok = q.check_field(diffs, "rootKind", e.root_kind, root_kind) && ok
	ok = q.check_field(diffs, "verdict", e.verdict, s3xml.machine_verdict(m)) && ok
	ok = q.check_field(diffs, "cause", e.cause, cause) && ok

	f, v, nodes := expected_document(e)
	ok = q.check_field(diffs, "document", f, s.doc) && ok
	ok = q.check_field(diffs, "document verdict", v, s.doc_verdict) && ok
	ok = q.check_field(diffs, "document nodes", nodes, s.doc_nodes) && ok
	return ok
}

action_name :: proc(act: Action) -> string {
	return OP_NAMES[act.op]
}

Driver :: q.Driver(State, Expected, Action)

driver :: proc() -> Driver {
	return {
		name            = "s3xml",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
}

main :: proc() {
	os.exit(q.run_cli(driver()))
}
