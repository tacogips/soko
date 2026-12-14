package s3

// Pure transition function mirroring specs/s3.qnt. It performs no I/O and
// shares no code with the client; tests replay the model's action sequences
// against it and explore every small instance exhaustively. The Quint model
// uses the same bounds.

M_PAGES :: 3 // page budget
M_RETRIES :: 1 // retries per request
M_TOKENS :: 2 // distinct cursor ids 1..M_TOKENS; 0 means missing

M_Kind :: enum {
	Bytes,
	File,
	List,
}

M_Phase :: enum {
	Init,
	Validated,
	Authorized,
	Signed,
	Sent,
	Accepted,
	Complete,
	Closed,
	Cleanup, // an owned stage must be unlinked before the next phase
	Done,
	Failed,
}

M_Outcome :: enum {
	Pending,
	Success,
	Rejected, // validation or head rejection
	Denied, // capability denied
	Trust, // TLS or policy failure, never retried
	Exhausted, // retries or pages used up
	Cycle,
	Missing_Token,
	Io_Failed, // body, close, rename or cleanup failure
}

M_Stage :: enum {
	None,
	Owned,
	Orphaned, // unlink failed, reported through cleanup_failed
}

M_Op :: enum {
	Validate_Ok,
	Validate_Bad,
	Authorize_Ok,
	Authorize_Denied,
	Stage_Create,
	Sign,
	Send,
	Trust_Fail,
	Transient_Fail,
	Head_Accept,
	Head_Reject,
	Write_Body,
	Body_Ok,
	Body_Bad,
	Finish,
	Page_Accept,
	Close_Ok,
	Close_Fail,
	Rename_Ok,
	Rename_Fail,
	Unlink_Ok,
	Unlink_Fail,
}

M_State :: struct {
	kind:           M_Kind,
	phase:          M_Phase,
	outcome:        M_Outcome,
	signed_mode:    bool, // policy: never downgraded
	authorized:     bool,
	fresh_sig:      bool,
	exchanges:      int,
	retries_left:   int,
	pages_used:     int,
	history:        [M_PAGES]int, // cursor ids in use order
	hist_len:       int,
	accepted:       bool,
	wrote:          bool,
	count_ok:       bool,
	closed:         bool,
	published:      bool,
	stage:          M_Stage,
	cleanup_failed: bool,
	complete_list:  bool,
	pending_retry:  bool,
}

m_init :: proc(kind: M_Kind) -> M_State {
	return M_State{kind = kind, phase = .Init, signed_mode = true, retries_left = M_RETRIES}
}

m_terminal :: proc(s: M_State) -> bool {
	return s.phase == .Done || s.phase == .Failed
}

// enter_cleanup records the cause and discards an owned stage. With no stage
// the next phase is immediate; otherwise Cleanup waits for an unlink result.
@(private = "file")
enter_cleanup :: proc(s: M_State, out: M_Outcome, retry: bool) -> M_State {
	r := s
	r.accepted = false
	r.wrote = false
	r.count_ok = false
	if !retry { r.outcome = out }
	r.pending_retry = retry
	if s.stage == .Owned {
		r.phase = .Cleanup
		return r
	}
	return leave_cleanup(r)
}

@(private = "file")
leave_cleanup :: proc(s: M_State) -> M_State {
	r := s
	if r.pending_retry {
		r.pending_retry = false
		r.phase = .Authorized
		return r
	}
	r.phase = .Failed
	return r
}

// fail_attempt handles a retryable failure of one exchange: replay when the
// budget allows, otherwise report exhaustion. The failed sink is discarded.
@(private = "file")
fail_attempt :: proc(s: M_State) -> M_State {
	if s.retries_left > 0 {
		r := s
		r.retries_left -= 1
		return enter_cleanup(r, .Pending, true)
	}
	return enter_cleanup(s, .Exhausted, false)
}

m_step :: proc(s: M_State, op: M_Op, token: int, truncated: bool) -> (M_State, bool) {
	r := s
	switch op {
	case .Validate_Ok:
		if s.phase != .Init { return s, false }
		r.phase = .Validated
	case .Validate_Bad:
		if s.phase != .Init { return s, false }
		r.phase = .Failed
		r.outcome = .Rejected
	case .Authorize_Ok:
		if s.phase != .Validated { return s, false }
		r.phase = .Authorized
		r.authorized = true
	case .Authorize_Denied:
		if s.phase != .Validated { return s, false }
		r.phase = .Failed
		r.outcome = .Denied
	case .Stage_Create:
		if s.kind != .File || s.phase != .Authorized || s.stage != .None { return s, false }
		r.stage = .Owned
	case .Sign:
		if s.phase != .Authorized || !s.authorized { return s, false }
		if s.kind == .File && s.stage != .Owned { return s, false }
		r.phase = .Signed
		r.fresh_sig = true
	case .Send:
		if s.phase != .Signed || !s.authorized || !s.fresh_sig { return s, false }
		r.phase = .Sent
		r.exchanges += 1
		r.fresh_sig = false
	case .Trust_Fail:
		if s.phase != .Sent { return s, false }
		r = enter_cleanup(s, .Trust, false)
	case .Transient_Fail:
		if s.phase != .Sent && s.phase != .Accepted { return s, false }
		r = fail_attempt(s)
	case .Head_Accept:
		if s.phase != .Sent { return s, false }
		r.phase = .Accepted
		r.accepted = true
	case .Head_Reject:
		if s.phase != .Sent { return s, false }
		r = enter_cleanup(s, .Rejected, false)
	case .Write_Body:
		if s.phase != .Accepted || !s.accepted { return s, false }
		r.wrote = true
	case .Body_Ok:
		if s.phase != .Accepted { return s, false }
		r.phase = .Complete
		r.count_ok = true
	case .Body_Bad:
		// Wrong decoded count after a valid head: no retry, never published.
		if s.phase != .Accepted { return s, false }
		r = enter_cleanup(s, .Io_Failed, false)
	case .Finish:
		if s.phase != .Complete || s.kind != .Bytes { return s, false }
		r.phase = .Done
		r.outcome = .Success
	case .Page_Accept:
		if s.phase != .Complete || s.kind != .List || token < 0 || token > M_TOKENS { return s, false }
		r.pages_used += 1
		if !truncated {
			r.phase = .Done
			r.outcome = .Success
			r.complete_list = true
			break
		}
		if token == 0 {
			r = enter_cleanup(r, .Missing_Token, false)
			break
		}
		for i in 0 ..< s.hist_len {
			if s.history[i] == token {
				r = enter_cleanup(r, .Cycle, false)
				return r, true
			}
		}
		if r.pages_used >= M_PAGES {
			r = enter_cleanup(r, .Exhausted, false)
			break
		}
		r.history[r.hist_len] = token
		r.hist_len += 1
		r.phase = .Authorized
		r.retries_left = M_RETRIES
		r.accepted, r.wrote, r.count_ok = false, false, false
	case .Close_Ok:
		if s.phase != .Complete || s.kind != .File { return s, false }
		r.phase = .Closed
		r.closed = true
	case .Close_Fail:
		if s.phase != .Complete || s.kind != .File { return s, false }
		r = enter_cleanup(s, .Io_Failed, false)
	case .Rename_Ok:
		if s.phase != .Closed { return s, false }
		r.phase = .Done
		r.outcome = .Success
		r.published = true
		r.stage = .None
	case .Rename_Fail:
		if s.phase != .Closed { return s, false }
		r = enter_cleanup(s, .Io_Failed, false)
	case .Unlink_Ok:
		if s.phase != .Cleanup { return s, false }
		r.stage = .None
		r = leave_cleanup(r)
	case .Unlink_Fail:
		if s.phase != .Cleanup { return s, false }
		r.stage = .Orphaned
		r.cleanup_failed = true
		// A replay cannot proceed over an orphaned stage.
		if r.pending_retry {
			r.pending_retry = false
			r.outcome = .Io_Failed
		}
		r.phase = .Failed
	}
	return r, true
}

// m_safe is the invariant checked by the Quint spec and the exhaustive test.
m_safe :: proc(s: M_State) -> bool {
	if !s.signed_mode { return false }
	if s.exchanges > 0 && !s.authorized { return false }
	if s.exchanges > M_PAGES * (M_RETRIES + 1) { return false }
	if s.wrote && !s.accepted { return false }
	if s.hist_len > M_PAGES || s.pages_used > M_PAGES || s.retries_left < 0 || s.retries_left > M_RETRIES { return false }
	for i in 0 ..< s.hist_len {
		for j in i + 1 ..< s.hist_len { if s.history[i] == s.history[j] { return false } }
	}
	if s.outcome == .Success && s.kind == .List && !s.complete_list { return false }
	if s.published && !(s.closed && s.count_ok && s.kind == .File && s.phase == .Done && s.outcome == .Success) {
		return false
	}
	if m_terminal(s) && s.stage == .Owned { return false }
	if s.stage == .Orphaned && !s.cleanup_failed { return false }
	if s.phase == .Cleanup && s.stage != .Owned { return false }
	if s.phase == .Done && s.outcome != .Success { return false }
	if s.phase == .Failed && s.outcome == .Success { return false }
	return true
}
