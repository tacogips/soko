// Package progress decides which counts of a transfer the caller hears about. It sees numbers
// only: the client counts the bytes and calls the caller's hook.
package progress

// State remembers the last count that was reported. The zero value is ready.
State :: struct {
	reported: u64,
}

// offer says whether done is to be reported. Only a count that is higher than every one before
// it and not above total is.
offer :: proc(s: ^State, done: u64, total: u64) -> bool {
	if done <= s.reported || done > total { return false }
	s.reported = done
	return true
}
