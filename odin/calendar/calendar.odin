// Package calendar converts between days since 1970-01-01 and dates of the proleptic
// Gregorian calendar. It has no strings and no clock. Years count from 1 March inside, so that
// a leap day is the last day of a year; an era is 400 years, 146097 days.
package calendar

Date :: struct {
	year:  i64,
	month: i64, // 1 to 12
	day:   i64, // from 1
}

is_leap :: proc(y: i64) -> bool {
	return (y % 4 == 0 && y % 100 != 0) || y % 400 == 0
}

// days_in_month expects a month from 1 to 12.
days_in_month :: proc(y: i64, m: i64) -> i64 {
	if m == 2 {
		if is_leap(y) { return 29 }
		return 28
	}
	if m == 4 || m == 6 || m == 9 || m == 11 { return 30 }
	return 31
}

// era_of_year and era_of_day round down, also below zero.
era_of_year :: proc(y: i64) -> i64 {
	if y < 0 { return (y - 399) / 400 }
	return y / 400
}

era_of_day :: proc(z: i64) -> i64 {
	if z < 0 { return (z - 146096) / 146097 }
	return z / 146097
}

// year_start is the first day of year y of an era, month_start that of month m after March.
year_start :: proc(y: i64) -> i64 { return y * 365 + y / 4 - y / 100 }
month_start :: proc(m: i64) -> i64 { return (153 * m + 2) / 5 }

// year_of and month_of find them again.
year_of :: proc(n: i64) -> i64 { return (n - n / 1460 + n / 36524 - n / 146096) / 365 }
month_of :: proc(k: i64) -> i64 { return (5 * k + 2) / 153 }

// days_from_date expects a date that exists.
days_from_date :: proc(d: Date) -> i64 {
	y := d.year
	if d.month <= 2 { y -= 1 }
	era := era_of_year(y)
	in_era := year_start(y - era * 400) + month_start((d.month + 9) % 12) + (d.day - 1)
	return era * 146097 + in_era - 719468
}

date_from_days :: proc(days: i64) -> Date {
	era := era_of_day(days + 719468)
	return date_in_era(era, days + 719468 - era * 146097)
}

// date_in_era is the date of day n of an era, date_in_year that of day k of its year y.
date_in_era :: proc(era: i64, n: i64) -> Date {
	y := year_of(n)
	return date_in_year(era * 400 + y, n - year_start(y))
}

date_in_year :: proc(y: i64, k: i64) -> Date {
	m := month_of(k)
	day := k - month_start(m) + 1
	if m < 10 { return Date{y, m + 3, day} }
	return Date{y + 1, m - 9, day}
}

// weekday returns 0 for Sunday.
weekday :: proc(days: i64) -> i64 {
	w := (days + 4) % 7
	if w < 0 { return w + 7 }
	return w
}
