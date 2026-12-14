package sigv4

// Representable instants: 0000-01-01T00:00:00Z through 9999-12-31T23:59:59Z,
// the four-digit years the Rust formatter emits.
MIN_UNIX_SECONDS :: i64(-62_167_219_200)
MAX_UNIX_SECONDS :: i64(253_402_300_799)

// civil_from_days converts days since 1970-01-01 to a proleptic Gregorian date.
civil_from_days :: proc(days: i64) -> (year: i64, month: i64, day: i64) {
	z := days + 719_468
	era := z / 146_097
	if z < 0 {
		era = (z - 146_096) / 146_097
	}
	doe := z - era * 146_097
	yoe := (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
	year = yoe + era * 400
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	day = doy - (153 * mp + 2) / 5 + 1
	if mp < 10 {
		month = mp + 3
	} else {
		month = mp - 9
	}
	if month <= 2 {
		year += 1
	}
	return
}

put_digits :: proc(dst: []byte, v: i64, width: int) {
	x := v
	for i := width - 1; i >= 0; i -= 1 {
		dst[i] = byte('0' + x % 10)
		x /= 10
	}
}

// format_timestamp converts injected Unix seconds to UTC YYYYMMDDThhmmssZ.
format_timestamp :: proc(unix_seconds: i64) -> (out: [16]byte, err: Error) {
	if unix_seconds < MIN_UNIX_SECONDS || unix_seconds > MAX_UNIX_SECONDS {
		return out, .Invalid_Time
	}
	days := unix_seconds / 86_400
	rem := unix_seconds % 86_400
	if rem < 0 {
		rem += 86_400
		days -= 1
	}
	y, m, d := civil_from_days(days)
	put_digits(out[0:4], y, 4)
	put_digits(out[4:6], m, 2)
	put_digits(out[6:8], d, 2)
	out[8] = 'T'
	put_digits(out[9:11], rem / 3600, 2)
	put_digits(out[11:13], (rem % 3600) / 60, 2)
	put_digits(out[13:15], rem % 60, 2)
	out[15] = 'Z'
	return out, .None
}

// u64_decimal writes v in decimal into buf and returns a string aliasing buf.
u64_decimal :: proc(v: u64, buf: ^[20]byte) -> string {
	i := len(buf)
	x := v
	if x == 0 {
		i -= 1
		buf[i] = '0'
	}
	for x > 0 {
		i -= 1
		buf[i] = byte('0' + x % 10)
		x /= 10
	}
	return string(buf[i:])
}
