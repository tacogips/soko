#+test
package publish

import "core:testing"

@(test)
publication_table :: proc(t: ^testing.T) {
	next := [2][Op][3]Op{
		{
			.Sync_Data = {.Close, .Stop, .Stop}, .Close = {.Rename, .Stop, .Stop},
			.Sync_Ancestor = {.Sync_Ancestor, .Rename, .Stop}, .Rename = {.Stop, .Stop, .Stop},
			.Unlink = {.Stop, .Stop, .Stop}, .Sync_Parent = {.Stop, .Stop, .Stop}, .Stop = {.Stop, .Stop, .Stop},
		},
		{
			.Sync_Data = {.Close, .Stop, .Stop}, .Close = {.Sync_Ancestor, .Stop, .Stop},
			.Sync_Ancestor = {.Sync_Ancestor, .Rename, .Stop}, .Rename = {.Sync_Parent, .Stop, .Stop},
			.Unlink = {.Sync_Parent, .Stop, .Stop}, .Sync_Parent = {.Stop, .Stop, .Stop}, .Stop = {.Stop, .Stop, .Stop},
		},
	}
	for durable in ([2]bool{false, true}) {
		testing.expect_value(t, begin_replace(durable), State{.Sync_Data, .Running, durable})
		testing.expect_value(t, begin_remove(durable), State{.Unlink, .Running, durable})
		for op in Op {
			for result in Result {
				expected := next[int(durable)][op][int(result)]
				outcome := Outcome.Running
				if expected == .Stop && op != .Stop {
					outcome = .Unchanged
					if op == .Sync_Parent {
						outcome = .Durable if result == .Ok else .Published
					} else if (op == .Rename || op == .Unlink) && result == .Ok {
						outcome = .Published
					}
				}
				s := State{op, .Running, durable}
				advance(&s, result)
				testing.expect_value(t, s, State{expected, outcome, durable})
			}
		}
	}
}
