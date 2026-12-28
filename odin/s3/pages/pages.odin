// Package pages counts what a paged listing has used and decides what follows each page. It
// sees sizes only: the caller compares and keeps the tokens, and it sends the requests.
package pages

Limits :: struct {
	pages:    u64,
	entries:  u64,
	bytes:    u64, // decoded text of all pages
	tokens:   u64, // bytes of all tokens that are kept
	response: u64, // bytes of one answer
}

Counts :: struct {
	pages:   u64,
	entries: u64,
	bytes:   u64,
	tokens:  u64,
}

// Page describes one decoded answer.
Page :: struct {
	entries:   u64, // objects and common prefixes
	bytes:     u64,
	truncated: bool,
	token:     u64, // length of the next token, 0 when it is missing or empty
	repeated:  bool, // the token was used before
}

Verdict :: enum u8 {
	Next, // ask again with the new token
	Done, // the listing is complete
	Budget,
	Missing_Token,
	Cycle,
}

// fits is used + cost <= limit without the sum, which could wrap.
fits :: proc(limit: u64, used: u64, cost: u64) -> bool {
	return used <= limit && cost <= limit - used
}

may_ask :: proc(l: Limits, c: Counts) -> bool {
	return c.pages < l.pages
}

// room is the largest answer that may still be read.
room :: proc(l: Limits, c: Counts) -> u64 {
	if c.bytes >= l.bytes { return 0 }
	left := l.bytes - c.bytes
	if left < l.response { return left }
	return l.response
}

// accept charges one page. A page over a budget costs nothing. The token is judged after the
// page is charged and costs its length only when the walk goes on.
accept :: proc(c: ^Counts, l: Limits, p: Page) -> Verdict {
	if !may_ask(l, c^) { return .Budget }
	if !fits(l.entries, c.entries, p.entries) { return .Budget }
	if !fits(l.bytes, c.bytes, p.bytes) { return .Budget }
	c.pages += 1
	c.entries += p.entries
	c.bytes += p.bytes
	if !p.truncated { return .Done }
	if p.token == 0 { return .Missing_Token }
	if p.repeated { return .Cycle }
	if !may_ask(l, c^) { return .Budget }
	if !fits(l.tokens, c.tokens, p.token) { return .Budget }
	c.tokens += p.token
	return .Next
}
