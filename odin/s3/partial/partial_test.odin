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

@(test)
numbers_are_read_back :: proc(t: ^testing.T) {
	for n in ([?]u64{0, 1, 255, 256, 0x0102030405060708, 1 << 56, max(u64) - 1, max(u64)}) {
		got: u64
		#reverse for i in ([8]u64{0, 1, 2, 3, 4, 5, 6, 7}) { got = number_add(got, length_byte(n, i)) }
		testing.expect_value(t, got, n)
	}
	testing.expect_value(t, number_add(0x0102, 0x03), u64(0x010203))
}

@(test)
a_field_must_fit :: proc(t: ^testing.T) {
	M :: max(u64)
	cases := [?]struct {
		size, n: u64,
		want:    Left,
	} {
		{0, 0, {}},
		{7, 0, {}},
		{8, 0, {true, 0}},
		{8, 1, {}},
		{9, 0, {true, 1}},
		{20, 11, {true, 1}},
		{20, 12, {true, 0}},
		{20, 13, {}},
		{20, M, {}},
		{0, M, {}},
		{7, M, {}},
		{M, M, {}},
		{M, M - 7, {}},
		{M, M - 8, {true, 0}},
		{M, M - 9, {true, 1}},
	}
	for item in cases { testing.expectf(t, field_left(item.size, item.n) == item.want, "%v", item) }
}

@(test)
what_follows_a_get :: proc(t: ^testing.T) {
	cases := [?]struct {
		same, asked, other: bool,
		want:               Next,
	} {
		{false, false, false, .Fail},
		{false, true, false, .Fail},
		{false, true, true, .Fail},
		{true, false, false, .Fail},
		{true, false, true, .Fail},
		{true, true, true, .Ask_Plain},
		{true, true, false, .Give_Stored},
	}
	for item in cases {
		testing.expectf(t, after_get(false, item.same, item.asked, item.other) == item.want, "%v", item)
		testing.expectf(t, after_get(true, item.same, item.asked, item.other) == .Give_New, "%v", item)
	}
}
