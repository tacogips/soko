#+test
package partial

import "core:testing"

@(test)
entries_lie_side_by_side :: proc(t: ^testing.T) {
	for item in ([?][2]u64{{0, 0}, {1, 32}, {255, 8160}, {256, 8192}, {1 << 58 - 1, 1 << 63 - 32}}) {
		testing.expect_value(t, entry_offset(item[0]), item[1])
	}
}

@(test)
numbers_begin_with_the_low_byte :: proc(t: ^testing.T) {
	cases := [?]struct {
		n:    u64,
		want: [8]u8,
	} {
		{0, {}},
		{1, {0 = 1}},
		{255, {0 = 255}},
		{256, {1 = 1}},
		{0x0102030405060708, {8, 7, 6, 5, 4, 3, 2, 1}},
		{max(u64), {0 ..< 8 = 255}},
	}
	for item in cases {
		for want, i in item.want { testing.expectf(t, length_byte(item.n, u64(i)) == want, "byte %d of %d", i, item.n) }
	}
}

@(test)
files_that_stay :: proc(t: ^testing.T) {
	testing.expect_value(t, leave(false, false), Leave.Both)
	testing.expect_value(t, leave(false, true), Leave.None)
	testing.expect_value(t, leave(true, false), Leave.Data)
	testing.expect_value(t, leave(true, true), Leave.Data)
}
