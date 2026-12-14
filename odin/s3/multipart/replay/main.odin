#+build darwin
// Replay of ITF traces of odin/s3/multipart/upload.qnt against the real upload
// controller (s3.Ctl), the same controller both public upload paths use.
//
//   mise exec -- odin build odin/s3/multipart/replay -out:.raven/s3-multipart/replay
//   .raven/s3-multipart/replay .raven/s3-multipart/*.itf.json
//
// State 0 must be the model's init state. Its configuration record (cfg_mode,
// known, size, needs_check, workers) plus the model capacities below are the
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
// Exit status: 0 when every trace replays, 1 on the first divergence, 2 on
// usage or decoding errors (malformed trace, unknown operation, bad types).
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import s3 "../.."

// Capacities of the model (upload.qnt: MAXP, D, W, RETRIES).
MODEL_MAXP :: 3
MODEL_D :: 2
MODEL_W :: 2
MODEL_RETRIES :: 1

// Exp is one decoded trace state. Strings are copies owned by the temp arena.
Exp :: struct {
	op:                                                        string,
	in_part, in_n:                                             int,
	in_flag, in_flag2:                                         bool,
	in_res, in_cause:                                          string,
	cfg_mode, mode, phase, session, cause, effect, abort:      string,
	known, needs_check, authorized, failed, cancelled:         bool,
	eof_seen, verified, carry:                                 bool,
	size, issued_n, acked_n, in_flight, bytes:                 int,
	attempts, req_retries, completes, aborts:                  int,
	workers:                                                   int,
	issued_set, acked_set, dead_set:                           u32, // bit i = part i
	tries:                                                     [32]int,
}

// ---------------------------------------------------------------------------------------
// ITF decoding
// ---------------------------------------------------------------------------------------

Rd :: struct {
	ok: bool,
}

as_int :: proc(v: json.Value) -> (n: int, ok: bool) {
	#partial switch x in v {
	case json.Integer:
		return int(x), true
	case json.Float:
		if f64(i64(x)) == f64(x) {
			return int(x), true
		}
	case json.Object:
		if s, is_s := x["#bigint"].(json.String); is_s {
			return strconv.parse_int(string(s))
		}
	}
	return 0, false
}

rd_int :: proc(r: ^Rd, o: json.Object, k: string) -> int {
	n, ok := as_int(o[k])
	if !ok {
		r.ok = false
	}
	return n
}

rd_bool :: proc(r: ^Rd, o: json.Object, k: string) -> bool {
	b, ok := o[k].(json.Boolean)
	if !ok {
		r.ok = false
	}
	return bool(b)
}

rd_str :: proc(r: ^Rd, o: json.Object, k: string) -> string {
	s, ok := o[k].(json.String)
	if !ok {
		r.ok = false
		return ""
	}
	// Copy: the parsed document is borrowed.
	return strings.clone(string(s), context.temp_allocator)
}

// rd_set decodes {"#set": [ints]} into a bit mask of part numbers 1..30.
rd_set :: proc(r: ^Rd, o: json.Object, k: string) -> u32 {
	obj, is_obj := o[k].(json.Object)
	arr, is_arr := obj["#set"].(json.Array)
	if !is_obj || !is_arr {
		r.ok = false
		return 0
	}
	mask: u32
	for item in arr {
		n, ok := as_int(item)
		if !ok || n < 1 || n > 30 {
			r.ok = false
			return 0
		}
		// A set cannot list an element twice.
		if mask & (u32(1) << u32(n)) != 0 {
			r.ok = false
			return 0
		}
		mask |= u32(1) << u32(n)
	}
	return mask
}

// rd_tries decodes {"#map": [[part, count], ...]}.
rd_tries :: proc(r: ^Rd, o: json.Object, k: string, out: ^[32]int) {
	obj, is_obj := o[k].(json.Object)
	arr, is_arr := obj["#map"].(json.Array)
	if !is_obj || !is_arr {
		r.ok = false
		return
	}
	seen: u32
	for item in arr {
		kv, is_kv := item.(json.Array)
		if !is_kv || len(kv) != 2 {
			r.ok = false
			return
		}
		key, kok := as_int(kv[0])
		val, vok := as_int(kv[1])
		if !kok || !vok || key < 1 || key > 30 || val < 0 {
			r.ok = false
			return
		}
		// A map cannot bind a key twice.
		if seen & (u32(1) << u32(key)) != 0 {
			r.ok = false
			return
		}
		seen |= u32(1) << u32(key)
		out[key] = val
	}
}

decode_state :: proc(v: json.Value) -> (e: Exp, ok: bool) {
	top, is_obj := v.(json.Object)
	if !is_obj {
		return {}, false
	}
	st, is_st := top["st"].(json.Object)
	if !is_st {
		return {}, false
	}
	r := Rd{ok = true}
	e.op = rd_str(&r, top, "op")
	e.in_part = rd_int(&r, top, "in_part")
	e.in_n = rd_int(&r, top, "in_n")
	e.in_flag = rd_bool(&r, top, "in_flag")
	e.in_flag2 = rd_bool(&r, top, "in_flag2")
	e.in_res = rd_str(&r, top, "in_res")
	e.in_cause = rd_str(&r, top, "in_cause")

	e.cfg_mode = rd_str(&r, st, "cfg_mode")
	e.mode = rd_str(&r, st, "mode")
	e.phase = rd_str(&r, st, "phase")
	e.session = rd_str(&r, st, "session")
	e.cause = rd_str(&r, st, "cause")
	e.effect = rd_str(&r, st, "effect")
	e.abort = rd_str(&r, st, "abort")
	e.known = rd_bool(&r, st, "known")
	e.needs_check = rd_bool(&r, st, "needs_check")
	e.authorized = rd_bool(&r, st, "authorized")
	e.failed = rd_bool(&r, st, "failed")
	e.cancelled = rd_bool(&r, st, "cancelled")
	e.eof_seen = rd_bool(&r, st, "eof_seen")
	e.verified = rd_bool(&r, st, "verified")
	e.carry = rd_bool(&r, st, "carry")
	e.size = rd_int(&r, st, "size")
	e.issued_n = rd_int(&r, st, "issued_n")
	e.acked_n = rd_int(&r, st, "acked_n")
	e.in_flight = rd_int(&r, st, "in_flight")
	e.bytes = rd_int(&r, st, "bytes")
	e.attempts = rd_int(&r, st, "attempts")
	e.req_retries = rd_int(&r, st, "req_retries")
	e.completes = rd_int(&r, st, "completes")
	e.aborts = rd_int(&r, st, "aborts")
	e.workers = rd_int(&r, st, "workers")
	e.issued_set = rd_set(&r, st, "issued_set")
	e.acked_set = rd_set(&r, st, "acked_set")
	e.dead_set = rd_set(&r, st, "dead_set")
	rd_tries(&r, st, "part_tries", &e.tries)
	return e, r.ok
}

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

op_of :: proc(s: string) -> (op: s3.Ctl_Op, ok: bool) {
	switch s {
	case "authorize": return .Authorize, true
	case "probe": return .Probe, true
	case "begin_create": return .Begin_Create, true
	case "create_result": return .Create_Result, true
	case "dispatch": return .Dispatch, true
	case "end_input": return .End_Input, true
	case "source_check": return .Source_Check, true
	case "overflow": return .Overflow, true
	case "part_ack": return .Part_Ack, true
	case "part_retry": return .Part_Retry, true
	case "part_fail": return .Part_Fail, true
	case "local_fail": return .Local_Fail, true
	case "cancel": return .Cancel, true
	case "begin_complete": return .Begin_Complete, true
	case "complete_result": return .Complete_Result, true
	case "single_result": return .Single_Result, true
	case "abort_result": return .Abort_Result, true
	case "commit_local": return .Commit_Local, true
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
	}
	if e.known && mode == .Multipart {
		cfg.part_count = u32(s3.ceil_div(u64(e.size), MODEL_D))
	}
	return cfg, true
}

// ---------------------------------------------------------------------------------------
// Comparison
// ---------------------------------------------------------------------------------------

Rp :: struct {
	label:  string,
	index:  int,
	op:     string,
	failed: bool,
}

diverge :: proc(r: ^Rp, field: string, want, got: any) {
	if r.failed {
		return
	}
	r.failed = true
	fmt.eprintfln("DIVERGE %s state %d (op %s): %s expected %v, controller has %v", r.label, r.index, r.op, field, want, got)
}

ne_s :: proc(r: ^Rp, field, want, got: string) {
	if want != got {
		diverge(r, field, want, got)
	}
}

ne_i :: proc(r: ^Rp, field: string, want, got: int) {
	if want != got {
		diverge(r, field, want, got)
	}
}

ne_b :: proc(r: ^Rp, field: string, want, got: bool) {
	if want != got {
		diverge(r, field, want, got)
	}
}

ne_m :: proc(r: ^Rp, field: string, want, got: u32) {
	if want != got {
		diverge(r, field, want, got)
	}
}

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
	return true
}

compare :: proc(r: ^Rp, e: ^Exp, c: ^s3.Ctl) {
	ne_s(r, "phase", e.phase, phase_name(c.phase))
	ne_s(r, "session", e.session, session_name(c.session))
	ne_s(r, "cause", e.cause, cause_name(c.cause))
	ne_s(r, "effect", e.effect, effect_name(c.effect))
	ne_s(r, "abort", e.abort, abort_name(c.abort))
	ne_s(r, "mode", e.mode, mode_name(c.mode))
	ne_b(r, "known", e.known, c.cfg.known)
	ne_i(r, "size", e.size, int(c.cfg.size))
	ne_b(r, "needs_check", e.needs_check, c.cfg.needs_check)
	ne_i(r, "workers", e.workers, c.cfg.workers)
	ne_b(r, "authorized", e.authorized, c.authorized)
	ne_b(r, "failed", e.failed, c.failed)
	ne_b(r, "cancelled", e.cancelled, c.cancelled)
	ne_b(r, "eof_seen", e.eof_seen, c.eof_seen)
	ne_b(r, "verified", e.verified, c.verified)
	ne_b(r, "carry", e.carry, c.carry)
	ne_i(r, "issued_n", e.issued_n, int(c.issued))
	ne_i(r, "acked_n", e.acked_n, int(c.acked))
	ne_i(r, "in_flight", e.in_flight, c.in_flight)
	ne_i(r, "bytes", e.bytes, int(c.bytes))
	ne_i(r, "attempts", e.attempts, c.attempts)
	ne_i(r, "req_retries", e.req_retries, c.req_retries)
	ne_i(r, "completes", e.completes, c.completes)
	ne_i(r, "aborts", e.aborts, c.aborts)
	iss, ack, dead := identities(c)
	ne_m(r, "issued_set", e.issued_set, iss)
	ne_m(r, "acked_set", e.acked_set, ack)
	ne_m(r, "dead_set", e.dead_set, dead)
	for k in 1 ..= MODEL_MAXP {
		got := 0
		if k <= len(c.part_tries) {
			got = int(c.part_tries[k - 1])
		}
		ne_i(r, fmt.tprintf("part_tries[%d]", k), e.tries[k], got)
	}
	if !s3.ctl_safe(c) {
		diverge(r, "ctl_safe", true, false)
	}
	if !independent_safe(c) {
		diverge(r, "independent safety", true, false)
	}
}

// ---------------------------------------------------------------------------------------
// Trace driver
// ---------------------------------------------------------------------------------------

replay_doc :: proc(label: string, data: []u8) -> (code: int) {
	root, perr := json.parse(data, parse_integers = true)
	if perr != .None {
		fmt.eprintfln("%s: unparsable ITF: %v", label, perr)
		return 2
	}
	defer json.destroy_value(root)
	doc, is_doc := root.(json.Object)
	states, has_states := doc["states"].(json.Array)
	if !is_doc || !has_states || len(states) == 0 {
		fmt.eprintfln("%s: not an ITF trace", label)
		return 2
	}

	c: s3.Ctl
	inited := false
	defer if inited {
		s3.ctl_destroy(&c, context.allocator)
	}
	for sv, i in states {
		e, dok := decode_state(sv)
		if !dok {
			fmt.eprintfln("%s: state %d does not decode", label, i)
			return 2
		}
		rp := Rp{label = label, index = i, op = e.op}
		if i == 0 {
			if e.op != "init" {
				fmt.eprintfln("%s: the first state must be init, got %q", label, e.op)
				return 2
			}
			cfg, cok := config_of(&e)
			if !cok {
				fmt.eprintfln("%s: bad configuration in the init state", label)
				return 2
			}
			if ierr := s3.ctl_init(&c, cfg, context.allocator); ierr != .None {
				fmt.eprintfln("%s: ctl_init failed: %v", label, ierr)
				return 2
			}
			inited = true
		} else {
			if e.op == "init" {
				fmt.eprintfln("%s: state %d repeats init", label, i)
				return 2
			}
			ev, eok := event_of(&e)
			if !eok {
				fmt.eprintfln("%s: state %d has unknown or out-of-range inputs", label, i)
				return 2
			}
			if !s3.ctl_apply(&c, ev) {
				diverge(&rp, "action accepted", true, false)
			}
		}
		compare(&rp, &e, &c)
		if rp.failed {
			fmt.eprintfln("FAIL %s at state %d (op %s)", label, i, e.op)
			return 1
		}
	}
	fmt.printfln("ok   %s: %d states replayed", label, len(states))
	return 0
}

replay_trace :: proc(path: string) -> int {
	data, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil {
		fmt.eprintfln("cannot read %s", path)
		return 2
	}
	defer delete(data)
	return replay_doc(path, data)
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: replay TRACE.itf.json...")
		os.exit(2)
	}
	for path in os.args[1:] {
		code := replay_trace(path)
		free_all(context.temp_allocator)
		if code != 0 {
			os.exit(code)
		}
	}
}
