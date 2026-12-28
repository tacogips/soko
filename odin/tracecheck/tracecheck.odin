// Package tracecheck is test support for the replay runners. It replays a trace
// held in memory, so that a test can cut it or change one of its values.
package tracecheck

import "core:mem"
import "core:strings"
import q "../../quint-odin"

// run replays the first `count` states of an ITF text, or all when count is 0.
// The result owns its strings: release it with quint_odin.destroy_failure.
// Its kind is .None when the trace agrees.
run :: proc(d: q.Driver($S, $E, $A), text: string, count := 0) -> (f: q.Failure) {
	// The driver resets the temporary allocator after each step; text may live there.
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	context.temp_allocator = mem.dynamic_arena_allocator(&scratch)

	tr: q.Trace
	if err := q.parse_trace(&tr, transmute([]u8)text, context.allocator); err != nil {
		q.set_failure(&f, .Parse, 0, "-", "", q.error_string(err))
		return f
	}
	defer q.destroy_trace(&tr)
	all := tr.states
	defer tr.states = all
	if count > 0 { tr.states = all[:min(count, len(all))] }
	q.replay_trace(d, &tr, "trace", &f)
	return f
}

// changed replaces the first `old` in the given state. ok is false when the state
// does not contain it, so a test cannot pass by changing nothing.
changed :: proc(text: string, state: int, old, new: string, allocator := context.temp_allocator) -> (out: string, ok: bool) {
	from, to := span(text, state) or_return
	at := strings.index(text[from:to], old)
	if at < 0 { return "", false }
	at += from
	joined, err := strings.concatenate({text[:at], new, text[at + len(old):]}, allocator)
	return joined, err == nil
}

// span finds the bytes of one state by the index that Quint writes into it.
@(private)
span :: proc(text: string, state: int) -> (from, to: int, ok: bool) {
	MARK :: `{"#meta":{"index":`
	to = 0
	for _ in 0 ..= state {
		at := strings.index(text[to:], MARK)
		if at < 0 { return 0, 0, false }
		from = to + at
		to = from + len(MARK)
	}
	next := strings.index(text[to:], MARK)
	to = len(text) if next < 0 else to + next
	return from, to, true
}

// has says whether a field is among the differences.
has :: proc(f: q.Failure, field: string) -> bool {
	for d in f.diffs { if d.field == field { return true } }
	return false
}

// states counts the states of an ITF text.
states :: proc(text: string) -> int {
	return strings.count(text, `{"#meta":{"index":`)
}
