#+test
package parts

import "core:testing"

@(test)
parts_cover_every_small_span :: proc(t: ^testing.T) {
	testing.expect_value(t, count({0, 10, 4}), u64(3))
	testing.expect_value(t, part({0, 10, 4}, 0), Part{0, 3, 0, 4})
	testing.expect_value(t, part({0, 10, 4}, 1), Part{4, 7, 4, 4})
	testing.expect_value(t, part({0, 10, 4}, 2), Part{8, 9, 8, 2})
	for first in ([2]u64{0, 7}) {
		for length in u64(1) ..= 40 {
			for size in u64(1) ..= 12 {
				span := Span{first, length, size}
				visits: [40]int
				for index in 0 ..< count(span) {
					p := part(span, index)
					ok := p.offset + p.length <= length && p.length >= 1 && p.length <= size &&
					      p.first == first + p.offset && p.last == p.first + p.length - 1
					if !testing.expectf(t, ok, "%v part %d is %v", span, index, p) { return }
					for at in p.offset ..< p.offset + p.length { visits[at] += 1 }
				}
				for n, at in visits { testing.expectf(t, n == (1 if u64(at) < length else 0), "%v byte %d", span, at) }
			}
		}
	}
}

@(test)
parts_at_the_end_of_u64 :: proc(t: ^testing.T) {
	top := max(u64)
	span := Span{top - 9, 10, 4}
	testing.expect_value(t, count(span), u64(3))
	testing.expect_value(t, part(span, 0), Part{top - 9, top - 6, 0, 4})
	testing.expect_value(t, part(span, 2), Part{top - 1, top, 8, 2})
	testing.expect_value(t, count({0, top, 1}), top)
	testing.expect_value(t, part({0, top, 1}, top - 1), Part{top - 1, top - 1, top - 1, 1})
	testing.expect_value(t, count({0, top, top}), u64(1))
	testing.expect_value(t, part({0, top, top}, 0), Part{0, top - 1, 0, top})
	testing.expect_value(t, part({1, top, top}, 0), Part{1, top, 0, top})
}

// Row is one line of the table: what the event does with 3 parts, written on its own.
@(private = "file")
Row :: struct {
	stopped, left: bool, // before the event; left: a part is not claimed yet
	event:         Event,
	next, running, finished, received: i64, // what is added
	stops, answer: bool, // stopped afterwards, and the returned value
}
@(private = "file")
TABLE := [?]Row {
	{false, false, .Claim, 0, 0, 0, 0, false, false},
	{false, true, .Claim, 1, 1, 0, 0, false, true},
	{true, false, .Claim, 0, 0, 0, 0, true, false},
	{true, true, .Claim, 0, 0, 0, 0, true, false},
	{false, false, .Finish, 0, -1, 1, 5, false, true},
	{false, true, .Finish, 0, -1, 1, 5, false, true},
	{true, false, .Finish, 0, -1, 1, 5, true, true},
	{true, true, .Finish, 0, -1, 1, 5, true, true},
	{false, false, .Fail, 0, -1, 0, 0, true, true},
	{false, true, .Fail, 0, -1, 0, 0, true, true},
	{true, false, .Fail, 0, -1, 0, 0, true, false},
	{true, true, .Fail, 0, -1, 0, 0, true, false},
	{false, false, .Stop, 0, 0, 0, 0, true, true},
	{false, true, .Stop, 0, 0, 0, 0, true, true},
	{true, false, .Stop, 0, 0, 0, 0, true, false},
	{true, true, .Stop, 0, 0, 0, 0, true, false},
}

@(test)
advance_every_small_state :: proc(t: ^testing.T) {
	PARTS :: 3
	seen: [len(TABLE)]int
	for next in u64(0) ..= PARTS {
		for running in 0 ..= next {
			for finished in 0 ..= next - running {
				for stopped in ([2]bool{false, true}) {
					for event in Event {
						// A caller finishes and fails only a part that it holds, and
						// a part is given up only when the download stops.
						if (event == .Finish || event == .Fail) && running == 0 { continue }
						if !stopped && running + finished != next { continue }
						before := State{next, running, finished, finished * 5, stopped}
						s := before
						answer := advance(&s, PARTS, event, 5)
						for r, i in TABLE {
							if r.stopped != stopped || r.left != (next < PARTS) || r.event != event { continue }
							seen[i] += 1
							want := State {
								next     = u64(i64(next) + r.next),
								running  = u64(i64(running) + r.running),
								finished = u64(i64(finished) + r.finished),
								received = u64(i64(finished * 5) + r.received),
								stopped  = r.stops,
							}
							testing.expectf(t, s == want && answer == r.answer, "%v %v: %v %v", before, event, s, answer)
						}
					}
				}
			}
		}
	}
	for n, i in seen { testing.expectf(t, n > 0, "row %d was never used", i) }
}

@(test)
complete_needs_everything :: proc(t: ^testing.T) {
	span := Span{7, 10, 4}
	whole := State{next = 3, finished = 3, received = 10}
	testing.expect(t, complete(whole, span))
	wrong := [?]State {
		{next = 3, finished = 3, received = 10, stopped = true},
		{next = 3, finished = 3, received = 10, running = 1},
		{next = 3, finished = 2, received = 10},
		{next = 3, finished = 3, received = 9},
		{next = 3, finished = 3, received = 11},
		{},
	}
	for s in wrong { testing.expectf(t, !complete(s, span), "%v", s) }
}
