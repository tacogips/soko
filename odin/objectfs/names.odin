package objectfs

// Pure algorithms: no OS calls and no allocation unless an allocator is passed. These are the
// definitions mirrored by proofs/ObjectFs.lean and compared against boundary vectors in tests.

import "base:runtime"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import "../decimal"
import "paging"

MAX_KEY_BYTES :: 1024
MIN_BUCKET_BYTES :: 3
MAX_BUCKET_BYTES :: 63
MAX_SEGMENTS :: 512
MAX_REL_PATH_BYTES :: 4096
STAGE_PREFIX :: ".soko-tmp-"
STAGE_NAME_LEN :: 26 // STAGE_PREFIX plus 16 hex digits
MD5_ETAG_MAX_BYTES :: u64(4 * 1024 * 1024)
MAX_LIST_PAGE :: u32(1000)
TRANSFER_CHUNK :: 64 * 1024
DEFAULT_CONTENT_TYPE :: "application/octet-stream"

// A borrowed, bounded decomposition of a slash separated name.
Segments :: struct {
	items: [MAX_SEGMENTS]string,
	n:     int,
}

Key_Error :: enum {
	None,
	Empty,
	Too_Long,
	Bad_Utf8,
	Bad_Char,
	Bad_Segment,
	Reserved,
}

// XML 1.0 `Char` production.
is_xml_char :: proc(r: rune) -> bool {
	if r == 0x9 || r == 0xA || r == 0xD {
		return true
	}
	if r >= 0x20 && r <= 0xD7FF {
		return true
	}
	if r >= 0xE000 && r <= 0xFFFD {
		return true
	}
	if r >= 0x10000 && r <= 0x10FFFF {
		return true
	}
	return false
}

@(private)
is_lower_alnum :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
}

@(private)
is_digit :: proc(c: u8) -> bool {
	return c >= '0' && c <= '9'
}

// Exactly Rust's `Ipv4Addr::from_str`: four dot separated decimal octets, each 0..=255, one to
// three digits, no leading zeros (`01` is rejected, `0` is accepted).
looks_like_ipv4 :: proc(s: string) -> bool {
	groups := 0
	run := 0
	value := 0
	for i in 0 ..< len(s) {
		c := s[i]
		if is_digit(c) {
			if run == 1 && value == 0 {
				return false // leading zero
			}
			run += 1
			value = value * 10 + int(c - '0')
			if run > 3 || value > 255 {
				return false
			}
		} else if c == '.' {
			if run == 0 {
				return false
			}
			groups += 1
			run = 0
			value = 0
		} else {
			return false
		}
	}
	return run > 0 && groups == 3
}

validate_bucket :: proc(b: string) -> bool {
	n := len(b)
	if n < MIN_BUCKET_BYTES || n > MAX_BUCKET_BYTES {
		return false
	}
	for i in 0 ..< n {
		c := b[i]
		if !(is_lower_alnum(c) || c == '.' || c == '-') {
			return false
		}
	}
	if !is_lower_alnum(b[0]) || !is_lower_alnum(b[n - 1]) {
		return false
	}
	for i in 0 ..< n - 1 {
		pair := b[i:i + 2]
		if pair == ".." || pair == "-." || pair == ".-" {
			return false
		}
	}
	return !looks_like_ipv4(b)
}

// ASCII-only case folding comparison of `name`'s prefix with `prefix`.
has_prefix_ascii_fold :: proc(name: string, prefix: string) -> bool {
	if len(name) < len(prefix) {
		return false
	}
	for i in 0 ..< len(prefix) {
		a := name[i]
		b := prefix[i]
		if a >= 'A' && a <= 'Z' {
			a += 32
		}
		if b >= 'A' && b <= 'Z' {
			b += 32
		}
		if a != b {
			return false
		}
	}
	return true
}

is_reserved_name :: proc(name: string) -> bool {
	return has_prefix_ascii_fold(name, STAGE_PREFIX)
}

// A single managed name component: valid UTF-8 of XML characters, not `.`/`..`, no backslash,
// no staging prefix.
valid_component :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > MAX_KEY_BYTES {
		return false
	}
	if name == "." || name == ".." || is_reserved_name(name) {
		return false
	}
	i := 0
	for i < len(name) {
		r, w := utf8.decode_rune_in_string(name[i:])
		if r == utf8.RUNE_ERROR && w <= 1 {
			return false
		}
		if !is_xml_char(r) || r == '\\' {
			return false
		}
		i += w
	}
	return true
}

// Splits `s` on '/' into `out`. Fails on empty components and on more than MAX_SEGMENTS.
split_slash :: proc(s: string, out: ^Segments) -> bool {
	out.n = 0
	if len(s) == 0 {
		return false
	}
	start := 0
	for i in 0 ..= len(s) {
		if i == len(s) || s[i] == '/' {
			if i == start || out.n >= MAX_SEGMENTS {
				return false
			}
			out.items[out.n] = s[start:i]
			out.n += 1
			start = i + 1
		}
	}
	return true
}

// Validates a managed key and decomposes it into `out`.
validate_key :: proc(key: string, out: ^Segments) -> Key_Error {
	if len(key) == 0 {
		return .Empty
	}
	if len(key) > MAX_KEY_BYTES {
		return .Too_Long
	}
	i := 0
	for i < len(key) {
		r, w := utf8.decode_rune_in_string(key[i:])
		if r == utf8.RUNE_ERROR && w <= 1 {
			return .Bad_Utf8
		}
		if !is_xml_char(r) || r == '\\' {
			return .Bad_Char
		}
		i += w
	}
	if !split_slash(key, out) {
		return .Bad_Segment
	}
	for k in 0 ..< out.n {
		seg := out.items[k]
		if seg == "." || seg == ".." {
			return .Bad_Segment
		}
		if is_reserved_name(seg) {
			return .Reserved
		}
	}
	return .None
}

// A caller supplied relative location below a trusted directory. "." alone means the
// directory itself (zero components) and is reported through `n == 0`.
split_rel :: proc(rel: string, out: ^Segments) -> bool {
	out.n = 0
	if len(rel) == 0 || len(rel) > MAX_REL_PATH_BYTES {
		return false
	}
	if rel == "." {
		return true
	}
	if !split_slash(rel, out) {
		out.n = 0
		return false
	}
	for k in 0 ..< out.n {
		seg := out.items[k]
		if seg == "." || seg == ".." || len(seg) > MAX_KEY_BYTES {
			out.n = 0
			return false
		}
		for j in 0 ..< len(seg) {
			if seg[j] == 0 {
				out.n = 0
				return false
			}
		}
	}
	return true
}

// ---------------------------------------------------------------------------------------
// Ranges
// ---------------------------------------------------------------------------------------

// Inclusive byte range. Both bounds are unsigned and `end` may exceed the object size.
Range :: struct {
	start: u64,
	end:   u64,
}

// Accepts exactly `start <= end && start < size`; the length is
// `min(end, size - 1) - start + 1`. Never computes `end + 1`.
// The arithmetic is the proved one of odin/decimal.
range_select :: proc(size: u64, r: Range) -> (offset: u64, length: u64, ok: bool) {
	s := decimal.resolve(.Closed, r.start, r.end, 0, size)
	if !s.ok { return 0, 0, false }
	return s.first, s.last - s.first + 1, true
}

// ---------------------------------------------------------------------------------------
// Pagination
// ---------------------------------------------------------------------------------------

// `max_keys` nil means the 1000 default; larger requests are capped at 1000; zero is an
// empty terminal page.
effective_limit :: proc(max_keys: Maybe(u32)) -> int {
	v, ok := max_keys.?
	if !ok {
		return int(MAX_LIST_PAGE)
	}
	return int(min(v, MAX_LIST_PAGE))
}

// Nonempty continuation token wins; otherwise a nonempty start-after; otherwise none.
pick_cursor :: proc(token: string, start_after: string) -> string {
	if len(token) > 0 {
		return token
	}
	return start_after
}

// For strictly ascending `keys` returns `[lo, hi)`, the keys strictly greater than a
// nonempty `cursor` limited to `limit`, and whether more eligible keys remain.
page_bounds :: proc(keys: []string, cursor: string, limit: int) -> (lo: int, hi: int, truncated: bool) {
	if limit <= 0 {
		return 0, 0, false
	}
	search := paging.search_begin(u64(len(keys)))
	if len(cursor) > 0 {
		for search.lo < search.hi {
			mid := paging.search_mid(search)
			paging.search_step(&search, strings.compare(keys[mid], cursor) > 0)
		}
	}
	window := paging.window(search.lo, u64(len(keys)), u64(limit))
	return int(window.lo), int(window.hi), window.truncated
}

// Sorts by unsigned byte order and removes duplicates in place, shrinking `keys` to the unique
// prefix. With `free_dups` the dropped duplicates are heap strings owned by `allocator` and are
// released here, so the caller frees exactly the entries that remain.
sort_unique_keys :: proc(keys: ^[dynamic]string, free_dups := false, allocator := context.allocator) {
	arr := keys^
	n := len(arr)
	if n < 2 {
		return
	}
	sort_strings(arr[:])
	w := 1
	for i in 1 ..< n {
		if arr[i] != arr[w - 1] {
			arr[w] = arr[i]
			w += 1
		} else if free_dups {
			delete(arr[i], allocator)
		}
	}
	resize(keys, w)
}

// Unsigned byte order (strings.compare is a bytewise lexicographic comparison).
sort_strings :: proc(keys: []string) {
	slice.sort_by(keys, proc(a, b: string) -> bool {
		return strings.compare(a, b) < 0
	})
}

// ---------------------------------------------------------------------------------------
// Metadata helpers
// ---------------------------------------------------------------------------------------

effective_content_type :: proc(ct: string) -> string {
	t := strings.trim_space(ct)
	if len(t) == 0 {
		return DEFAULT_CONTENT_TYPE
	}
	return t
}

@(private)
ascii_lower_eq :: proc(ext: string, want: string) -> bool {
	if len(ext) != len(want) {
		return false
	}
	for i in 0 ..< len(ext) {
		c := ext[i]
		if c >= 'A' && c <= 'Z' {
			c += 32
		}
		if c != want[i] {
			return false
		}
	}
	return true
}

@(private)
Mime_Row :: struct {
	ext:  string,
	mime: string,
}

@(private)
MIME_TABLE := [?]Mime_Row {
	{"html", "text/html; charset=utf-8"},
	{"htm", "text/html; charset=utf-8"},
	{"css", "text/css; charset=utf-8"},
	{"js", "application/javascript; charset=utf-8"},
	{"mjs", "application/javascript; charset=utf-8"},
	{"json", "application/json"},
	{"xml", "application/xml"},
	{"txt", "text/plain; charset=utf-8"},
	{"log", "text/plain; charset=utf-8"},
	{"md", "text/markdown; charset=utf-8"},
	{"markdown", "text/markdown; charset=utf-8"},
	{"csv", "text/csv; charset=utf-8"},
	{"yaml", "application/yaml"},
	{"yml", "application/yaml"},
	{"toml", "application/toml"},
	{"png", "image/png"},
	{"jpg", "image/jpeg"},
	{"jpeg", "image/jpeg"},
	{"gif", "image/gif"},
	{"webp", "image/webp"},
	{"avif", "image/avif"},
	{"svg", "image/svg+xml"},
	{"ico", "image/x-icon"},
	{"pdf", "application/pdf"},
	{"wasm", "application/wasm"},
	{"parquet", "application/vnd.apache.parquet"},
	{"zip", "application/zip"},
	{"gz", "application/gzip"},
	{"gzip", "application/gzip"},
	{"tar", "application/x-tar"},
	{"mp4", "video/mp4"},
	{"webm", "video/webm"},
	{"mp3", "audio/mpeg"},
	{"wav", "audio/wav"},
	{"ttf", "font/ttf"},
	{"woff", "font/woff"},
	{"woff2", "font/woff2"},
}

// MIME type from the final extension of the final key component, ASCII case-insensitive.
// Returns a static string.
guess_content_type :: proc(key: string) -> string {
	name := key
	if slash := strings.last_index_byte(key, '/'); slash >= 0 {
		name = key[slash + 1:]
	}
	dot := strings.last_index_byte(name, '.')
	if dot < 0 {
		return DEFAULT_CONTENT_TYPE
	}
	ext := name[dot + 1:]
	for row in MIME_TABLE {
		if ascii_lower_eq(ext, row.ext) {
			return row.mime
		}
	}
	return DEFAULT_CONTENT_TYPE
}

// Epoch seconds, zero when unavailable or before the epoch.
last_modified_seconds :: proc(sec: i64) -> i64 {
	if sec < 0 {
		return 0
	}
	return sec
}

// Epoch nanoseconds in 128 bits, zero before the epoch. Cannot overflow.
epoch_nanos :: proc(sec: i64, nsec: i64) -> u128 {
	if sec < 0 {
		return 0
	}
	ns := nsec
	if ns < 0 {
		ns = 0
	}
	return u128(sec) * 1_000_000_000 + u128(ns)
}

// Longest `inode:size:mtime_ns`: 20 + 1 + 20 + 1 + 39 decimal digits.
STAT_SOURCE_MAX :: 81

@(private)
put_u128 :: proc(out: []u8, at: int, v: u128) -> int {
	buf: [40]u8
	i := len(buf)
	x := v
	if x == 0 {
		i -= 1
		buf[i] = '0'
	}
	for x > 0 {
		i -= 1
		buf[i] = u8('0') + u8(x % 10)
		x /= 10
	}
	return at + copy(out[at:], buf[i:])
}

// Formats the text hashed for large-object ETags, decimal `inode:size:mtime_ns`, into `out`
// (at least STAT_SOURCE_MAX bytes) without allocating. Returns the length written.
stat_etag_source_into :: proc(out: []u8, ino: u64, size: u64, mtime_sec: i64, mtime_nsec: i64) -> int {
	n := put_u128(out, 0, u128(ino))
	out[n] = ':'
	n = put_u128(out, n + 1, u128(size))
	out[n] = ':'
	return put_u128(out, n + 1, epoch_nanos(mtime_sec, mtime_nsec))
}

// The same text in memory owned by the caller.
stat_etag_source :: proc(ino: u64, size: u64, mtime_sec: i64, mtime_nsec: i64, allocator: runtime.Allocator) -> string {
	buf: [STAT_SOURCE_MAX]u8
	n := stat_etag_source_into(buf[:], ino, size, mtime_sec, mtime_nsec)
	s, _ := strings.clone(string(buf[:n]), allocator)
	return s
}
