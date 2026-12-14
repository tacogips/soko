package s3xml

// Pure document-phase state machine (modelled in parser.qnt). The parser
// feeds it one event per lexical item; it owns the depth/node limits, the
// declaration-first rule, root completion and the Error-root verdict.
// No IO, no allocation.

Phase :: enum u8 {
	Prolog, // before the root element
	Open, // inside the root element
	Root_Closed, // root closed, trailing misc only
	Accepted, // EOF reached after one complete root (absorbing)
	Failed, // absorbing
}

Event :: enum u8 {
	Decl, // XML declaration (only legal as the very first event)
	Misc, // comment or processing instruction
	Text_Ws, // XML whitespace only
	Text_Data, // any non-whitespace character data or CDATA
	Start,
	Empty,
	End_Match, // closing tag equal to the open element
	End_Mismatch, // closing tag that does not match (or nothing open)
	Invalid, // any lexical error
	Eof,
}

Verdict :: enum u8 {
	None,
	Success,
	Service_Error,
}

Machine :: struct {
	phase:      Phase,
	depth:      int,
	nodes:      int,
	first:      bool, // no event consumed yet (declaration still eligible)
	root_error: bool, // root element is the S3 Error element
	limit_hit:  bool, // failure was caused by a depth/node limit
	max_depth:  int,
	max_nodes:  int,
}

machine_init :: proc(max_depth := MAX_DEPTH, max_nodes := MAX_NODES) -> Machine {
	return Machine{phase = .Prolog, first = true, max_depth = max_depth, max_nodes = max_nodes}
}

@(private = "file")
machine_fail :: proc(m: ^Machine) -> bool {
	m.phase = .Failed
	return false
}

// machine_step applies one event. Returns false iff the machine is (now) in
// the Failed phase. Terminal phases ignore further events. `root_error` is
// only read for the root Start/Empty event.
machine_step :: proc(m: ^Machine, ev: Event, root_error := false) -> bool {
	switch m.phase {
	case .Failed:
		return false
	case .Accepted:
		return true
	case .Prolog, .Open, .Root_Closed:
	}
	was_first := m.first
	m.first = false
	switch ev {
	case .Decl:
		if !was_first {return machine_fail(m)}
	case .Misc, .Text_Ws:
	case .Text_Data:
		if m.phase != .Open {return machine_fail(m)}
	case .Start, .Empty:
		if m.phase == .Root_Closed {return machine_fail(m)}
		if m.depth >= m.max_depth || m.nodes >= m.max_nodes {
			m.limit_hit = true
			return machine_fail(m)
		}
		m.nodes += 1
		if m.depth == 0 {m.root_error = root_error}
		if ev == .Start {
			m.depth += 1
			m.phase = .Open
		} else if m.depth == 0 {
			m.phase = .Root_Closed
		}
	case .End_Match:
		if m.phase != .Open || m.depth == 0 {return machine_fail(m)}
		m.depth -= 1
		if m.depth == 0 {m.phase = .Root_Closed}
	case .End_Mismatch, .Invalid:
		return machine_fail(m)
	case .Eof:
		if m.phase != .Root_Closed {return machine_fail(m)}
		m.phase = .Accepted
	}
	return true
}

// machine_verdict is meaningful only in the Accepted phase.
machine_verdict :: proc(m: ^Machine) -> Verdict {
	if m.phase != .Accepted {return .None}
	return m.root_error ? .Service_Error : .Success
}
