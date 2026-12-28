#+test
package pages

import "core:testing"

FLAGS := [2]bool{false, true}

// expected is the table written on its own, with sums that cannot wrap.
@(private = "file")
expected :: proc(c: Counts, l: Limits, p: Page) -> (after: Counts, v: Verdict) {
	pages, entries, bytes := i128(c.pages) + 1, i128(c.entries) + i128(p.entries), i128(c.bytes) + i128(p.bytes)
	if pages > i128(l.pages) || entries > i128(l.entries) || bytes > i128(l.bytes) { return c, .Budget }
	after = {u64(pages), u64(entries), u64(bytes), c.tokens}
	tokens := i128(c.tokens) + i128(p.token)
	switch {
	case !p.truncated:
		return after, .Done
	case p.token == 0:
		return after, .Missing_Token
	case p.repeated:
		return after, .Cycle
	case pages + 1 > i128(l.pages), tokens > i128(l.tokens):
		return after, .Budget
	}
	after.tokens = u64(tokens)
	return after, .Next
}

@(test)
accept_every_small_input :: proc(t: ^testing.T) {
	seen: [Verdict]int
	wrong := 0
	for lp in u64(0) ..= 3 { for le in u64(0) ..= 3 { for lb in u64(0) ..= 3 { for lt in u64(0) ..= 3 {
		l := Limits{lp, le, lb, lt, 9}
		for cp in 0 ..= lp { for ce in 0 ..= le { for cb in 0 ..= lb { for ct in 0 ..= lt {
			before := Counts{cp, ce, cb, ct}
			for entries in u64(0) ..= 4 { for bytes in u64(0) ..= 4 { for token in u64(0) ..= 2 {
				for truncated in FLAGS { for repeated in FLAGS {
					p := Page{entries, bytes, truncated, token, repeated}
					want, verdict := expected(before, l, p)
					c := before
					got := accept(&c, l, p)
					seen[got] += 1
					if got == verdict && c == want { continue }
					wrong += 1
					if wrong <= 5 { testing.expectf(t, false, "%v %v %v: %v %v, want %v %v", l, before, p, got, c, verdict, want) }
				} }
			} } }
		} } } }
	} } } }
	testing.expect_value(t, wrong, 0)
	for n, v in seen { testing.expectf(t, n > 0, "no input gives %v", v) }
}

@(test)
nothing_wraps_at_the_end_of_u64 :: proc(t: ^testing.T) {
	M :: max(u64)
	ends := [?]u64{0, 1, 2, M - 2, M - 1, M}
	for limit in ends { for used in ends { for x in ends {
		want := i128(used) + i128(x) <= i128(limit)
		testing.expectf(t, fits(limit, used, x) == want, "fits(%d, %d, %d) is not %v", limit, used, x, want)
		// x is the largest answer here.
		left := max(i128(limit) - i128(used), 0)
		got := room({bytes = limit, response = x}, {bytes = used})
		testing.expectf(t, i128(got) == min(left, i128(x)), "room of %d after %d with answers of %d: %d", limit, used, x, got)
	} } }
	testing.expect(t, !fits(M, M, 1))
	testing.expect(t, fits(M, M - 1, 1))

	full := Counts{M, M, M, M}
	c := full
	testing.expect_value(t, accept(&c, {M, M, M, M, M}, {entries = 1}), Verdict.Budget)
	testing.expect_value(t, c, full)
	c = {M - 2, M - 1, M - 1, M - 1}
	testing.expect_value(t, accept(&c, {M, M, M, M, M}, {entries = 1, bytes = 1, truncated = true, token = 1}), Verdict.Next)
	testing.expect_value(t, c, Counts{M - 1, M, M, M})
}

@(test)
may_ask_needs_a_page_left :: proc(t: ^testing.T) {
	for limit in u64(0) ..= 3 {
		for used in u64(0) ..= 4 { testing.expect_value(t, may_ask({pages = limit}, {pages = used}), used < limit) }
	}
}
