// Package fold holds the byte rules by which a signed request writes a header: names in lower
// case, and the blanks in a value. The callers own the loops over the text.
package fold

// lower maps the capitals of ASCII and leaves every other byte alone.
lower :: proc(c: u8) -> u8 {
	if c >= 65 && c <= 90 { return c + 32 }
	return c
}

// Blanks is what is known of a value after some of its bytes. The zero value is the start.
Blanks :: struct {
	started: bool, // a byte was written
	owed:    bool, // blanks were seen since then
}

Step :: struct {
	next:  Blanks,
	space: bool, // write one space first
	keep:  bool, // then write the byte itself
}

// blank_byte takes the next byte of a header value. Space and tab are blanks: a run of them
// becomes one space between other bytes, and nothing at both ends.
blank_byte :: proc(s: Blanks, c: u8) -> Step {
	if c == 32 || c == 9 { return Step{Blanks{s.started, s.started}, false, false} }
	return Step{Blanks{true, false}, s.owed, true}
}
