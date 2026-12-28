#+test
package retry

import "core:testing"

KINDS := [4]Kind{.Transport, .Status, .Trust, .Local}
FLAGS := [2]bool{false, true}

@(test)
again_every_input :: proc(t: ^testing.T) {
	for kind in KINDS {
		for status in u32(0) ..= 999 {
			// The table on its own: which answers may be repeated.
			temporary := false
			final := false
			switch status {
			case 408, 429, 500 ..= 599:
				temporary = true
			case 412, 300 ..= 399:
				final = true
			}
			testing.expect_value(t, transient_status(status), temporary)
			for code in FLAGS {
				for replayable in FLAGS {
					for left in ([3]u64{0, 1, max(u64)}) {
						want := false
						if replayable && left > 0 {
							#partial switch kind {
							case .Transport:
								want = true
							case .Status:
								want = (temporary || code) && !final
							}
						}
						got := again(kind, status, code, replayable, left)
						testing.expectf(t, got == want, "%v %d code %v replayable %v left %d: got %v", kind, status, code, replayable, left, got)
					}
				}
			}
		}
	}
}

@(test)
wait_table :: proc(t: ^testing.T) {
	want := [?]u64{50, 100, 200, 400, 800, 1600, 3200, 3200, 3200}
	for ms, i in want { testing.expect_value(t, wait_ms(u64(i)), ms) }
	testing.expect_value(t, wait_ms(max(u64)), u64(3200))
}

@(test)
next_spends_the_budget :: proc(t: ^testing.T) {
	want := [?]u64{50, 100, 200, 400, 800, 1600, 3200, 3200}
	b := Budget{left = u64(len(want))}
	for ms, i in want {
		testing.expect_value(t, next(&b, .Status, 503, false, true), ms)
		testing.expect_value(t, b, Budget{left = u64(len(want) - i - 1), used = u64(i + 1)})
	}
	end := b
	testing.expect_value(t, next(&b, .Status, 503, false, true), u64(0))
	testing.expect_value(t, b, end)
	// A refusal costs nothing.
	b = Budget{left = 2, used = 1}
	testing.expect_value(t, next(&b, .Status, 412, true, true), u64(0))
	testing.expect_value(t, next(&b, .Local, 503, true, true), u64(0))
	testing.expect_value(t, next(&b, .Transport, 0, false, false), u64(0))
	testing.expect_value(t, b, Budget{left = 2, used = 1})
}

@(test)
restart_table :: proc(t: ^testing.T) {
	cases := [?]struct {
		changed, clean: bool,
		before:         Budget,
		allowed:        bool,
		after:          Budget,
	} {
		{false, false, {0, 3}, false, {0, 3}},
		{false, false, {1, 3}, false, {1, 3}},
		{false, false, {max(u64), 0}, false, {max(u64), 0}},
		{false, true, {0, 3}, false, {0, 3}},
		{false, true, {1, 3}, false, {1, 3}},
		{false, true, {max(u64), 0}, false, {max(u64), 0}},
		{true, false, {0, 3}, false, {0, 3}},
		{true, false, {1, 3}, false, {1, 3}},
		{true, false, {max(u64), 0}, false, {max(u64), 0}},
		{true, true, {0, 3}, false, {0, 3}},
		{true, true, {1, 3}, true, {0, 4}},
		{true, true, {max(u64), 0}, true, {max(u64) - 1, 1}},
	}
	for item in cases {
		b := item.before
		got := restart(&b, item.changed, item.clean)
		testing.expectf(t, got == item.allowed && b == item.after, "%v: got %v and %v", item, got, b)
	}
}
