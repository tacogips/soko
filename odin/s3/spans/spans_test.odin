#+test
package spans

import "core:testing"

@(private = "file")
TOP :: max(u64)

@(test)
inside_never_wraps :: proc(t: ^testing.T) {
	cases := [?]struct {
		w:    Want,
		size: u64,
		want: bool,
	} {
		{{TOP, 1}, TOP, false},
		{{1, TOP}, TOP, false},
		{{TOP, TOP}, TOP, false},
		{{TOP, 0}, TOP, true},
		{{0, TOP}, TOP, true},
		{{TOP - 1, 1}, TOP, true},
		{{0, 0}, 0, true},
		{{1, 0}, 0, false},
		{{0, 1}, 0, false},
		{{10, 0}, 10, true},
		{{11, 0}, 10, false},
		{{9, 1}, 10, true},
		{{9, 2}, 10, false},
	}
	for c in cases { testing.expectf(t, inside(c.w, c.size) == c.want, "%v in %d", c.w, c.size) }
}

// Each step of one span, with the numbers written by hand.
@(test)
a_span_grows_as_the_limits_allow :: proc(t: ^testing.T) {
	Step :: struct {
		w:     Want,
		joins: bool,
		after: Span,
	}
	cases := [?]struct {
		l:     Limits,
		first: Want,
		steps: []Step,
	} {
		{{3, 8, 3}, {0, 2}, {{{2, 1}, true, {0, 2, 0}}, {{5, 3}, true, {0, 7, 2}}, {{5, 3}, true, {0, 7, 2}}, {{8, 1}, false, {0, 7, 2}}}},
		{{3, 8, 3}, {0, 2}, {{{5, 3}, true, {0, 7, 3}}}}, // the gap is exactly the limit
		{{2, 8, 3}, {0, 2}, {{{5, 3}, false, {0, 1, 0}}}},
		{{3, 8, 2}, {0, 2}, {{{5, 3}, false, {0, 1, 0}}}},
		{{3, 7, 3}, {0, 2}, {{{5, 3}, false, {0, 1, 0}}}},
		{{1, 9, 2}, {0, 1}, {{{2, 1}, true, {0, 2, 1}}, {{4, 1}, true, {0, 4, 2}}, {{6, 1}, false, {0, 4, 2}}}}, // extra adds up
		{{0, 4, 0}, {0, 5}, {{{1, 2}, true, {0, 4, 0}}, {{4, 2}, false, {0, 4, 0}}}}, // one long range
		{{0, 8, 0}, {0, 6}, {{{4, 6}, false, {0, 5, 0}}}}, // overlaps, but would be too long
		{{TOP, TOP, TOP}, {0, 1}, {{{TOP - 1, 1}, true, {0, TOP - 1, TOP - 2}}}},
	}
	for c, i in cases {
		s := single(c.first)
		testing.expect_value(t, s, Span{c.first.offset, c.first.offset + c.first.length - 1, 0})
		for step, k in c.steps {
			testing.expectf(t, add(&s, step.w, c.l) == step.joins && s == step.after, "case %d step %d: %v", i, k, s)
		}
	}
}

@(test)
places_and_lengths :: proc(t: ^testing.T) {
	testing.expect_value(t, bytes({first = 3, last = 3}), u64(1))
	testing.expect_value(t, bytes({first = 0, last = TOP - 1}), TOP)
	testing.expect_value(t, place({first = 3, last = 9}, {offset = 5, length = 2}), u64(2))
	testing.expect_value(t, place({first = 3, last = 9}, {offset = 3, length = 2}), u64(0))
}

@(test)
room_is_exact :: proc(t: ^testing.T) {
	r := Room{limit = 10}
	testing.expect(t, take(&r, {first = 0, last = 5}) && r.used == 6)
	testing.expect(t, !take(&r, {first = 0, last = 4}) && r.used == 6)
	testing.expect(t, take(&r, {first = 6, last = 9}) && r.used == 10)
	testing.expect(t, !take(&r, {first = 0, last = 0}) && r.used == 10)
	r = {limit = TOP, used = TOP - 1} // a sum would wrap
	testing.expect(t, !take(&r, {first = 0, last = 1}) && take(&r, {first = 0, last = 0}) && r.used == TOP)
}
