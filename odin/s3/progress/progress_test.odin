#+test
package progress

import "core:testing"

@(test)
offers_that_are_news :: proc(t: ^testing.T) {
	top :: max(u64)
	rows := [?]struct {
		reported, done, total: u64,
		want:                  bool,
	} {
		{0, 0, 0, false}, {0, 0, 5, false}, {0, 1, 5, true}, {0, 5, 5, true}, {0, 6, 5, false},
		{4, 4, 5, false}, {4, 3, 5, false}, {4, 5, 5, true}, {4, 5, 4, false}, {8, 5, 5, false},
		{0, top, top, true}, {top - 1, top, top, true}, {top, top, top, false}, {top, 1, top, false},
		{0, top, top - 1, false}, {1, 2, top, true},
	}
	for r in rows {
		s := State{r.reported}
		got := offer(&s, r.done, r.total)
		testing.expectf(t, got == r.want, "%v: %v", r, got)
		testing.expectf(t, s.reported == (r.done if r.want else r.reported), "%v: kept %d", r, s.reported)
	}
}

// Every list of three offers up to 4 of up to 4, against a list that is searched each time.
@(test)
short_lists_rise :: proc(t: ^testing.T) {
	for code in 0 ..< 25 * 25 * 25 {
		s: State
		heard: [3]u64
		n, rest := 0, code
		for _ in 0 ..< 3 {
			done, total := u64(rest % 5), u64(rest / 5 % 5)
			rest /= 25
			want := done > 0 && done <= total
			for h in heard[:n] { if h >= done { want = false } }
			if got := offer(&s, done, total); got != want {
				testing.expectf(t, false, "list %d: offer %d of %d gave %v", code, done, total, got)
				return
			}
			if want {
				heard[n] = done
				n += 1
			}
		}
	}
}
