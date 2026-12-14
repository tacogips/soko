#+build darwin
// Executable replay of ITF traces of specs/s3.qnt against the odin/s3 state
// machine (machine.odin: m_init / m_step / m_safe).
//
//   mise exec -- odin build odin/s3/replay -vet -vet-packages:main -out:.raven/s3/replay-bin
//   .raven/s3/replay-bin odin/s3/replay/traces/*.itf.json
//
// Real Quint traces (written below .raven, never checked in):
//
//   mkdir -p .raven/s3-replay && cd .raven/s3-replay && \
//   mise exec -- quint run ../../odin/s3/specs/s3.qnt --invariant=safe \
//       --max-samples=100 --n-traces=100 --max-steps=40 --seed=12345 --out-itf=gen.itf.json
//   cd ../.. && .raven/s3/replay-bin .raven/s3-replay/gen*.itf.json
//
//   (Quint 0.35: --n-traces needs --max-samples >= it, and an --out-itf path
//    starting with a dot is mangled when --n-traces > 1, so run it from inside
//    the output directory with a dot-free relative file name.)
//
// or through the Raven runner, which generates, replays and shrinks:
//
//   RAVEN_RUNNER=odin/s3/replay .raven/raven quint test odin/s3/specs/s3.qnt safe 100 60 12345
//
// What is compared. The trace supplies only the action: the post-state's
// `lastOp`, `lastTok`, `lastTr` and, at init, the nondeterministic `kind`. The
// driver runs that action on the real transition function and compares the
// whole resulting state (every field of `st`, cursor history included) with
// the traced state. The implementation state is never seeded from, or
// overwritten with, the expected values. In addition m_safe is evaluated on the
// implementation state after every step, independently of the model.
//
// Scope. m_step is the package's pure transition function: client.odin does
// not call it. The link between it and the real client is the scripted-client
// tests in client_test.odin (retry, cleanup, cursor cycle, orphaned stage). A
// replay failure therefore means the pure machine and the model diverged.
//
// Exit status: 0 every trace replays, 1 a divergence (step, action and field
// diffs are printed), 2 usage, 3 leaked memory.
package main

import "core:os"
import q "../../../vendor/raven/quint-odin"
import s3 ".."

// Machine is the implementation state the driver advances.
Machine :: struct {
	s: s3.M_State,
}

// OP_NAMES maps each machine operation to its action string in the model.
OP_NAMES := [s3.M_Op]string {
	.Validate_Ok      = "validateOk",
	.Validate_Bad     = "validateBad",
	.Authorize_Ok     = "authorizeOk",
	.Authorize_Denied = "authorizeDenied",
	.Stage_Create     = "stageCreate",
	.Sign             = "sign",
	.Send             = "send",
	.Trust_Fail       = "trustFail",
	.Transient_Fail   = "transientFail",
	.Head_Accept      = "headAccept",
	.Head_Reject      = "headReject",
	.Write_Body       = "writeBody",
	.Body_Ok          = "bodyOk",
	.Body_Bad         = "bodyBad",
	.Finish           = "finish",
	.Page_Accept      = "pageAccept",
	.Close_Ok         = "closeOk",
	.Close_Fail       = "closeFail",
	.Rename_Ok        = "renameOk",
	.Rename_Fail      = "renameFail",
	.Unlink_Ok        = "unlinkOk",
	.Unlink_Fail      = "unlinkFail",
}

op_from_text :: proc(text: string) -> (op: s3.M_Op, ok: bool) {
	for name, o in OP_NAMES {
		if name == text {
			return o, true
		}
	}
	return {}, false
}

kind_text :: proc(k: s3.M_Kind) -> string {
	switch k {
	case .Bytes:
		return "bytes"
	case .File:
		return "file"
	case .List:
		return "list"
	}
	return "?"
}

kind_from_text :: proc(text: string) -> (k: s3.M_Kind, ok: bool) {
	switch text {
	case "bytes":
		return .Bytes, true
	case "file":
		return .File, true
	case "list":
		return .List, true
	}
	return {}, false
}

phase_text :: proc(p: s3.M_Phase) -> string {
	switch p {
	case .Init:
		return "init"
	case .Validated:
		return "validated"
	case .Authorized:
		return "authorized"
	case .Signed:
		return "signed"
	case .Sent:
		return "sent"
	case .Accepted:
		return "accepted"
	case .Complete:
		return "complete"
	case .Closed:
		return "closed"
	case .Cleanup:
		return "cleanup"
	case .Done:
		return "done"
	case .Failed:
		return "failed"
	}
	return "?"
}

outcome_text :: proc(o: s3.M_Outcome) -> string {
	switch o {
	case .Pending:
		return "pending"
	case .Success:
		return "success"
	case .Rejected:
		return "rejected"
	case .Denied:
		return "denied"
	case .Trust:
		return "trust"
	case .Exhausted:
		return "exhausted"
	case .Cycle:
		return "cycle"
	case .Missing_Token:
		return "missingToken"
	case .Io_Failed:
		return "ioFailed"
	}
	return "?"
}

stage_text :: proc(s: s3.M_Stage) -> string {
	switch s {
	case .None:
		return "none"
	case .Owned:
		return "owned"
	case .Orphaned:
		return "orphaned"
	}
	return "?"
}

apply_init :: proc(h: ^Machine, a: Action) -> bool {
	if a.op != "init" || a.tok != 0 || a.tr {
		return false
	}
	kind, ok := kind_from_text(a.kind)
	if !ok {
		return false
	}
	h.s = s3.m_init(kind)
	return true
}

// apply_step runs one traced action. false means the machine refuses an action
// the model enabled (reported as ACTION_REJECTED); "init" and unknown names are
// refused too, so a trace cannot restart or invent operations.
apply_step :: proc(h: ^Machine, a: Action) -> bool {
	op, ok := op_from_text(a.op)
	if !ok {
		return false
	}
	next, enabled := s3.m_step(h.s, op, int(a.tok), a.tr)
	if !enabled {
		return false
	}
	h.s = next
	return true
}

compare :: proc(h: ^Machine, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	s := h.s
	history := make([]i64, s.hist_len, context.temp_allocator)
	for i in 0 ..< s.hist_len {
		history[i] = i64(s.history[i])
	}
	ok := q.check_field(diffs, "kind", e.kind, kind_text(s.kind))
	ok = q.check_field(diffs, "phase", e.phase, phase_text(s.phase)) && ok
	ok = q.check_field(diffs, "outcome", e.outcome, outcome_text(s.outcome)) && ok
	ok = q.check_field(diffs, "signedMode", e.signed_mode, s.signed_mode) && ok
	ok = q.check_field(diffs, "authorized", e.authorized, s.authorized) && ok
	ok = q.check_field(diffs, "freshSig", e.fresh_sig, s.fresh_sig) && ok
	ok = q.check_field(diffs, "exchanges", e.exchanges, i64(s.exchanges)) && ok
	ok = q.check_field(diffs, "retriesLeft", e.retries_left, i64(s.retries_left)) && ok
	ok = q.check_field(diffs, "pagesUsed", e.pages_used, i64(s.pages_used)) && ok
	ok = q.check_list(diffs, "history", e.history, history) && ok
	ok = q.check_field(diffs, "accepted", e.accepted, s.accepted) && ok
	ok = q.check_field(diffs, "wrote", e.wrote, s.wrote) && ok
	ok = q.check_field(diffs, "countOk", e.count_ok, s.count_ok) && ok
	ok = q.check_field(diffs, "closed", e.closed, s.closed) && ok
	ok = q.check_field(diffs, "published", e.published, s.published) && ok
	ok = q.check_field(diffs, "stage", e.stage, stage_text(s.stage)) && ok
	ok = q.check_field(diffs, "cleanupFailed", e.cleanup_failed, s.cleanup_failed) && ok
	ok = q.check_field(diffs, "completeList", e.complete_list, s.complete_list) && ok
	ok = q.check_field(diffs, "pendingRetry", e.pending_retry, s.pending_retry) && ok
	// Independent of the model: the machine's own safety predicate.
	ok = q.check_field(diffs, "m_safe", true, s3.m_safe(s)) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

make_driver :: proc() -> q.Driver(Machine, Expected, Action) {
	return q.Driver(Machine, Expected, Action) {
		name = "s3",
		decode_action = decode_action,
		decode_expected = decode_expected,
		apply_init = apply_init,
		apply_step = apply_step,
		compare = compare,
		action_name = action_name,
	}
}

main :: proc() {
	os.exit(q.run_cli(make_driver()))
}
