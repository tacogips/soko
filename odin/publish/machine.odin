// Package publish decides the order in which a staged file becomes visible and
// durable. It has no input or output: an executor performs `op`, then reports
// the result with `advance`.
package publish

Op :: enum u8 {
	Sync_Data,
	Close,
	Sync_Ancestor,
	Rename,
	Unlink,
	Sync_Parent,
	Stop,
}

Result :: enum u8 {
	Ok,
	Last,
	Failed,
}

Outcome :: enum u8 {
	Unchanged,
	Running,
	Published,
	Durable,
}

State :: struct {
	op:      Op,
	outcome: Outcome,
	durable: bool,
}

begin_replace :: proc(durable: bool) -> State {
	return State{op = .Sync_Data, outcome = .Running, durable = durable}
}

begin_remove :: proc(durable: bool) -> State {
	return State{op = .Unlink, outcome = .Running, durable = durable}
}

stop :: proc(s: ^State, outcome: Outcome) {
	s.op = .Stop
	s.outcome = outcome
}

advance :: proc(s: ^State, r: Result) {
	switch s.op {
	case .Sync_Data:
		if r == .Ok { s.op = .Close } else { stop(s, .Unchanged) }
	case .Close:
		if r != .Ok {
			stop(s, .Unchanged)
		} else if s.durable {
			s.op = .Sync_Ancestor
		} else {
			s.op = .Rename
		}
	case .Sync_Ancestor:
		if r == .Failed {
			stop(s, .Unchanged)
		} else if r == .Last {
			s.op = .Rename
		}
	case .Rename, .Unlink:
		if r != .Ok {
			stop(s, .Unchanged)
		} else if s.durable {
			s.op = .Sync_Parent
		} else {
			stop(s, .Published)
		}
	case .Sync_Parent:
		if r == .Ok { stop(s, .Durable) } else { stop(s, .Published) }
	case .Stop:
	}
}
