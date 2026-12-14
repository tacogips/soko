package s3xml

import "core:testing"

// Conformance of machine.odin against an independent reference transcription
// of odin/s3xml/parser.qnt (same small bounds: depth 2, nodes 3). All event
// sequences up to length 5 over the Quint action alphabet are enumerated and
// every observable (phase, depth, nodes, verdict) is compared after init and
// after each step, and the Quint `safe` invariant is re-evaluated.
//
// Scope: this covers the abstract phase machine only. It says nothing about
// lexical correctness or memory safety. ITF trace replay is in
// itf_replay_test.odin.

@(private = "file")
REF_MAX_DEPTH :: 2
@(private = "file")
REF_MAX_NODES :: 3

@(private = "file")
Ref :: struct {
	phase: Phase,
	stack: [REF_MAX_DEPTH]int,
	sp:    int,
	nodes: int,
	first: bool,
	rk:    int, // -1 none, 0 Error root, 1 other
}

@(private = "file")
Ev :: struct {
	kind: Event,
	name: int,
}

@(private = "file")
ALPHABET :: [?]Ev {
	{.Decl, 0},
	{.Misc, 0},
	{.Text_Ws, 0},
	{.Text_Data, 0},
	{.Start, 0},
	{.Start, 1},
	{.Empty, 0},
	{.Empty, 1},
	{.End_Match, 0}, // closing tag named 0
	{.End_Match, 1}, // closing tag named 1
	{.Invalid, 0},
	{.Eof, 0},
}

@(private = "file")
ref_step :: proc(r: ^Ref, e: Ev) {
	if r.phase == .Accepted || r.phase == .Failed {return}
	fail := false
	switch e.kind {
	case .Decl:
		fail = !r.first
	case .Misc, .Text_Ws:
	case .Text_Data:
		fail = r.phase != .Open
	case .Start, .Empty:
		if r.phase == .Root_Closed || r.sp >= REF_MAX_DEPTH || r.nodes >= REF_MAX_NODES {
			fail = true
		} else {
			if r.sp == 0 {r.rk = e.name == 0 ? 0 : 1}
			r.nodes += 1
			if e.kind == .Start {
				r.stack[r.sp] = e.name
				r.sp += 1
				r.phase = .Open
			} else if r.sp == 0 {
				r.phase = .Root_Closed
			}
		}
	case .End_Match, .End_Mismatch:
		if r.phase == .Open && r.sp > 0 && r.stack[r.sp - 1] == e.name {
			r.sp -= 1
			if r.sp == 0 {r.phase = .Root_Closed}
		} else {
			fail = true
		}
	case .Invalid:
		fail = true
	case .Eof:
		if r.phase == .Root_Closed {r.phase = .Accepted} else {fail = true}
	}
	r.first = false
	if fail {r.phase = .Failed}
}

@(private = "file")
safe :: proc(r: ^Ref) -> bool {
	if r.sp > REF_MAX_DEPTH || r.nodes > REF_MAX_NODES {return false}
	switch r.phase {
	case .Prolog:
		return r.sp == 0 && r.nodes == 0 && r.rk == -1
	case .Open:
		return r.sp > 0 && r.rk >= 0
	case .Root_Closed, .Accepted:
		return r.sp == 0 && r.rk >= 0 && r.nodes >= 1
	case .Failed:
	}
	return true
}

@(test)
machine_matches_reference_model_exhaustively :: proc(t: ^testing.T) {
	alphabet := ALPHABET
	N :: len(ALPHABET)
	total := 0
	for length in 1 ..= 5 {
		count := 1
		for _ in 0 ..< length {count *= N}
		for code in 0 ..< count {
			m := machine_init(REF_MAX_DEPTH, REF_MAX_NODES)
			r := Ref {
				phase = .Prolog,
				first = true,
				rk    = -1,
			}
			if m.phase != r.phase || m.depth != r.sp || m.nodes != r.nodes || !safe(&r) {
				testing.expect(t, false, "divergence immediately after init")
				return
			}
			names: [REF_MAX_DEPTH + 1]int // driver-side name stack for End matching
			sp := 0
			c := code
			for _ in 0 ..< length {
				e := alphabet[c % N]
				c /= N
				ev := e.kind
				switch e.kind {
				case .End_Match, .End_Mismatch:
					ev = (sp > 0 && names[sp - 1] == e.name) ? .End_Match : .End_Mismatch
				case .Decl, .Misc, .Text_Ws, .Text_Data, .Start, .Empty, .Invalid, .Eof:
				}
				before := m.depth
				machine_step(&m, ev, e.name == 0)
				ref_step(&r, e)
				// driver name stack follows the machine
				if (e.kind == .Start) && m.depth == before + 1 {
					names[sp] = e.name
					sp += 1
				} else if ev == .End_Match && m.depth == before - 1 {
					sp -= 1
				}
				ok :=
					m.phase == r.phase &&
					m.depth == r.sp &&
					m.nodes == r.nodes &&
					(m.phase != .Accepted || (machine_verdict(&m) == .Service_Error) == (r.rk == 0)) &&
					safe(&r)
				if !ok {
					testing.expectf(t, false, "divergence: seq code %d length %d phase %v/%v", code, length, m.phase, r.phase)
					return
				}
				if m.phase == .Accepted {
					testing.expect(t, machine_verdict(&m) != .None, "accepted has a verdict")
					testing.expect(t, (machine_verdict(&m) == .Success) == (r.rk != 0), "Error root excluded from success")
				}
			}
			total += 1
		}
	}
	testing.expect(t, total > 0, "enumerated sequences")
}

@(test)
machine_failure_is_absorbing :: proc(t: ^testing.T) {
	for ev in Event {
		m := machine_init()
		machine_step(&m, .Invalid)
		testing.expect(t, !machine_step(&m, ev), "stays failed")
		testing.expect_value(t, m.phase, Phase.Failed)
		testing.expect_value(t, machine_verdict(&m), Verdict.None)
	}
}
