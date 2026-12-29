#+test
package fold

import "core:testing"

// The 256 bytes in order, with the 26 small letters in the place of the capitals.
@(test)
lower_changes_the_capitals_only :: proc(t: ^testing.T) {
	want: [256]u8
	for i in 0 ..< 256 { want[i] = u8(i) }
	letters := "abcdefghijklmnopqrstuvwxyz"
	for i in 0 ..< len(letters) { want['A' + i] = letters[i] }
	changed := 0
	for i in 0 ..< 256 {
		got := lower(u8(i))
		testing.expectf(t, got == want[i], "%d gives %d", i, got)
		if got != u8(i) { changed += 1 }
	}
	testing.expect_value(t, changed, 26)
}

@(test)
blank_byte_steps :: proc(t: ^testing.T) {
	NEW :: Blanks{false, false}
	OPEN :: Blanks{true, false}
	OWED :: Blanks{true, true}
	STRAY :: Blanks{false, true} // no text leads here
	Row :: struct {
		s:    Blanks,
		c:    u8,
		want: Step,
	}
	for r in ([16]Row {
		{NEW, ' ', {NEW, false, false}},
		{NEW, '\t', {NEW, false, false}},
		{NEW, 'a', {OPEN, false, true}},
		{NEW, 0xA0, {OPEN, false, true}},
		{OPEN, ' ', {OWED, false, false}},
		{OPEN, '\t', {OWED, false, false}},
		{OPEN, 'a', {OPEN, false, true}},
		{OPEN, 0xA0, {OPEN, false, true}},
		{OWED, ' ', {OWED, false, false}},
		{OWED, '\t', {OWED, false, false}},
		{OWED, 'a', {OPEN, true, true}},
		{OWED, 0xA0, {OPEN, true, true}},
		{STRAY, ' ', {NEW, false, false}},
		{STRAY, '\t', {NEW, false, false}},
		{STRAY, 'a', {OPEN, true, true}},
		{STRAY, 0xA0, {OPEN, true, true}},
	}) {
		got := blank_byte(r.s, r.c)
		testing.expectf(t, got == r.want, "%v with %d gives %v", r.s, r.c, got)
	}
	// Only two of the 256 bytes are blanks.
	for i in 0 ..< 256 { testing.expect_value(t, blank_byte(OPEN, u8(i)).keep, i != 9 && i != 32) }
}
