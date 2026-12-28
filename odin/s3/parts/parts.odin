// Package parts cuts a download into parts and decides which part a worker fetches next, and
// when the file is complete. It sees numbers only: the caller holds the lock, sends the
// requests, writes the bytes and joins the workers.
package parts

// Span is the part of the object that is wanted: length bytes from first, cut into pieces of
// size bytes. The caller makes sure that length > 0, size > 0 and that the last byte,
// first + length - 1, is a u64.
Span :: struct {
	first:  u64,
	length: u64,
	size:   u64,
}

// Part is one piece: bytes first to last of the object, written at offset of the file.
Part :: struct {
	first:  u64,
	last:   u64,
	offset: u64,
	length: u64,
}

count :: proc(s: Span) -> u64 {
	if s.length % s.size == 0 { return s.length / s.size }
	return s.length / s.size + 1
}

// part is piece number index, below count(s).
part :: proc(s: Span, index: u64) -> Part {
	offset := index * s.size
	length := s.length - offset
	if length > s.size { length = s.size }
	first := s.first + offset
	return Part{first = first, last = first + (length - 1), offset = offset, length = length}
}

// State counts the parts of one download. next is the first part that no worker has.
State :: struct {
	next:     u64,
	running:  u64,
	finished: u64,
	received: u64, // bytes of the finished parts
	stopped:  bool,
}

Event :: enum u8 {
	Claim, // a worker asks for a part
	Finish, // it wrote its part completely
	Fail, // it gave its part up
	Stop, // the calling thread gives up: cancelled, or no worker could be started
}

// advance makes one step. For Claim, true means that the worker got the part that was next.
// For Fail and Stop, true means that this event stopped the download: its cause is the one
// to report. For Finish it is always true. bytes is the length of the finished part.
advance :: proc(s: ^State, parts: u64, event: Event, bytes: u64) -> bool {
	switch event {
	case .Claim:
		if s.stopped || s.next >= parts { return false }
		s.next += 1
		s.running += 1
		return true
	case .Finish:
		s.running -= 1
		s.finished += 1
		s.received += bytes
		return true
	case .Fail:
		s.running -= 1
	case .Stop:
	}
	if s.stopped { return false }
	s.stopped = true
	return true
}

// complete says that every byte of the span was written and that nobody writes any more.
complete :: proc(s: State, span: Span) -> bool {
	return !s.stopped && s.running == 0 && s.finished == count(span) && s.received == span.length
}
