package s3

import "core:mem"
import "core:strings"

// Header_Pair is one ordered response field. Callers adapt the HTTP package's
// fields to this shape. Values are borrowed.
Header_Pair :: struct {
	name:  string,
	value: string,
}

// ---------------------------------------------------------------- numbers

// parse_u64_dec accepts nonempty ASCII digits only and rejects overflow.
// The guard `acc <= (MAX - d) / 10` is the one proved in proofs/Verified.lean.
parse_u64_dec :: proc "contextless" (s: string) -> (v: u64, ok: bool) {
	if len(s) == 0 { return 0, false }
	for c in transmute([]u8)s {
		if c < '0' || c > '9' { return 0, false }
		d := u64(c - '0')
		if v > (max(u64) - d) / 10 { return 0, false }
		v = v * 10 + d
	}
	return v, true
}

// trim_ows removes outer SP and HTAB.
trim_ows :: proc "contextless" (s: string) -> string {
	a, b := 0, len(s)
	for a < b && (s[a] == ' ' || s[a] == '\t') { a += 1 }
	for b > a && (s[b - 1] == ' ' || s[b - 1] == '\t') { b -= 1 }
	return s[a:b]
}

// ---------------------------------------------------------------- headers

header_count :: proc(h: []Header_Pair, name: string) -> int {
	n := 0
	for f in h { if strings.equal_fold(f.name, name) { n += 1 } }
	return n
}

header_first :: proc(h: []Header_Pair, name: string) -> (v: string, ok: bool) {
	for f in h { if strings.equal_fold(f.name, name) { return f.value, true } }
	return "", false
}

// ---------------------------------------------------------------- ETag

ETag :: struct {
	weak: bool,
	tag:  string, // opaque tag without quotes, borrowed
}

// parse_etag accepts `"tag"` with optional exact `W/`. The tag excludes
// embedded quotes, bytes below 0x21 and DEL.
parse_etag :: proc "contextless" (value: string) -> (e: ETag, ok: bool) {
	rest := value
	if len(rest) >= 2 && rest[0] == 'W' && rest[1] == '/' {
		e.weak = true
		rest = rest[2:]
	}
	if len(rest) < 2 || rest[0] != '"' || rest[len(rest) - 1] != '"' { return {}, false }
	tag := rest[1:len(rest) - 1]
	for c in transmute([]u8)tag {
		if c == '"' || c < 0x21 || c == 0x7f { return {}, false }
	}
	e.tag = tag
	return e, true
}

// strong_eq is the strong comparison used for pinned chunks.
strong_eq :: proc "contextless" (a, b: ETag) -> bool {
	return !a.weak && !b.weak && a.tag == b.tag
}

// ---------------------------------------------------------------- dates

@(private = "file")
MONTHS := [12]string{"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}
@(private = "file")
SHORT_DAYS := [7]string{"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"}
@(private = "file")
LONG_DAYS := [7]string{"Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"}

is_leap :: proc "contextless" (y: i64) -> bool {
	return (y % 4 == 0 && y % 100 != 0) || y % 400 == 0
}

days_in_month :: proc "contextless" (y: i64, m: int) -> int {
	switch m {
	case 2:                  return is_leap(y) ? 29 : 28
	case 4, 6, 9, 11:        return 30
	}
	return 31
}

// days_from_civil returns days since 1970-01-01 (proleptic Gregorian).
days_from_civil :: proc "contextless" (y_in: i64, m: int, d: int) -> i64 {
	y := y_in
	if m <= 2 { y -= 1 }
	era := (y >= 0 ? y : y - 399) / 400
	yoe := y - era * 400
	mp := i64((m + 9) % 12)
	doy := (153 * mp + 2) / 5 + i64(d) - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	return era * 146097 + doe - 719468
}

// weekday_of returns 0 = Sunday.
weekday_of :: proc "contextless" (days: i64) -> int {
	w := (days + 4) % 7
	if w < 0 { w += 7 }
	return int(w)
}

@(private = "file")
digits_n :: proc "contextless" (s: string, n: int) -> (v: int, ok: bool) {
	if len(s) != n { return 0, false }
	for c in transmute([]u8)s {
		if c < '0' || c > '9' { return 0, false }
		v = v * 10 + int(c - '0')
	}
	return v, true
}

@(private = "file")
month_index :: proc(s: string) -> int {
	for m, i in MONTHS { if m == s { return i + 1 } }
	return 0
}

@(private = "file")
weekday_index :: proc(s: string, long: bool) -> int {
	if long {
		for d, i in LONG_DAYS { if d == s { return i } }
	} else {
		for d, i in SHORT_DAYS { if d == s { return i } }
	}
	return -1
}

// clock_secs parses `hh:mm:ss`.
@(private = "file")
clock_secs :: proc "contextless" (s: string) -> (v: i64, ok: bool) {
	if len(s) != 8 || s[2] != ':' || s[5] != ':' { return 0, false }
	h, ok1 := digits_n(s[0:2], 2)
	m, ok2 := digits_n(s[3:5], 2)
	sec, ok3 := digits_n(s[6:8], 2)
	if !ok1 || !ok2 || !ok3 || h > 23 || m > 59 || sec > 59 { return 0, false }
	return i64(h * 3600 + m * 60 + sec), true
}

// civil_to_unix validates the calendar date and the weekday (-1 skips it).
@(private = "file")
civil_to_unix :: proc(y: i64, mon, d, weekday: int, secs: i64) -> (t: i64, ok: bool) {
	if mon < 1 || mon > 12 || d < 1 || d > days_in_month(y, mon) { return 0, false }
	days := days_from_civil(y, mon, d)
	if weekday >= 0 && weekday_of(days) != weekday { return 0, false }
	return days * 86400 + secs, true
}

// parse_imf parses `Sun, 06 Nov 1994 08:49:37 GMT`.
parse_imf :: proc(v: string) -> (t: i64, ok: bool) {
	if len(v) != 29 || v[3] != ',' || v[4] != ' ' || v[7] != ' ' || v[11] != ' ' || v[16] != ' ' || v[25] != ' ' || v[26:] != "GMT" {
		return 0, false
	}
	wd := weekday_index(v[0:3], false)
	d, okd := digits_n(v[5:7], 2)
	mon := month_index(v[8:11])
	y, oky := digits_n(v[12:16], 4)
	secs, oks := clock_secs(v[17:25])
	if wd < 0 || !okd || mon == 0 || !oky || !oks { return 0, false }
	return civil_to_unix(i64(y), mon, d, wd, secs)
}

// parse_rfc850 parses `Sunday, 06-Nov-94 08:49:37 GMT`. Two-digit years use
// the Rust rule: current century, minus 100 when more than 50 years ahead.
parse_rfc850 :: proc(v: string, current_year: i64) -> (t: i64, ok: bool) {
	comma := strings.index_byte(v, ',')
	if comma < 0 || comma + 1 >= len(v) || v[comma + 1] != ' ' { return 0, false }
	wd := weekday_index(v[:comma], true)
	rest := v[comma + 2:]
	// dd-Mon-yy hh:mm:ss GMT
	if wd < 0 || len(rest) != 22 || rest[2] != '-' || rest[6] != '-' || rest[9] != ' ' || rest[18] != ' ' || rest[19:] != "GMT" {
		return 0, false
	}
	d, okd := digits_n(rest[0:2], 2)
	mon := month_index(rest[3:6])
	yy, oky := digits_n(rest[7:9], 2)
	secs, oks := clock_secs(rest[10:18])
	if !okd || mon == 0 || !oky || !oks { return 0, false }
	full := (current_year / 100) * 100 + i64(yy)
	if full > current_year + 50 { full -= 100 }
	return civil_to_unix(full, mon, d, wd, secs)
}

// parse_asctime parses `Sun Nov  6 08:49:37 1994` with space-padded day.
parse_asctime :: proc(v: string) -> (t: i64, ok: bool) {
	if len(v) != 24 || v[3] != ' ' || v[7] != ' ' || v[10] != ' ' || v[19] != ' ' { return 0, false }
	wd := weekday_index(v[0:3], false)
	mon := month_index(v[4:7])
	ds := v[8:10]
	d: int
	okd: bool
	if ds[0] == ' ' {
		d, okd = digits_n(ds[1:2], 1)
	} else if ds[0] == '0' {
		okd = false // canonical form pads with a space, never a zero
	} else {
		d, okd = digits_n(ds, 2)
	}
	secs, oks := clock_secs(v[11:19])
	y, oky := digits_n(v[20:24], 4)
	if wd < 0 || mon == 0 || !okd || !oks || !oky { return 0, false }
	return civil_to_unix(i64(y), mon, d, wd, secs)
}

// parse_http_date accepts the three HTTP date formats. `current_year` is the
// clock-derived year used only for RFC 850.
parse_http_date :: proc(v: string, current_year: i64) -> (t: i64, ok: bool) {
	if t, ok = parse_imf(v); ok { return }
	if t, ok = parse_rfc850(v, current_year); ok { return }
	return parse_asctime(v)
}

// year_of_unix returns the UTC calendar year of a Unix time.
year_of_unix :: proc "contextless" (t: i64) -> i64 {
	days := t / 86400
	if t % 86400 < 0 { days -= 1 }
	z := days + 719468
	era := (z >= 0 ? z : z - 146096) / 146097
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	y := yoe + era * 400
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	m := mp < 10 ? mp + 3 : mp - 9
	return m <= 2 ? y + 1 : y
}

// ---------------------------------------------------------------- metadata

// parse_object_meta interprets HEAD or GET headers (invariant: strict read
// parsing). Duplicate Content-Length, ETag or Last-Modified and malformed
// present values are Invalid_Response. Strings are copied to `allocator`.
parse_object_meta :: proc(
	status: int,
	h: []Header_Pair,
	current_year: i64,
	allocator: mem.Allocator,
) -> (m: Object_Meta, err: Error) {
	if status != 200 && status != 206 { return {}, .Invalid_Response }
	for name in ([?]string{"content-length", "etag", "last-modified"}) {
		if header_count(h, name) > 1 { return {}, .Invalid_Response }
	}
	m.status = status
	if v, ok := header_first(h, "content-length"); ok {
		n, nok := parse_u64_dec(trim_ows(v))
		if !nok { return {}, .Invalid_Response }
		m.has_length = true
		m.length = n
	}
	etag_tag: string
	if v, ok := header_first(h, "etag"); ok {
		e, eok := parse_etag(trim_ows(v))
		if !eok { return {}, .Invalid_Response }
		m.has_etag = true
		m.etag_weak = e.weak
		etag_tag = e.tag
	}
	if v, ok := header_first(h, "last-modified"); ok {
		t, tok := parse_http_date(trim_ows(v), current_year)
		if !tok { return {}, .Invalid_Response }
		m.has_modified = true
		m.modified_unix = t
	}
	ctype: string
	if v, ok := header_first(h, "content-type"); ok {
		m.has_type = true
		ctype = v
	}
	cerr: Error
	if m.has_type {
		m.content_type, cerr = clone_bytes(transmute([]u8)ctype, allocator)
		if cerr != .None { return {}, cerr }
	}
	m.etag, cerr = clone_bytes(transmute([]u8)etag_tag, allocator)
	if cerr != .None {
		object_meta_destroy(&m, allocator)
		return {}, cerr
	}
	return m, .None
}

// put_etag is the tolerant PUT rule: the first ETag if parseable, else absent.
// The returned tag borrows from h.
put_etag :: proc(h: []Header_Pair) -> (e: ETag, ok: bool) {
	v, found := header_first(h, "etag")
	if !found { return {}, false }
	return parse_etag(trim_ows(v))
}

// bukko_content_type trims the type and defaults blanks (Bukko adapter rule).
bukko_content_type :: proc(m: Object_Meta) -> string {
	t := trim_ows(m.content_type)
	if len(t) == 0 { return DEFAULT_OCTET_STREAM }
	return t
}
