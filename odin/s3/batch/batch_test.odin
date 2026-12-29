#+test
package batch

import "core:testing"

@(test)
hear_every_cell :: proc(t: ^testing.T) {
	want := [Verdict][Entry]Verdict {
		.Unanswered    = {.Deleted = .Deleted, .Error = .Failed},
		.Deleted       = {.Deleted = .Deleted, .Error = .Contradiction},
		.Failed        = {.Deleted = .Contradiction, .Error = .Failed},
		.Contradiction = {.Deleted = .Contradiction, .Error = .Contradiction},
	}
	for row, v in want {
		for cell, e in row { testing.expectf(t, hear(v, e) == cell, "%v %v: got %v, want %v", v, e, hear(v, e), cell) }
	}
}

@(test)
join_every_cell :: proc(t: ^testing.T) {
	want := [Whole][Verdict]Whole {
		.Done    = {.Unanswered = .Unclear, .Deleted = .Done, .Failed = .Failed, .Contradiction = .Unclear},
		.Unclear = {.Unanswered = .Unclear, .Deleted = .Unclear, .Failed = .Failed, .Contradiction = .Unclear},
		.Failed  = {.Unanswered = .Failed, .Deleted = .Failed, .Failed = .Failed, .Contradiction = .Failed},
	}
	for row, w in want {
		for cell, v in row { testing.expectf(t, join(w, v) == cell, "%v %v: got %v, want %v", w, v, join(w, v), cell) }
	}
}

// The zero values are the start of both loops.
@(test)
the_loops_start_at_zero :: proc(t: ^testing.T) {
	v: Verdict
	w: Whole
	testing.expect(t, v == .Unanswered && w == .Done)
}
