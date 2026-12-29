#+test
package upload_layout

import "core:testing"

TOP :: max(u64)

@(test)
pieces_by_hand :: proc(t: ^testing.T) {
	cases := [?][3]u64 { // length, size, number
		{1, 1, 1}, {1, 2, 1}, {1, TOP, 1}, {2, 1, 2}, {63, 64, 1}, {64, 64, 1}, {65, 64, 2}, {128, 64, 2}, {129, 64, 3},
		{TOP, 1, TOP}, {TOP, 2, 1 << 63}, {TOP, TOP, 1}, {TOP, TOP - 1, 2}, {TOP - 1, TOP, 1},
	}
	for c in cases { testing.expectf(t, pieces(c[0], c[1]) == c[2], "%v: got %d", c, pieces(c[0], c[1])) }
}

@(test)
choose_by_hand :: proc(t: ^testing.T) {
	cases := [?]struct {
		length, wanted, most, longest: u64,
		want:                          Layout,
	} {
		{1, 1, 1, 1, {1, 1, true}},
		{1, 64, 3, 100, {64, 1, true}},
		{64, 64, 3, 64, {64, 1, true}},
		{65, 64, 3, 64, {64, 2, true}},
		{192, 64, 3, 64, {64, 3, true}}, // three full parts
		{193, 64, 3, 64, {}}, // one byte more needs longer parts
		{193, 64, 3, 65, {65, 3, true}},
		{195, 64, 3, 65, {65, 3, true}},
		{196, 64, 3, 65, {}},
		{10, 64, 3, 63, {}}, // the wanted size itself is too long
		{4, 1, 3, 9, {2, 2, true}}, // fewer parts than allowed
		{100, 1, 1, 100, {100, 1, true}},
		{101, 1, 1, 100, {}},
		{TOP, 1, TOP, 1, {1, TOP, true}},
		{TOP, 1, 1, TOP, {TOP, 1, true}},
		{TOP, 1, 1, TOP - 1, {}},
		{TOP, 5 << 20, 10_000, TOP, {1844674407370956, 10_000, true}},
		{50_000 << 20, 5 << 20, 10_000, 5 << 30, {5 << 20, 10_000, true}},
		{50_000 << 20 + 1, 5 << 20, 10_000, 5 << 30, {5 << 20 + 1, 10_000, true}},
	}
	for c in cases {
		got := choose(c.length, c.wanted, c.most, c.longest)
		testing.expectf(t, got == c.want, "%v: got %v", c, got)
	}
}

@(test)
fits_by_hand :: proc(t: ^testing.T) {
	cases := [?]struct {
		size, count, room: u64,
		want:              bool,
	} {
		{1, 1, 1, true}, {1, 1, 0, false}, {64, 2, 128, true}, {64, 2, 127, false}, {64, 3, 193, true}, {65, 3, 194, false},
		{TOP, 1, TOP, true}, {TOP, 2, TOP, false}, {1 << 63, 2, TOP, false}, {1 << 63 - 1, 2, TOP, true}, {1, TOP, TOP, true}, {2, TOP, TOP, false},
	}
	for c in cases { testing.expectf(t, fits(c.size, c.count, c.room) == c.want, "%v", c) }
}

// Every small case against a search that knows nothing of division.
@(test)
choose_against_a_search :: proc(t: ^testing.T) {
	for length in u64(1) ..= 40 {
		for wanted in u64(1) ..= 9 {
			for most in u64(1) ..= 6 {
				for longest in u64(0) ..= 12 {
					want: Layout
					for size in wanted ..= longest {
						if size * most < length { continue }
						want = {size, 1, true}
						for want.count * size < length { want.count += 1 }
						break
					}
					got := choose(length, wanted, most, longest)
					testing.expectf(t, got == want, "%d %d %d %d: got %v, want %v", length, wanted, most, longest, got, want)
				}
			}
		}
	}
}
