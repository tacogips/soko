#+test
package delivery

import "core:testing"

// Step is one event of a list: piece is the size of a piece, or TELL, or STOP.
@(private = "file")
TELL :: 4
@(private = "file")
STOP :: 5
@(private = "file")
KINDS :: 6

// Every list of up to 4 events with pieces of 0 to 3, on every limit, against a list of the pieces
// that the test keeps for itself.
@(test)
short_lists_are_counted :: proc(t: ^testing.T) {
	limits := [?]u64{0, 1, 2, 3, 4, max(u64)}
	for limit in limits {
		for exact in ([?]bool{false, true}) {
			lists := 1
			for length in 0 ..= 4 {
				for code in 0 ..< lists {
					if !one_list(limit, exact, length, code) {
						testing.expectf(t, false, "limit %d exact %v: list %d of length %d", limit, exact, code, length)
						return
					}
				}
				lists *= KINDS
			}
		}
	}
}

@(private = "file")
one_list :: proc(limit: u64, exact: bool, length, code: int) -> bool {
	s := accept(limit, exact)
	pieces: [4]u64
	n, rest := 0, code
	told, stopped := false, false
	for _ in 0 ..< length {
		event := rest % KINDS
		rest /= KINDS
		sum: u64
		for p in pieces[:n] { sum += p }
		switch event {
		case TELL:
			if tell(&s) != (!told && !stopped) { return false }
			told ||= !stopped
		case STOP:
			stop(&s)
			stopped = true
		case:
			// The sums here are far below 2^64, so the plain comparison is exact.
			room := !stopped && sum + u64(event) <= limit
			if fits(s, u64(event)) != room { return false }
			if give(&s, u64(event)) != (room && told) { return false }
			if room && told {
				pieces[n] = u64(event)
				n += 1
			}
		}
		sum = 0
		for p in pieces[:n] { sum += p }
		if s != (State{limit = limit, exact = exact, told = told, stopped = stopped, delivered = sum}) { return false }
		if whole(s) != (!stopped && (!exact || sum == limit)) { return false }
	}
	return true
}

@(test)
the_count_never_wraps :: proc(t: ^testing.T) {
	top :: max(u64)
	s := accept(top, false)
	testing.expect(t, !give(&s, 1), "a piece before the caller was told")
	testing.expect(t, tell(&s) && !tell(&s))
	testing.expect(t, give(&s, top - 1) && give(&s, 1))
	testing.expect(t, !fits(s, 1) && !give(&s, 1) && !give(&s, top))
	testing.expect_value(t, s.delivered, top)
	testing.expect(t, fits(s, 0) && whole(s))
}
