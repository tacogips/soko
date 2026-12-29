package s3

import "progress"

// Transfer_Progress hears how many bytes of a transfer are safe on the other side: acknowledged
// parts of an upload, or parts of a download written to its stage. `done` rises from call to call
// and is at most `total`, which is nil while the end of a reader was not seen. The hook runs on the
// thread that called the transfer and must return soon. `done == total` is not success: the
// completion, the checks and the rename come later.
Transfer_Progress :: proc(user: rawptr, done: u64, total: Maybe(u64))

// Meter keeps the rule for one call of a transfer: the proved package ./progress.
@(private)
Meter :: struct {
	call:  Transfer_Progress,
	user:  rawptr, // lifetime: borrowed from the caller of the transfer
	state: progress.State,
}

// meter_report calls the hook if done is news. limit is what done may not pass, also while total is
// unknown. The caller holds no lock.
@(private)
meter_report :: proc(m: ^Meter, done, limit: u64, total: Maybe(u64)) {
	if m.call == nil || !progress.offer(&m.state, done, limit) { return }
	m.call(m.user, done, total)
}
