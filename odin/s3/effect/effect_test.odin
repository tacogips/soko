#+test
package effect

import "core:testing"

@(test)
judge_every_status :: proc(t: ^testing.T) {
	flags := [2]bool{false, true}
	for status in u32(0) ..= 999 {
		for sent in flags {
			for complete in flags {
				for transient in flags {
					want := Reply.Unclear
					switch {
					case !sent:
						want = .Not_Sent
					case status / 100 == 2:
						want = .Accepted
					case status / 100 == 3 || status / 100 == 4:
						if complete && !transient { want = .Refused }
					}
					got := judge(sent, status, complete, transient)
					testing.expectf(t, got == want, "status %d sent %v complete %v transient %v: got %v, want %v", status, sent, complete, transient, got, want)
				}
			}
		}
	}
}

@(test)
add_every_cell :: proc(t: ^testing.T) {
	want := [Effect][Reply]Effect {
		.None      = {.Not_Sent = .None, .Refused = .None, .Accepted = .Committed, .Unclear = .Unknown},
		.Unknown   = {.Not_Sent = .Unknown, .Refused = .Unknown, .Accepted = .Committed, .Unclear = .Unknown},
		.Committed = {.Not_Sent = .Committed, .Refused = .Committed, .Accepted = .Committed, .Unclear = .Committed},
	}
	for row, e in want {
		for cell, r in row { testing.expect_value(t, add(e, r), cell) }
	}
}

@(test)
judge_body_every_status :: proc(t: ^testing.T) {
	flags := [2]bool{false, true}
	for status in u32(0) ..= 999 {
		for sent in flags {
			for complete in flags {
				for transient in flags {
					for said in Said {
						want := Reply.Unclear
						final := complete && !transient
						switch {
						case !sent:
							want = .Not_Sent
						case status / 100 == 2:
							if complete && said == .Done { want = .Accepted }
							if final && said == .Error { want = .Refused }
						case status / 100 == 3 || status / 100 == 4:
							if final { want = .Refused }
						}
						got := judge_body(sent, status, complete, transient, said)
						testing.expectf(t, got == want, "status %d sent %v complete %v transient %v %v: got %v, want %v", status, sent, complete, transient, said, got, want)
					}
				}
			}
		}
	}
}
