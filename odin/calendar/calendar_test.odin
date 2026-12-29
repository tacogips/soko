#+test
package calendar

import "core:testing"

@(test)
known_days :: proc(t: ^testing.T) {
	Case :: struct {
		date:         Date,
		day, weekday: i64,
	}
	for c in ([?]Case {
		{{0, 1, 1}, -719528, 6},
		{{1, 1, 1}, -719162, 1},
		{{1600, 2, 29}, -135081, 2},
		{{1900, 3, 1}, -25508, 4},
		{{1969, 12, 31}, -1, 3},
		{{1970, 1, 1}, 0, 4},
		{{1994, 11, 6}, 9075, 0},
		{{2000, 2, 29}, 11016, 2},
		{{2100, 3, 1}, 47541, 1},
		{{9999, 12, 31}, 2932896, 5},
	}) {
		testing.expectf(t, days_from_date(c.date) == c.day, "%v: day %d", c.date, days_from_date(c.date))
		testing.expectf(t, date_from_days(c.day) == c.date, "day %d: %v", c.day, date_from_days(c.day))
		testing.expectf(t, weekday(c.day) == c.weekday, "%v: weekday %d", c.date, weekday(c.day))
	}
}

// Counts days with month lengths and the leap rule only, and compares each day.
walk :: proc(t: ^testing.T, first, last, start, first_weekday: i64) -> (end: i64) {
	lengths := [12]i64{31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31}
	day, wd := start, first_weekday
	for y in first ..= last {
		leap := y % 400 == 0 if y % 100 == 0 else y % 4 == 0
		if !testing.expectf(t, is_leap(y) == leap, "leap year %d", y) { return day }
		for m in i64(1) ..= 12 {
			n := lengths[m - 1]
			if m == 2 && leap { n = 29 }
			if !testing.expectf(t, days_in_month(y, m) == n, "%d-%d has %d days", y, m, days_in_month(y, m)) { return day }
			for d in i64(1) ..= n {
				want := Date{y, m, d}
				ok := days_from_date(want) == day && date_from_days(day) == want && weekday(day) == wd
				if !testing.expectf(t, ok, "%v is day %d: got %d, %v, %d", want, day, days_from_date(want), date_from_days(day), weekday(day)) { return day }
				day += 1
				wd = (wd + 1) % 7
			}
		}
	}
	return day
}

@(test)
every_day_of_the_eras_around_zero_and_today :: proc(t: ^testing.T) {
	// 1 January -401 is 402 years before 1 January 1. 97 leap years in 400, and year 0 is one.
	start := i64(-719162) - 402 * 365 - 98
	testing.expect_value(t, walk(t, -401, 401, start, 5), days_from_date({402, 1, 1}))
	testing.expect_value(t, walk(t, 1599, 2401, days_from_date({1599, 1, 1}), 5), days_from_date({2402, 1, 1}))
}
