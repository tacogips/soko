#+test
package checksum

import "core:testing"

@(rodata)
ALPHABET := "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

@(test)
letters_are_those_of_base64 :: proc(t: ^testing.T) {
	want: [256]Bits
	for i in 0 ..< len(ALPHABET) {
		testing.expect_value(t, letter(u8(i)), ALPHABET[i])
		want[ALPHABET[i]] = {true, u8(i)}
	}
	for w, c in want { testing.expectf(t, bits(u8(c)) == w, "byte %d", c) }
}

@(test)
groups_are_cut_and_joined :: proc(t: ^testing.T) {
	cases := [?]struct {
		three: Three,
		four:  Four,
	} {
		{{0, 0, 0}, {0, 0, 0, 0}},
		{{255, 255, 255}, {63, 63, 63, 63}},
		{{0x12, 0x34, 0x56}, {4, 35, 17, 22}},
		{{1, 0, 0}, {0, 16, 0, 0}},
		{{0, 1, 0}, {0, 0, 4, 0}},
		{{0, 0, 1}, {0, 0, 0, 1}},
		{{255, 255, 0}, {63, 63, 60, 0}}, // the end of a digest
	}
	for item in cases {
		testing.expect_value(t, split(item.three), item.four)
		testing.expect_value(t, merge(item.four), item.three)
	}
}

@(test)
headers_are_heard :: proc(t: ^testing.T) {
	for values in u64(0) ..= 3 {
		for kinds in u64(0) ..= 3 {
			for form in Form {
				for kind in Kind {
					want := Said.Unreadable
					switch {
					case values == 0:                                  want = .Nothing
					case values != 1 || kinds >= 2 || form == .Broken: // unreadable
					case form == .Digest && kind != .Other:            want = .Whole
					case:                                              want = .Other
					}
					got := hear(values, kinds, form, kind)
					testing.expectf(t, got == want, "%d %d %v %v: %v", values, kinds, form, kind, got)
				}
			}
		}
	}
	testing.expect_value(t, hear(max(u64), 0, .Digest, .None), Said.Unreadable)
}

@(test)
bytes_are_judged :: proc(t: ^testing.T) {
	want := [Said][2]Verdict {
		.Nothing    = {.None_Sent, .None_Sent},
		.Whole      = {.Differs, .Verified},
		.Other      = {.Not_Whole, .Not_Whole},
		.Unreadable = {.Unreadable, .Unreadable},
	}
	for w, said in want {
		testing.expect_value(t, judge(said, false), w[0])
		testing.expect_value(t, judge(said, true), w[1])
	}
}
