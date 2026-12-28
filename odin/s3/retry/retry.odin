// Package retry decides whether a failed attempt is repeated, how long to wait first, and
// whether a download begins again after its object changed. It does no input or output: the
// caller describes the failure, sleeps and sends.
package retry

// Kind says how an attempt ended.
Kind :: enum u8 {
	Transport, // reset, truncation, timeout or socket failure
	Status, // the final status is known and is not a success
	Trust, // TLS validation or a policy refusal
	Local, // validation, limit, file or allocation failure
}

// left counts the repeats still allowed, used those already made.
Budget :: struct {
	left: u64,
	used: u64,
}

transient_status :: proc(status: u32) -> bool {
	return status == 408 || status == 429 || (status >= 500 && status <= 599)
}

// again is the policy. transient_code says that the service named a temporary error in its answer.
again :: proc(kind: Kind, status: u32, transient_code: bool, replayable: bool, left: u64) -> bool {
	if !replayable || left == 0 { return false }
	switch kind {
	case .Transport:
		return true
	case .Status:
		if status == 412 || (status >= 300 && status <= 399) { return false }
		return transient_code || transient_status(status)
	case .Trust, .Local:
		return false
	}
	return false
}

// wait_ms is 50 ms * 2^min(used, 6).
wait_ms :: proc(used: u64) -> u64 {
	shift := used
	if shift > 6 { shift = 6 }
	return u64(50) << shift
}

// next charges one repeat when it allows one and returns the wait before it. 0 ends the call.
next :: proc(b: ^Budget, kind: Kind, status: u32, transient_code: bool, replayable: bool) -> u64 {
	if !again(kind, status, transient_code, replayable, b.left) { return 0 }
	wait := wait_ms(b.used)
	b.left -= 1
	b.used += 1
	return wait
}

// restart charges one new round of a download and allows it. changed: the server said that the
// object is no longer the one that the round began with. clean: the stage of the round is gone.
restart :: proc(b: ^Budget, changed: bool, clean: bool) -> bool {
	if !changed || !clean || b.left == 0 { return false }
	b.left -= 1
	b.used += 1
	return true
}
