package http

// Independent pure transition function for the exchange lifecycle. It mirrors
// specs/http.qnt and is used to replay Quint ITF traces and to exhaustively
// explore small instances. It performs no I/O and does not share code with the
// decoder.

M_MAX_CAP :: 2 // the spec chooses a cap in 0..M_MAX_CAP at init
M_MAX_INTERIM :: 2
M_MAX_TRAILERS :: 2

// Variant names equal the Quint constructor names so traces compare by name.
Mphase :: enum {
	Init,
	Validated,
	Dialed,
	Trusted,
	Sent,
	Head,
	Body,
	Chunk_Size,
	Chunk_Data,
	Chunk_Crlf,
	Trailers,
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
	Final_Head_Chunked,
	Reject,
	Accept,
	Body_Bytes,
	Chunk_Size_Line,
	Chunk_Crlf,
	Trailer_Field,
	Trailer_End,
	Bad_Framing,
	Eof,
	Timeout,
}

Mstate :: struct {
	phase:      Mphase,
	cap:        int,
	attempts:   int,
	authorized: bool,
	tls:        bool,
	sent:       bool,
	bodyless:   bool,
	chunked:    bool,
	finalChunk: bool,
	accepted:   bool,
	delivered:  bool,
	interim:    int,
	remaining:  int,
	committed:  int,
	trailers:   int,
	sock:       bool, // a descriptor is open
	opened:     int,
	closed:     int,
}

m_terminal :: proc(s: Mstate) -> bool {
	return s.phase == .Done || s.phase == .Failed
}

// Terminal transitions close the socket exactly once, and only if one is open.
m_close :: proc(s: Mstate, p: Mphase) -> Mstate {
	r := s
	r.phase = p
	if r.sock {
		r.closed += 1
		r.sock = false
	}
	return r
}

m_fail :: proc(s: Mstate) -> Mstate {
	return m_close(s, .Failed)
}

m_done :: proc(s: Mstate) -> Mstate {
	return m_close(s, .Done)
}

// arg: Final_Head and Chunk_Size_Line -> declared size (0..cap+1); Body_Bytes
// -> byte count. flag: Final_Head -> bodyless.
m_step :: proc(s: Mstate, op: Mop, arg: int, flag: bool) -> (Mstate, bool) {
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
		r.phase = .Dialed; r.attempts += 1; r.tls = true; r.sock = true; r.opened += 1
	case .Dial_Plain_Loopback:
		if s.phase != .Validated { return s, false }
		r.phase = .Trusted; r.attempts += 1; r.authorized = true; r.sock = true; r.opened += 1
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
		if s.phase != .Sent || arg < 0 || arg > s.cap + 1 { return s, false }
		r.phase = .Head; r.bodyless = flag; r.chunked = false
		r.remaining = flag ? 0 : arg
	case .Final_Head_Chunked:
		if s.phase != .Sent { return s, false }
		r.phase = .Head; r.bodyless = false; r.chunked = true; r.remaining = 0
	case .Reject:
		if s.phase != .Head { return s, false }
		r = m_fail(s)
	case .Accept:
		if s.phase != .Head { return s, false }
		if s.chunked {
			r.phase = .Chunk_Size; r.accepted = true
		} else if s.remaining > s.cap {
			r = m_fail(s)
		} else if s.remaining == 0 {
			r = m_done(s); r.accepted = true
		} else {
			r.phase = .Body; r.accepted = true
		}
	case .Body_Bytes:
		if s.phase != .Body && s.phase != .Chunk_Data { return s, false }
		if arg < 1 || arg > s.remaining || arg > s.cap - s.committed { return s, false }
		r.committed += arg; r.remaining -= arg; r.delivered = true
		if r.remaining == 0 {
			if s.phase == .Body {
				r = m_done(r)
			} else {
				r.phase = .Chunk_Crlf
			}
		}
	case .Chunk_Size_Line:
		if s.phase != .Chunk_Size || arg < 0 || arg > s.cap + 1 { return s, false }
		if arg == 0 {
			r.phase = .Trailers; r.finalChunk = true
		} else if arg > s.cap - s.committed {
			r = m_fail(s)
		} else {
			r.phase = .Chunk_Data; r.remaining = arg
		}
	case .Chunk_Crlf:
		if s.phase != .Chunk_Crlf { return s, false }
		r.phase = .Chunk_Size
	case .Trailer_Field:
		if s.phase != .Trailers || s.trailers >= M_MAX_TRAILERS { return s, false }
		r.trailers += 1
	case .Trailer_End:
		if s.phase != .Trailers { return s, false }
		r = m_done(s)
	case .Bad_Framing:
		#partial switch s.phase {
		case .Sent, .Head, .Body, .Chunk_Size, .Chunk_Data, .Chunk_Crlf, .Trailers: r = m_fail(s)
		case: return s, false
		}
	case .Eof, .Timeout:
		if !s.sock { return s, false }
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
	if s.cap < 0 || s.cap > M_MAX_CAP { return false }
	if s.committed > s.cap || s.committed < 0 || s.remaining < 0 { return false }
	if s.trailers < 0 || s.trailers > M_MAX_TRAILERS { return false }
	if s.opened > 1 || s.closed > s.opened { return false }
	if s.sock && (s.opened != 1 || s.closed != 0) { return false }
	if m_terminal(s) {
		if s.sock || s.closed != s.opened { return false }
	} else if s.closed != 0 {
		return false
	}
	if s.phase == .Trailers && !s.finalChunk { return false }
	if s.phase == .Done {
		if s.remaining != 0 || !s.accepted || !s.sent { return false }
		if s.chunked && !s.finalChunk { return false }
	}
	return true
}
