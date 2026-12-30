#+test
package objectfs

// Boundary vectors for the pure algorithms. These mirror the definitions in
// proofs/ObjectFs.lean; Lean proves the arithmetic, these tests pin the Odin code to it.

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

@(test)
test_bucket_validation :: proc(t: ^testing.T) {
	for good in ([]string{"abc", "a1b", "bukko-library", "my.bucket", "a-b.c", "9ab"}) {
		testing.expectf(t, validate_bucket(good), "expected valid bucket %q", good)
	}
	max63 := strings.repeat("a", 63, context.temp_allocator)
	over64 := strings.repeat("a", 64, context.temp_allocator)
	testing.expect(t, validate_bucket(max63))
	testing.expect(t, !validate_bucket(over64))
	for bad in ([]string{"", "ab", "Abc", "abc-", "-abc", ".abc", "abc.", "a..b", "a-.b", "a.-b", "192.168.0.1", "1.2.3.4", "a_b", "ab c", "abc/def"}) {
		testing.expectf(t, !validate_bucket(bad), "expected invalid bucket %q", bad)
	}
	// Four digit groups only make an IPv4 literal; other digit/dot names stay valid.
	testing.expect(t, validate_bucket("1.2.3.a"))
	testing.expect(t, validate_bucket("1.2.3"))
}

@(test)
test_key_validation :: proc(t: ^testing.T) {
	segs: Segments
	testing.expect_value(t, validate_key("documents/aa/source.pdf", &segs), Key_Error.None)
	testing.expect_value(t, segs.n, 3)
	testing.expect_value(t, segs.items[0], "documents")
	testing.expect_value(t, segs.items[2], "source.pdf")
	testing.expect_value(t, validate_key("a", &segs), Key_Error.None)
	testing.expect_value(t, segs.n, 1)

	testing.expect_value(t, validate_key("", &segs), Key_Error.Empty)
	for bad in ([]string{"/a", "a/", "a//b", "/", "//", "a/./b", "a/../b", ".", ".."}) {
		testing.expectf(t, validate_key(bad, &segs) == .Bad_Segment, "expected Bad_Segment for %q", bad)
	}
	testing.expect_value(t, validate_key("a\\b", &segs), Key_Error.Bad_Char)
	testing.expect_value(t, validate_key("a\x00b", &segs), Key_Error.Bad_Char)
	testing.expect_value(t, validate_key("a\x01b", &segs), Key_Error.Bad_Char)
	testing.expect_value(t, validate_key("a\x0bb", &segs), Key_Error.Bad_Char)
	testing.expect_value(t, validate_key("tab\there", &segs), Key_Error.None)
	testing.expect_value(t, validate_key("a\xffb", &segs), Key_Error.Bad_Utf8)
	testing.expect_value(t, validate_key("\xed\xa0\x80", &segs), Key_Error.Bad_Utf8) // surrogate
	testing.expect_value(t, validate_key("a\xef\xbf\xbeb", &segs), Key_Error.Bad_Char) // U+FFFE
	testing.expect_value(t, validate_key("café/\U0001F600", &segs), Key_Error.None)

	// Reserved staging names, including ASCII case aliases, at any depth.
	testing.expect_value(t, validate_key(".soko-tmp-abc", &segs), Key_Error.Reserved)
	testing.expect_value(t, validate_key("x/.SOKO-TMP-1", &segs), Key_Error.Reserved)
	testing.expect_value(t, validate_key(".soko-tmp-x/leaf", &segs), Key_Error.Reserved)
	testing.expect_value(t, validate_key(".soko-tmp", &segs), Key_Error.None)

	// Length limits count bytes, not characters.
	k1024 := strings.repeat("a", 1024, context.temp_allocator)
	k1025 := strings.repeat("a", 1025, context.temp_allocator)
	testing.expect_value(t, validate_key(k1024, &segs), Key_Error.None)
	testing.expect_value(t, validate_key(k1025, &segs), Key_Error.Too_Long)
	m512 := strings.repeat("é", 512, context.temp_allocator) // 1024 bytes
	m513 := strings.repeat("é", 513, context.temp_allocator) // 1026 bytes
	testing.expect_value(t, validate_key(m512, &segs), Key_Error.None)
	testing.expect_value(t, validate_key(m513, &segs), Key_Error.Too_Long)
}

@(test)
test_segment_round_trip :: proc(t: ^testing.T) {
	segs: Segments
	key := "a/bb/ccc/d.e"
	testing.expect_value(t, validate_key(key, &segs), Key_Error.None)
	joined := strings.join(segs.items[:segs.n], "/", context.temp_allocator)
	testing.expect_value(t, joined, key)

	rel: Segments
	testing.expect(t, split_rel("x/y/z", &rel))
	testing.expect_value(t, rel.n, 3)
	testing.expect(t, split_rel(".", &rel))
	testing.expect_value(t, rel.n, 0)
	for bad in ([]string{"", "/abs", "a//b", "a/../b", "a/./b", "a/", "a\x00b"}) {
		testing.expectf(t, !split_rel(bad, &rel), "expected invalid relative path %q", bad)
	}
}

@(test)
test_range_select :: proc(t: ^testing.T) {
	check :: proc(t: ^testing.T, size, start, end: u64, want_ok: bool, want_off, want_len: u64, loc := #caller_location) {
		off, length, ok := range_select(size, Range{start, end})
		testing.expectf(t, ok == want_ok, "size=%d [%d,%d] ok=%v want %v", size, start, end, ok, want_ok, loc = loc)
		if ok && want_ok {
			testing.expectf(t, off == want_off && length == want_len, "size=%d [%d,%d] got (%d,%d) want (%d,%d)", size, start, end, off, length, want_off, want_len, loc = loc)
		}
	}
	M :: max(u64)
	check(t, 10, 0, 0, true, 0, 1)
	check(t, 10, 9, 9, true, 9, 1)
	check(t, 10, 3, 100, true, 3, 7)
	check(t, 10, 0, M, true, 0, 10)
	check(t, 10, 10, 10, false, 0, 0) // start at EOF
	check(t, 10, 10, M, false, 0, 0)
	check(t, 10, 5, 4, false, 0, 0) // reversed
	check(t, 0, 0, 0, false, 0, 0) // empty object
	check(t, 1, 0, M, true, 0, 1)
	check(t, M, 0, M, true, 0, M) // no overflow through u64 max
	check(t, M, M - 1, M, true, M - 1, 1)
	check(t, M, M, M, false, 0, 0)
}

@(test)
test_pagination_bounds :: proc(t: ^testing.T) {
	keys := []string{"a", "b", "c", "d", "e"}
	lo, hi, tr := page_bounds(keys, "", 2)
	testing.expect(t, lo == 0 && hi == 2 && tr)
	lo, hi, tr = page_bounds(keys, "b", 2)
	testing.expect(t, lo == 2 && hi == 4 && tr)
	lo, hi, tr = page_bounds(keys, "d", 2)
	testing.expect(t, lo == 4 && hi == 5 && !tr)
	lo, hi, tr = page_bounds(keys, "e", 2)
	testing.expect(t, lo == 5 && hi == 5 && !tr)
	lo, hi, tr = page_bounds(keys, "bb", 10)
	testing.expect(t, lo == 2 && hi == 5 && !tr)
	lo, hi, tr = page_bounds(keys, "", 5) // exact final page
	testing.expect(t, lo == 0 && hi == 5 && !tr)
	lo, hi, tr = page_bounds(keys, "", 0)
	testing.expect(t, lo == 0 && hi == 0 && !tr)
	lo, hi, tr = page_bounds(keys, "zzz", 3)
	testing.expect(t, lo == 5 && hi == 5 && !tr)

	testing.expect_value(t, effective_limit(nil), 1000)
	testing.expect_value(t, effective_limit(u32(5000)), 1000)
	testing.expect_value(t, effective_limit(u32(1001)), 1000)
	testing.expect_value(t, effective_limit(u32(1000)), 1000)
	testing.expect_value(t, effective_limit(u32(7)), 7)
	testing.expect_value(t, effective_limit(u32(0)), 0)
	testing.expect_value(t, effective_limit(max(u32)), 1000)

	testing.expect_value(t, pick_cursor("tok", "sa"), "tok")
	testing.expect_value(t, pick_cursor("", "sa"), "sa")
	testing.expect_value(t, pick_cursor("", ""), "")
}

@(test)
test_pagination_drains_losslessly :: proc(t: ^testing.T) {
	keys := make([dynamic]string, context.temp_allocator)
	for i in 0 ..< 2500 {
		append(&keys, fmt.tprintf("k%05d", i))
	}
	for limit in ([]int{1, 7, 1000, 2499, 2500, 2501}) {
		cursor := ""
		seen := 0
		pages := 0
		for {
			lo, hi, truncated := page_bounds(keys[:], cursor, limit)
			testing.expectf(t, lo == seen, "limit %d: page starts at %d, expected %d", limit, lo, seen)
			seen += hi - lo
			pages += 1
			if !truncated {
				break
			}
			testing.expect(t, hi > lo) // strict progress
			cursor = keys[hi - 1]
		}
		testing.expectf(t, seen == len(keys), "limit %d drained %d keys", limit, seen)
	}
}

@(test)
test_sort_unique_keys :: proc(t: ^testing.T) {
	keys := make([dynamic]string, context.temp_allocator)
	for k in ([]string{"b", "a", "b", "c", "a", "z", "é", "a/b", "a-b"}) {
		append(&keys, k)
	}
	sort_unique_keys(&keys)
	want := []string{"a", "a-b", "a/b", "b", "c", "z", "é"} // unsigned byte order
	testing.expect_value(t, len(keys), len(want))
	for k, i in want {
		if i < len(keys) {
			testing.expect_value(t, keys[i], k)
		}
	}
}

@(test)
test_content_type_table :: proc(t: ^testing.T) {
	testing.expect_value(t, guess_content_type("x/doc.PDF"), "application/pdf")
	testing.expect_value(t, guess_content_type("a.JSON"), "application/json")
	testing.expect_value(t, guess_content_type("a/b/pic.JpEg"), "image/jpeg")
	testing.expect_value(t, guess_content_type("archive.tar.gz"), "application/gzip")
	testing.expect_value(t, guess_content_type("noext"), DEFAULT_CONTENT_TYPE)
	testing.expect_value(t, guess_content_type("x.unknown"), DEFAULT_CONTENT_TYPE)
	testing.expect_value(t, guess_content_type("dir.pdf/file"), DEFAULT_CONTENT_TYPE) // final component only
	testing.expect_value(t, guess_content_type("a.md"), "text/markdown; charset=utf-8")
	testing.expect_value(t, guess_content_type("font.woff2"), "font/woff2")

	testing.expect_value(t, effective_content_type("  "), DEFAULT_CONTENT_TYPE)
	testing.expect_value(t, effective_content_type(""), DEFAULT_CONTENT_TYPE)
	testing.expect_value(t, effective_content_type("  text/plain \n"), "text/plain")
	testing.expect_value(t, effective_content_type("Application/JSON"), "Application/JSON")
}

@(test)
test_digest_vectors :: proc(t: ^testing.T) {
	a := context.temp_allocator
	// RFC 1321 and FIPS 180 vectors.
	testing.expect_value(t, md5_hex(nil, a), "d41d8cd98f00b204e9800998ecf8427e")
	testing.expect_value(t, md5_hex(bs("abc"), a), "900150983cd24fb0d6963f7d28e17f72")
	testing.expect_value(t, md5_hex(bs("message digest"), a), "f96b697d7cb7938d525a2f31aaf161d0")
	testing.expect_value(t, md5_hex(bs("The quick brown fox jumps over the lazy dog"), a), "9e107d9d372bb6826bd81d3542a419d6")
	eighty := "12345678901234567890123456789012345678901234567890123456789012345678901234567890"
	testing.expect_value(t, md5_hex(bs(eighty), a), "57edf4a22be3c955ac49da2e2107b67a")
	testing.expect_value(t, md5_hex(bs("hello"), a), "5d41402abc4b2a76b9719d911017c592")

	testing.expect_value(t, sha256_hex(nil, a), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
	testing.expect_value(t, sha256_hex(bs("abc"), a), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
	testing.expect_value(t, sha256_hex(bs("hello"), a), "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
}

// Borrowed byte view of a string.
bs :: proc(s: string) -> []u8 {
	return transmute([]u8)s
}

@(test)
test_streaming_digests_match_one_shot :: proc(t: ^testing.T) {
	a := context.temp_allocator
	data := make([]u8, 200_000, a)
	for i in 0 ..< len(data) {
		data[i] = u8(i % 251)
	}
	want_md5 := md5_hex(data, a)
	want_sha := sha256_hex(data, a)
	for step in ([]int{1, 55, 56, 63, 64, 65, 1000, 65536, 200_000}) {
		d: Digests
		digests_init(&d)
		off := 0
		for off < len(data) {
			end := min(off + step, len(data))
			testing.expect(t, digests_update(&d, data[off:end]))
			off = end
		}
		testing.expect_value(t, d.size, u64(len(data)))
		sums := digests_final(&d)
		testing.expectf(t, hex_lower(sums.md5[:], a) == want_md5, "md5 mismatch at step %d", step)
		testing.expectf(t, hex_lower(sums.sha[:], a) == want_sha, "sha256 mismatch at step %d", step)
	}
	// The byte counter fails instead of wrapping.
	d: Digests
	digests_init(&d)
	d.size = max(u64) - 2
	testing.expect(t, digests_update(&d, []u8{1, 2}))
	testing.expect(t, !digests_update(&d, []u8{1}))
}

@(test)
test_stat_etag_source_and_epoch_math :: proc(t: ^testing.T) {
	a := context.temp_allocator
	testing.expect_value(t, stat_etag_source(12, 34, 1700000000, 123456789, a), "12:34:1700000000123456789")
	testing.expect_value(t, stat_etag_source(0, 0, 0, 0, a), "0:0:0")
	testing.expect_value(t, stat_etag_source(max(u64), max(u64), -1, 5, a), "18446744073709551615:18446744073709551615:0") // before epoch => 0
	testing.expect_value(t, last_modified_seconds(-5), i64(0))
	testing.expect_value(t, last_modified_seconds(42), i64(42))
	// Wide arithmetic: the largest representable second still yields an exact decimal.
	s := stat_etag_source(1, 2, max(i64), 999_999_999, a)
	testing.expect_value(t, s, "1:2:9223372036854775807999999999")
	// The longest possible text fits the fixed buffer used by stat_etag.
	buf: [STAT_SOURCE_MAX]u8
	n := stat_etag_source_into(buf[:], max(u64), max(u64), max(i64), 999_999_999)
	testing.expect(t, n <= STAT_SOURCE_MAX)
}

// Rust `Ipv4Addr::from_str` parity: only four decimal octets 0..=255 without leading zeros are
// IPv4 literals and therefore rejected as bucket names; every other digit/dot name is valid.
@(test)
test_bucket_ipv4_matches_rust_parse :: proc(t: ^testing.T) {
	literals := []string{"0.0.0.0", "1.2.3.4", "10.0.0.1", "192.168.0.1", "255.255.255.255", "100.200.250.9"}
	for s in literals {
		testing.expectf(t, looks_like_ipv4(s), "%q is an IPv4 literal", s)
		testing.expectf(t, !validate_bucket(s), "%q must be rejected as a bucket", s)
	}
	not_literals := []string{
		"999.999.999.999", "256.0.0.1", "1.2.3.256", "01.2.3.4", "1.02.3.4", "1.2.3.04", "00.0.0.0",
		"1.2.3", "1.2.3.4.5", "1..2.3", "1.2.3.", ".1.2.3", "1.2.3.a", "1234.1.1.1", "1.2.3.0000",
	}
	for s in not_literals {
		testing.expectf(t, !looks_like_ipv4(s), "%q is not an IPv4 literal", s)
	}
	// Valid bucket names under the Rust rules (not IPv4 literals).
	for s in ([]string{"999.999.999.999", "256.0.0.1", "01.2.3.4", "1.2.3.256"}) {
		testing.expectf(t, validate_bucket(s), "%q is a valid bucket name in Rust", s)
	}
}

// Duplicates dropped by the sort are owned heap strings: with `free_dups` they are released, so
// freeing the surviving entries releases everything (the tracking allocator reports no leak).
@(test)
test_sort_unique_keys_releases_dropped_duplicates :: proc(t: ^testing.T) {
	tr: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tr, context.allocator)
	defer mem.tracking_allocator_destroy(&tr)
	al := mem.tracking_allocator(&tr)

	keys := make([dynamic]string, al)
	for k in ([]string{"b", "a", "b", "b", "c", "a"}) {
		copy_key, _ := strings.clone(k, al)
		append(&keys, copy_key)
	}
	sort_unique_keys(&keys, true, al)
	testing.expect_value(t, len(keys), 3)
	for k in keys {
		delete(k, al)
	}
	delete(keys)
	testing.expect_value(t, len(tr.allocation_map), 0)
	testing.expect_value(t, len(tr.bad_free_array), 0)
}
