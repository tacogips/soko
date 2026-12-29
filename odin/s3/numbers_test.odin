#+test
package s3

import "core:math/rand"
import "core:testing"

// The loops around odin/decimal and odin/calendar are not proved. These tests compare them with
// procedures that share nothing with the packages.

// next_text counts through every text of `alphabet` in buf[:n]. False: all seen.
@(private = "file")
next_text :: proc(alphabet: string, digits: []int, buf: []u8) -> bool {
	for i in 0 ..< len(digits) {
		digits[i] += 1
		if digits[i] < len(alphabet) {
			buf[i] = alphabet[digits[i]]
			return true
		}
		digits[i] = 0
		buf[i] = alphabet[0]
	}
	return false
}

@(private = "file")
plain_number :: proc(s: string) -> (v: u64, ok: bool) {
	sum: u128
	if s == "" { return 0, false }
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' { return 0, false }
		sum = sum * 10 + u128(s[i] - '0')
		if sum > u128(max(u64)) { return 0, false }
	}
	return u64(sum), true
}

@(test)
decimal_reader_on_every_short_text :: proc(t: ^testing.T) {
	alphabet := "019+-/ "
	for n in 0 ..= 4 {
		digits: [4]int
		buf: [4]u8
		for &c in buf { c = alphabet[0] }
		for {
			text := string(buf[:n])
			v, ok := parse_u64_dec(text)
			want, want_ok := plain_number(text)
			if !testing.expectf(t, v == want && ok == want_ok, "%q: %d %v", text, v, ok) { return }
			if !next_text(alphabet, digits[:n], buf[:n]) { break }
		}
	}
	for text in ([?]string{"18446744073709551614", "18446744073709551615", "18446744073709551616", "18446744073709551620", "99999999999999999999", "000000000000000000000000000001"}) {
		v, ok := parse_u64_dec(text)
		want, want_ok := plain_number(text)
		testing.expectf(t, v == want && ok == want_ok, "%q: %d %v", text, v, ok)
	}
}

// plain_content_range splits at the first '-' and the first '/', as the code did before
// odin/decimal read the text byte by byte.
@(private = "file")
plain_content_range :: proc(rest: string) -> (c: Content_Range, ok: bool) {
	dash, slash := -1, -1
	for i in 0 ..< len(rest) {
		if rest[i] == '-' && dash < 0 { dash = i }
		if rest[i] == '/' && slash < 0 { slash = i }
	}
	if dash <= 0 || slash <= dash + 1 || slash + 1 >= len(rest) { return {}, false }
	f, ok1 := plain_number(rest[:dash])
	l, ok2 := plain_number(rest[dash + 1:slash])
	total, ok3 := plain_number(rest[slash + 1:])
	if !ok1 || !ok2 || !ok3 || l < f || l >= total { return {}, false }
	return {f, l, total}, true
}

@(test)
content_range_on_every_short_text :: proc(t: ^testing.T) {
	alphabet := "012-/x"
	accepted := 0
	for n in 0 ..= 7 {
		digits: [7]int
		buf: [13]u8
		copy(buf[:], "bytes ")
		for &c in buf[6:] { c = alphabet[0] }
		for {
			got, ok := parse_content_range(string(buf[:6 + n]))
			want, want_ok := plain_content_range(string(buf[6:6 + n]))
			if ok { accepted += 1 }
			if !testing.expectf(t, got == want && ok == want_ok, "%q: %v %v", string(buf[:6 + n]), got, ok) { return }
			if !next_text(alphabet, digits[:n], buf[6:6 + n]) { break }
		}
	}
	testing.expect(t, accepted > 100)
	c, ok := parse_content_range("bytes 0-18446744073709551614/18446744073709551615")
	testing.expect(t, ok && c == Content_Range{0, max(u64) - 1, max(u64)})
	c, ok = parse_content_range("bytes 0-18446744073709551615/18446744073709551616")
	testing.expect(t, !ok && c == Content_Range{})
}

@(test)
ranges_against_a_scan :: proc(t: ^testing.T) {
	top := max(u64)
	values := [?]u64{0, 1, 2, 3, 4, 5, 6, top - 2, top - 1, top}
	for size in values {
		for kind in Range_Kind {
			for x in values {
				for y in values {
					spec := Range_Spec{kind = kind, first = x, last = y, count = x}
					want: Resolved_Range
					want_error := Error.Invalid_Range
					switch kind {
					case .Closed: if y < x { want_error = .Invalid_Input }
					case .Open:
					case .Suffix: if x == 0 { want_error = .Invalid_Input }
					}
					if want_error == .Invalid_Range && size <= 6 {
						for i in u64(0) ..< size {
							inside: bool
							switch kind {
							case .Closed: inside = x <= i && i <= y
							case .Open:   inside = x <= i
							case .Suffix: inside = size - i <= x
							}
							if !inside { continue }
							if want_error != .None { want.first = i }
							want.last = i
							want.length += 1
							want_error = .None
						}
					} else if want_error == .Invalid_Range {
						// Too large to scan: the same rule in u128.
						first, last := u128(x), u128(size) - 1
						if kind == .Closed { last = min(last, u128(y)) }
						if kind == .Suffix { first = u128(size) - min(u128(x), u128(size)) }
						if first <= last {
							want = {u64(first), u64(last), u64(last - first + 1)}
							want_error = .None
						}
					}
					got, e := resolve_range(spec, size)
					if !testing.expectf(t, got == want && e == want_error, "%v of %d: %v %v, scan %v %v", spec, size, got, e, want, want_error) { return }
				}
			}
		}
	}
}

// The formulas the client had before odin/calendar.
@(private = "file")
former_days :: proc(y_in: i64, m, d: int) -> i64 {
	y := y_in
	if m <= 2 { y -= 1 }
	era := (y >= 0 ? y : y - 399) / 400
	yoe := y - era * 400
	doy := (153 * i64((m + 9) % 12) + 2) / 5 + i64(d) - 1
	return era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468
}

@(private = "file")
former_year :: proc(t: i64) -> i64 {
	days := t / 86400
	if t % 86400 < 0 { days -= 1 }
	z := days + 719468
	era := (z >= 0 ? z : z - 146096) / 146097
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	return yoe + era * 400 + (1 if mp >= 10 else 0)
}

@(test)
dates_as_before :: proc(t: ^testing.T) {
	state := rand.create(12345)
	context.random_generator = rand.default_random_generator(&state)
	for i in 0 ..< 10_000 {
		// Small, usual and very large values, half of them negative.
		shift := uint(i % 60)
		v := i64(rand.uint64() >> 1) >> shift
		if i % 2 == 1 { v = -v }
		if !testing.expectf(t, year_of_unix(v) == former_year(v), "year of %d: %d", v, year_of_unix(v)) { return }
		y := v % (1 << 38)
		m, d := 1 + rand.int_max(12), 1 + rand.int_max(31)
		if !testing.expectf(t, days_from_civil(y, m, d) == former_days(y, m, d), "days of %d-%d-%d", y, m, d) { return }
	}
	for unix in ([?]i64{min(i64), min(i64) + 1, -86401, -86400, -86399, -1, 0, 86399, 86400, max(i64)}) {
		testing.expectf(t, year_of_unix(unix) == former_year(unix), "year of %d", unix)
	}
	for c in ([?]struct{ y: i64, m, d, weekday: int }{{1, 1, 1, 1}, {1600, 2, 29, 2}, {1969, 12, 31, 3}, {1970, 1, 1, 4}, {1994, 11, 6, 0}, {9999, 12, 31, 5}}) {
		testing.expect_value(t, weekday_of(days_from_civil(c.y, c.m, c.d)), c.weekday)
	}
	testing.expect(t, is_leap(2000) && !is_leap(1900) && is_leap(2024) && !is_leap(2023) && is_leap(0) && is_leap(-4) && !is_leap(-100))
	lengths := [12]int{31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31}
	for n, i in lengths { testing.expect_value(t, days_in_month(2023, i + 1), n) }
	testing.expect_value(t, days_in_month(2024, 2), 29)
}
