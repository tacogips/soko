package http

// Independent pure transition function for the exchange lifecycle. It mirrors
// specs/http.qnt and is used to replay and exhaustively explore small
// instances. It performs no I/O and does not share code with the decoder.

M_CAP :: 2 // small bound used by tests; the spec explores the same range
M_MAX_INTERIM :: 2

Mphase :: enum {
	Init,
	Validated,
	Dialed,
	Trusted,
	Sent,
	Head,
	Body,
	Done,
	Failed,
}

Mop :: enum {
	Validate_Ok,
	Validate_Bad,
	Dial_Tls,
	Dial_Plain_Loopback,
	Dial_Plain_Denied,
	Dial_Fail,
	Trust_Ok,
	Trust_Bad,
	Send_Done,
	Interim,
	Final_Head,
	Reject,
	Accept,
	Body_Bytes,
	Eof,
	Timeout,
}

Mstate :: struct {
	phase:      Mphase,
	attempts:   int,
	authorized: bool,
	tls:        bool,
	sent:       bool,
	bodyless:   bool,
	accepted:   bool,
	delivered:  bool,
	interim:    int,
	remaining:  int,
	committed:  int,
	cleanups:   int,
}

m_terminal :: proc(s: Mstate) -> bool {
	return s.phase == .Done || s.phase == .Failed
}

m_fail :: proc(s: Mstate) -> Mstate {
	r := s
	r.phase = .Failed
	r.cleanups += 1
	return r
}

// arg: Final_Head -> declared length (0..M_CAP+1) with `bodyless` flag in arg2;
// Body_Bytes -> byte count.
m_step :: proc(s: Mstate, op: Mop, arg: int, bodyless: bool) -> (Mstate, bool) {
	r := s
	switch op {
	case .Validate_Ok:
		if s.phase != .Init { return s, false }
		r.phase = .Validated
	case .Validate_Bad:
		if s.phase != .Init { return s, false }
		r = m_fail(s)
	case .Dial_Tls:
		if s.phase != .Validated { return s, false }
		r.phase = .Dialed; r.attempts += 1; r.tls = true
	case .Dial_Plain_Loopback:
		if s.phase != .Validated { return s, false }
		r.phase = .Trusted; r.attempts += 1; r.authorized = true
	case .Dial_Plain_Denied:
		if s.phase != .Validated { return s, false }
		r = m_fail(s)
	case .Dial_Fail:
		if s.phase != .Validated { return s, false }
		r = m_fail(s); r.attempts += 1
	case .Trust_Ok:
		if s.phase != .Dialed || !s.tls { return s, false }
		r.phase = .Trusted; r.authorized = true
	case .Trust_Bad:
		if s.phase != .Dialed { return s, false }
		r = m_fail(s)
	case .Send_Done:
		if s.phase != .Trusted || !s.authorized { return s, false }
		r.phase = .Sent; r.sent = true
	case .Interim:
		if s.phase != .Sent || s.interim >= M_MAX_INTERIM { return s, false }
		r.interim += 1
	case .Final_Head:
		if s.phase != .Sent || arg < 0 || arg > M_CAP + 1 { return s, false }
		r.phase = .Head; r.bodyless = bodyless
		r.remaining = bodyless ? 0 : arg
	case .Reject:
		if s.phase != .Head { return s, false }
		r = m_fail(s)
	case .Accept:
		if s.phase != .Head { return s, false }
		if s.remaining > M_CAP { r = m_fail(s); break }
		r.accepted = true
		if s.remaining == 0 {
			r.phase = .Done; r.cleanups += 1
		} else {
			r.phase = .Body
		}
	case .Body_Bytes:
		if s.phase != .Body || arg < 1 || arg > s.remaining || arg > M_CAP - s.committed { return s, false }
		r.committed += arg; r.remaining -= arg; r.delivered = true
		if r.remaining == 0 { r.phase = .Done; r.cleanups += 1 }
	case .Eof, .Timeout:
		if s.phase == .Init || m_terminal(s) { return s, false }
		r = m_fail(s)
	}
	return r, true
}

// The safety invariant checked by the spec and by the exhaustive test.
m_safe :: proc(s: Mstate) -> bool {
	if s.sent && !s.authorized { return false }
	if s.attempts > 1 { return false }
	if s.delivered && !s.accepted { return false }
	if s.bodyless && s.delivered { return false }
	if s.committed > M_CAP || s.committed < 0 || s.remaining < 0 { return false }
	if s.phase == .Done && (s.remaining != 0 || !s.accepted || !s.sent) { return false }
	if m_terminal(s) { if s.cleanups != 1 { return false } } else if s.cleanups != 0 { return false }
	return true
}
