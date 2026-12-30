#+build darwin
// Replay of ITF traces of odin/s3/multipart/upload.qnt against the real upload
// controller (s3.Ctl), the same controller both public upload paths use.
//
//   out="$(mise exec -- raven home --create)"
//   mise exec -- odin build odin/s3/multipart/replay -out:"$out/s3-multipart/replay"
//   "$out/s3-multipart/replay" "$out/s3-multipart/"*.itf.json
//
// State 0 must be the model's init state. Its configuration record (cfg_mode,
// known, size, needs_check, workers, create_only) plus the model capacities below are the
// only inputs to s3.ctl_init. Every later state is decoded for its operation and inputs
// only (op, in_part, in_n, in_flag, in_flag2, in_res, in_cause). The driver
// applies the matching s3.Ctl_Event and requires the controller to accept it,
// because the model recorded the action as taken. It then compares every
// observable of the real controller (phase, session, issued/acked/dead
// identities, in-flight slots, bytes, carry, retries, cancellation, cause,
// effect, abort, counters, eof/verification) with the traced state and
// recomputes safety independently of both the model and s3.ctl_safe. Actual
// values always come from the controller, never from the expected fields.
//
// Exit status: 0 when every trace replays, 1 on the first divergence or on a
// trace that does not decode, 2 on usage, 3 on a leak or a bad free.
package main

import "core:fmt"
import "core:os"
import q "../../../../quint-odin"
import s3 "../.."

// Capacities of the model (upload.qnt: MAXP, D, W, RETRIES).
MODEL_MAXP :: 3
MODEL_D :: 2
MODEL_W :: 2
MODEL_RETRIES :: 1

// ---------------------------------------------------------------------------------------
// Names (the model's string enums)
// ---------------------------------------------------------------------------------------

phase_name :: proc(p: s3.Ctl_Phase) -> string {
	switch p {
	case .Init: return "init"
	case .Ready: return "ready"
	case .Single_Put: return "single_put"
	case .Creating: return "creating"
	case .Parts: return "parts"
	case .Completing: return "completing"
	case .Draining: return "draining"
	case .Aborting: return "aborting"
	case .Succeeded: return "succeeded"
	case .Failed: return "failed"
	}
	return "?"
}

session_name :: proc(s: s3.Ctl_Session) -> string {
	switch s {
	case .None: return "none"
	case .Armed: return "armed"
	case .Unknown: return "unknown"
	case .Disarmed: return "disarmed"
	}
	return "?"
}

cause_name :: proc(c: s3.Ctl_Cause) -> string {
	switch c {
	case .None: return "none"
	case .Denied: return "denied"
	case .Invalid: return "invalid"
	case .Source_Io: return "source_io"
	case .Source_Changed: return "source_changed"
	case .Cancelled: return "cancelled"
	case .Limit: return "limit"
	case .Rejected: return "rejected"
	case .Exhausted: return "exhausted"
	case .Ambiguous: return "ambiguous"
	case .Local: return "local"
	}
	return "?"
}

effect_name :: proc(e: s3.Upload_Effect) -> string {
	switch e {
	case .None: return "none"
	case .Session_Unknown: return "session_unknown"
	case .Commit_Unknown: return "commit_unknown"
	case .Committed: return "committed"
	}
	return "?"
}

write_name :: proc(w: s3.Write_Effect) -> string {
	switch w {
	case .None: return "none"
	case .Unknown: return "unknown"
	case .Committed: return "committed"
	}
	return "?"
}

abort_name :: proc(a: s3.Upload_Abort) -> string {
	switch a {
	case .Unneeded: return "unneeded"
	case .Succeeded: return "succeeded"
	case .Failed: return "failed"
	case .Unknown: return "unknown"
	}
	return "?"
}

mode_name :: proc(m: s3.Upload_Mode) -> string {
	switch m {
	case .Single: return "single"
	case .Multipart: return "multi"
	case .Probe: return "probe"
	}
	return "?"
}

cause_of :: proc(s: string) -> (c: s3.Ctl_Cause, ok: bool) {
	for i in s3.Ctl_Cause {
		if cause_name(i) == s {
			return i, true
		}
	}
	return .None, false
}

res_of :: proc(s: string) -> (r: s3.Xfer_Result, ok: bool) {
	switch s {
	case "ok": return .Ok, true
	case "retryable": return .Retryable, true
	case "rejected": return .Rejected, true
	case "lost": return .Lost, true
	case "local": return .Local, true
	}
	return .Ok, false
}

op_name :: proc(op: s3.Ctl_Op) -> string {
	switch op {
	case .Authorize: return "authorize"
	case .Probe: return "probe"
	case .Begin_Create: return "begin_create"
	case .Create_Result: return "create_result"
	case .Dispatch: return "dispatch"
	case .End_Input: return "end_input"
	case .Source_Check: return "source_check"
	case .Overflow: return "overflow"
	case .Part_Ack: return "part_ack"
	case .Part_Retry: return "part_retry"
	case .Part_Fail: return "part_fail"
	case .Local_Fail: return "local_fail"
	case .Cancel: return "cancel"
	case .Begin_Complete: return "begin_complete"
	case .Complete_Result: return "complete_result"
	case .Single_Result: return "single_result"
	case .Abort_Result: return "abort_result"
	case .Commit_Local: return "commit_local"
	}
	return "?"
}

op_of :: proc(s: string) -> (op: s3.Ctl_Op, ok: bool) {
	for o in s3.Ctl_Op {
		if op_name(o) == s {
			return o, true
		}
	}
	return .Authorize, false
}

// event_of decodes the inputs of a non-init state. Out-of-range values are
// malformed input, not divergences.
event_of :: proc(e: ^Exp) -> (ev: s3.Ctl_Event, ok: bool) {
	op, op_ok := op_of(e.op)
	res, res_ok := res_of(e.in_res)
	cause, cause_ok := cause_of(e.in_cause)
	if !op_ok || !res_ok || !cause_ok || e.in_part < 0 || e.in_part > 1000 || e.in_n < 0 {
		return {}, false
	}
	return s3.Ctl_Event{
		op = op,
		flag = e.in_flag,
		flag2 = e.in_flag2,
		part = u32(e.in_part),
		n = u64(e.in_n),
		res = res,
		cause = cause,
	}, true
}

config_of :: proc(e: ^Exp) -> (cfg: s3.Ctl_Config, ok: bool) {
	mode: s3.Upload_Mode
	switch e.cfg_mode {
	case "single": mode = .Single
	case "multi": mode = .Multipart
	case "probe": mode = .Probe
	case: return {}, false
	}
	if e.size < 0 || e.workers < 1 || e.workers > MODEL_W {
		return {}, false
	}
	cfg = s3.Ctl_Config{
		mode = mode,
		known = e.known,
		size = u64(e.size),
		part_size = MODEL_D,
		max_parts = MODEL_MAXP,
		workers = e.workers,
		retries = MODEL_RETRIES,
		needs_check = e.needs_check,
		create_only = e.create_only,
	}
	if e.known && mode == .Multipart {
		cfg.part_count = u32(s3.ceil_div(u64(e.size), MODEL_D))
	}
	return cfg, true
}

// ---------------------------------------------------------------------------------------
// Comparison
// ---------------------------------------------------------------------------------------

popcount :: proc(m: u32) -> int {
	n := 0
	x := m
	for x != 0 {
		n += int(x & 1)
		x >>= 1
	}
	return n
}

// identities reads the issued/acked/dead sets back from the controller.
identities :: proc(c: ^s3.Ctl) -> (issued, acked, dead: u32) {
	for st, idx in c.parts {
		bit := u32(1) << u32(idx + 1)
		switch st {
		case .Pending:
		case .Issued:
			issued |= bit
		case .Acked:
			issued |= bit
			acked |= bit
		case .Dead:
			issued |= bit
			dead |= bit
		}
	}
	return
}

// independent_safe recomputes the safety conditions from the observable
// identities and counters alone (neither the model nor s3.ctl_safe).
independent_safe :: proc(c: ^s3.Ctl) -> bool {
	iss, ack, dead := identities(c)
	n := int(c.issued)
	if n > MODEL_MAXP || iss != ((u32(1) << u32(n + 1)) - 2) {
		return false
	}
	if ack &~ iss != 0 || dead &~ iss != 0 || ack & dead != 0 {
		return false
	}
	live := iss &~ ack &~ dead
	if c.in_flight != popcount(live) || c.in_flight > c.cfg.workers || c.cfg.workers > MODEL_W ||
	   int(c.acked) != popcount(ack) {
		return false
	}
	if c.bytes > u64(n) * MODEL_D || c.aborts > 1 || c.completes > MODEL_RETRIES + 1 {
		return false
	}
	// Retry budgets: one logical request each, never beyond the client budget.
	for k in 0 ..< MODEL_MAXP {
		if k < len(c.part_tries) && int(c.part_tries[k]) > MODEL_RETRIES {
			return false
		}
	}
	if c.req_retries > MODEL_RETRIES || c.attempts > MODEL_RETRIES + 1 {
		return false
	}
	// Evidence flags: verification needs the end of input; a completion needs both.
	if c.verified && !c.eof_seen {
		return false
	}
	if c.completes > 0 && (!c.eof_seen || !c.verified) {
		return false
	}
	// An unknown session and its effect go together.
	if (c.session == .Unknown) != (c.effect == .Session_Unknown) {
		return false
	}
	if c.session == .Unknown && !c.failed {
		return false
	}
	// A cleanup record needs a failure, exactly one abort and no commit.
	if c.abort != .Unneeded && (!c.failed || c.aborts != 1 || c.effect == .Committed) {
		return false
	}
	terminal := c.phase == .Succeeded || c.phase == .Failed
	if terminal && (c.in_flight != 0 || c.session == .Armed) {
		return false
	}
	// A commit never meets cleanup. The only failed commit is the terminal
	// post-commit local failure, which disarmed the session and never aborted.
	if c.effect == .Committed && (c.abort != .Unneeded || c.session == .Armed) {
		return false
	}
	if c.effect == .Committed && c.failed &&
	   (c.phase != .Failed || c.cause != .Local || c.aborts != 0 || c.session == .Armed) {
		return false
	}
	if c.phase == .Succeeded && (c.failed || c.effect != .Committed) {
		return false
	}
	if c.phase == .Aborting && (c.in_flight != 0 || c.session != .Armed) {
		return false
	}
	if !c.authorized && (c.issued != 0 || c.session != .None) {
		return false
	}
	if c.completes > 0 && (c.acked != c.issued || dead != 0) {
		return false
	}
	// Progress counts each acknowledged part once, with its own length.
	acked_bytes := u64(0)
	for k in 1 ..= MODEL_MAXP {
		if ack & (u32(1) << u32(k)) != 0 { acked_bytes += length_of(c, k) }
	}
	if c.acked_bytes != acked_bytes {
		return false
	}
	// A committing request that may have worked is not reported as "nothing happened".
	if c.write != .None && !c.cfg.create_only {
		return false
	}
	return !(c.failed && c.write == .Unknown) || c.effect == .Commit_Unknown
}

// length_of is the length of part k, read off the bytes issued so far: only the last part may be short.
length_of :: proc(c: ^s3.Ctl, k: int) -> u64 {
	n := int(c.issued)
	if k > n { return 0 }
	return MODEL_D if k < n else c.bytes - u64(n - 1) * MODEL_D
}

PART_OPS :: bit_set[s3.Ctl_Op]{.Dispatch, .Part_Ack, .Part_Retry, .Part_Fail}
RESULT_OPS :: bit_set[s3.Ctl_Op]{.Create_Result, .Complete_Result, .Single_Result, .Abort_Result}

// other_events tries every event on a copy of the controller, also those that the
// model does not allow here: a trace alone would not show a guard that lets too
// much pass. A refused event changes nothing and an accepted one stays safe. The
// result names the first event for which this is not so.
other_events :: proc(c: ^s3.Ctl) -> string {
	parts: [MODEL_MAXP]s3.Ctl_Part
	tries: [MODEL_MAXP]u32
	if len(c.parts) > MODEL_MAXP || len(c.part_tries) != len(c.parts) { return "too many parts" }
	for op in s3.Ctl_Op {
		for flags in 0 ..< 4 {
			for res in s3.Xfer_Result {
				for part in 0 ..= u32(MODEL_MAXP + 1) {
					for n in 0 ..= u64(MODEL_D + 1) {
						// Each operation gets only the inputs that it reads.
						if op != .Dispatch && (n > 0 || flags > 1) { continue }
						if part > 0 && op not_in PART_OPS { continue }
						if res != .Ok && op not_in RESULT_OPS { continue }
						try := c^
						try.parts, try.part_tries = parts[:len(c.parts)], tries[:len(c.parts)]
						copy(try.parts, c.parts)
						copy(try.part_tries, c.part_tries)
						ev := s3.Ctl_Event{op = op, flag = flags & 1 != 0, flag2 = flags & 2 != 0, part = part, n = n, res = res}
						good: bool
						if s3.ctl_apply(&try, ev) {
							good = independent_safe(&try) && s3.ctl_safe(&try)
						} else {
							good = same(&try, c)
						}
						if !good { return fmt.tprintf("%v", ev) }
					}
				}
			}
		}
	}
	return ""
}

// same compares two controllers with their parts, not with the addresses of them.
same :: proc(a, b: ^s3.Ctl) -> bool {
	if len(a.parts) != len(b.parts) || len(a.part_tries) != len(b.part_tries) { return false }
	for p, i in a.parts { if p != b.parts[i] { return false } }
	for n, i in a.part_tries { if n != b.part_tries[i] { return false } }
	return a.cfg == b.cfg && a.mode == b.mode && a.phase == b.phase && a.session == b.session &&
		a.authorized == b.authorized && a.failed == b.failed && a.cause == b.cause && a.effect == b.effect &&
		a.abort == b.abort && a.cancelled == b.cancelled && a.eof_seen == b.eof_seen && a.verified == b.verified &&
		a.carry == b.carry && a.issued == b.issued && a.acked == b.acked && a.in_flight == b.in_flight &&
		a.bytes == b.bytes && a.attempts == b.attempts && a.req_retries == b.req_retries &&
		a.completes == b.completes && a.aborts == b.aborts && a.write == b.write && a.acked_bytes == b.acked_bytes
}

compare :: proc(state: ^State, e: Exp, diffs: ^[dynamic]q.Field_Diff) -> bool {
	c := &state.c
	q.check_field(diffs, "phase", e.phase, phase_name(c.phase))
	q.check_field(diffs, "session", e.session, session_name(c.session))
	q.check_field(diffs, "cause", e.cause, cause_name(c.cause))
	q.check_field(diffs, "effect", e.effect, effect_name(c.effect))
	q.check_field(diffs, "abort", e.abort, abort_name(c.abort))
	q.check_field(diffs, "mode", e.mode, mode_name(c.mode))
	q.check_field(diffs, "known", e.known, c.cfg.known)
	q.check_field(diffs, "size", e.size, int(c.cfg.size))
	q.check_field(diffs, "needs_check", e.needs_check, c.cfg.needs_check)
	q.check_field(diffs, "workers", e.workers, c.cfg.workers)
	q.check_field(diffs, "authorized", e.authorized, c.authorized)
	q.check_field(diffs, "failed", e.failed, c.failed)
	q.check_field(diffs, "cancelled", e.cancelled, c.cancelled)
	q.check_field(diffs, "eof_seen", e.eof_seen, c.eof_seen)
	q.check_field(diffs, "verified", e.verified, c.verified)
	q.check_field(diffs, "carry", e.carry, c.carry)
	q.check_field(diffs, "issued_n", e.issued_n, int(c.issued))
	q.check_field(diffs, "acked_n", e.acked_n, int(c.acked))
	q.check_field(diffs, "in_flight", e.in_flight, c.in_flight)
	q.check_field(diffs, "bytes", e.bytes, int(c.bytes))
	q.check_field(diffs, "attempts", e.attempts, c.attempts)
	q.check_field(diffs, "req_retries", e.req_retries, c.req_retries)
	q.check_field(diffs, "completes", e.completes, c.completes)
	q.check_field(diffs, "aborts", e.aborts, c.aborts)
	q.check_field(diffs, "create_only", e.create_only, c.cfg.create_only)
	q.check_field(diffs, "write", e.write, write_name(c.write))
	q.check_field(diffs, "acked_bytes", e.acked_bytes, int(c.acked_bytes))
	iss, ack, dead := identities(c)
	q.check_field(diffs, "issued_set", e.issued_set, iss)
	q.check_field(diffs, "acked_set", e.acked_set, ack)
	q.check_field(diffs, "dead_set", e.dead_set, dead)
	for k in 1 ..= MODEL_MAXP {
		got := 0
		if k <= len(c.part_tries) {
			got = int(c.part_tries[k - 1])
		}
		q.check_field(diffs, fmt.tprintf("part_tries[%d]", k), e.tries[k], got)
		q.check_field(diffs, fmt.tprintf("lens[%d]", k), e.lens[k], int(length_of(c, k)))
	}
	q.check_field(diffs, "ctl_safe", true, s3.ctl_safe(c))
	q.check_field(diffs, "independent safety", true, independent_safe(c))
	q.check_field(diffs, "other events", "", other_events(c))
	return len(diffs) == 0
}

// ---------------------------------------------------------------------------------------
// Trace driver
// ---------------------------------------------------------------------------------------

State :: struct {
	c:      s3.Ctl,
	inited: bool,
}

apply_init :: proc(s: ^State, act: Action) -> bool {
	cfg, is_init := act.(s3.Ctl_Config)
	if !is_init { return false }
	s.inited = s3.ctl_init(&s.c, cfg, context.allocator) == .None
	return s.inited
}

// The model recorded the event as taken, so the controller has to accept it.
apply_step :: proc(s: ^State, act: Action) -> bool {
	ev, is_event := act.(s3.Ctl_Event)
	return is_event && s3.ctl_apply(&s.c, ev)
}

cleanup :: proc(s: ^State) {
	if s.inited { s3.ctl_destroy(&s.c, context.allocator) }
	s^ = {}
}

action_name :: proc(act: Action) -> string {
	if ev, is_event := act.(s3.Ctl_Event); is_event { return op_name(ev.op) }
	return "init"
}

Driver :: q.Driver(State, Exp, Action)

driver :: proc() -> Driver {
	return {
		name            = "s3-multipart",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
}

main :: proc() {
	os.exit(q.run_cli(driver()))
}
