// Package delivery counts what the caller of a streamed download was given. It sees numbers
// only: the client checks the answer, calls the caller's hooks and decides about repeats.
package delivery

// State belongs to one accepted answer. limit is the stated length if exact is set, otherwise
// the most that the caller allows.
State :: struct {
	limit:     u64,
	exact:     bool,
	told:      bool, // the caller knows about the object: no other attempt may follow
	stopped:   bool, // the caller wants nothing more
	delivered: u64,
}

accept :: proc(limit: u64, exact: bool) -> State {
	return State{limit = limit, exact = exact}
}

// fits says whether the caller may get a piece of this many bytes.
fits :: proc(s: State, bytes: u64) -> bool {
	return !s.stopped && bytes <= s.limit - s.delivered
}

// tell is true the one time that the caller is told about the object.
tell :: proc(s: ^State) -> bool {
	if s.told || s.stopped { return false }
	s.told = true
	return true
}

// give counts a piece that the caller gets now.
give :: proc(s: ^State, bytes: u64) -> bool {
	if !s.told || !fits(s^, bytes) { return false }
	s.delivered += bytes
	return true
}

stop :: proc(s: ^State) {
	s.stopped = true
}

// whole says that nothing is missing, as far as the server said how much there is.
whole :: proc(s: State) -> bool {
	return !s.stopped && (!s.exact || s.delivered == s.limit)
}
