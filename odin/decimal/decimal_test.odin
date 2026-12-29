#+test
package decimal

import "core:testing"

TOP :: max(u64)

@(test)
append_digit_at_its_limits :: proc(t: ^testing.T) {
	Case :: struct {
		n, d, base, most: u64,
		want:             Number,
	}
	for c in ([?]Case {
		{1844674407370955161, 5, 10, TOP, {TOP, true}},
		{1844674407370955161, 6, 10, TOP, {}},
		{1844674407370955162, 0, 10, TOP, {}},
		{TOP, 9, 10, TOP, {}},
		{0, 7, 10, 5, {}},
		{0, 5, 10, 5, {5, true}},
		{0x10FFF, 15, 16, 0x10FFFF, {0x10FFFF, true}},
		{0x11000, 0, 16, 0x10FFFF, {}},
		{0, 0, 10, 0, {0, true}},
		{TOP, 0, 1, TOP, {TOP, true}},
	}) {
		testing.expectf(t, append_digit(c.n, c.d, c.base, c.most) == c.want, "%v", c)
	}
}

// Every small case, against a sum in u128 that cannot overflow.
@(test)
append_digit_counts_right :: proc(t: ^testing.T) {
	for most in ([?]u64{0, 1, 5, 9, 10, 99, 100, TOP - 1, TOP}) {
		for base in ([?]u64{1, 2, 10, 16}) {
			for n in ([?]u64{0, 1, 2, 9, 10, 11, most / base, most / base + 1, most, TOP / base, TOP}) {
				for d in u64(0) ..= 16 {
					sum := u128(n) * u128(base) + u128(d)
					want := Number{u64(sum), true} if sum <= u128(most) else Number{}
					got := append_digit(n, d, base, most)
					if !testing.expectf(t, got == want, "%d * %d + %d up to %d: %v", n, base, d, most, got) { return }
				}
			}
		}
	}
}

read :: proc(text: string) -> Bounds {
	b: Bounds
	for c in transmute([]u8)text { b = bounds_byte(b, c) }
	return b
}

@(test)
bounds_accept_three_ordered_numbers_only :: proc(t: ^testing.T) {
	b := read("2-5/10")
	testing.expect_value(t, b, Bounds{.Total, true, 2, 5, 10})
	testing.expect(t, bounds_ok(b))
	b = read("0-18446744073709551614/18446744073709551615")
	testing.expect(t, bounds_ok(b) && b.last == TOP - 1 && b.total == TOP)
	for good in ([?]string{"0-0/1", "007-08/0009", "5-5/6"}) { testing.expectf(t, bounds_ok(read(good)), "%q", good) }
	for bad in ([?]string {
		"", "2", "2-", "2-5", "2-5/", "-5/10", "2-/10", "/", "-", "2/5-10", "0/5", "0-0-1", "2-5-10", "2-5/10/", "2-5/10-", "2--5/10",
		"5-2/10", "2-10/10", "2-5/*", "*/10", " 2-5/10", "2-5/10 ", "+2-5/10", "2/5/10",
		"0-18446744073709551615/18446744073709551616", "18446744073709551616-0/1", "0-18446744073709551616/1",
	}) {
		testing.expectf(t, !bounds_ok(read(bad)), "%q", bad)
	}
}

// A refused byte is remembered: nothing after it is accepted, and no number survives.
@(test)
bounds_stay_bad :: proc(t: ^testing.T) {
	b := read("2-5x")
	testing.expect_value(t, b, Bounds{phase = .Bad})
	for c in 0 ..< 256 { testing.expect_value(t, bounds_byte(b, u8(c)), Bounds{phase = .Bad}) }
}

@(test)
resolve_matches_a_scan :: proc(t: ^testing.T) {
	testing.expect_value(t, resolve(.Open, 9, 0, 0, 10), Span{9, 9, true})
	testing.expect_value(t, resolve(.Open, 10, 0, 0, 10), Span{})
	testing.expect_value(t, resolve(.Closed, 2, 50, 0, 10), Span{2, 9, true})
	testing.expect_value(t, resolve(.Suffix, 0, 0, 400, 10), Span{0, 9, true})
	testing.expect_value(t, resolve(.Suffix, 0, 0, TOP, TOP), Span{0, TOP - 1, true})
	testing.expect_value(t, resolve(.Closed, TOP - 1, TOP, 0, TOP), Span{TOP - 1, TOP - 1, true})
	values := [?]u64{0, 1, 2, 3, 4, 5, 6, TOP - 2, TOP - 1, TOP}
	for size in u64(0) ..= 6 {
		for form in Form {
			for x in values {
				for y in values {
					want: Span
					for i in u64(0) ..< size {
						wanted: bool
						switch form {
						case .Closed: wanted = x <= i && i <= y
						case .Open:   wanted = x <= i
						case .Suffix: wanted = size - i <= x
						}
						if !wanted { continue }
						if !want.ok { want = {i, i, true} }
						want.last = i
					}
					got := resolve(form, x, y, x, size)
					if !testing.expectf(t, got == want, "%v %d %d of %d: %v, scan %v", form, x, y, size, got, want) { return }
				}
			}
		}
	}
}
