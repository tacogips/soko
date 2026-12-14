#+build darwin
package main

// Tests of the replay driver itself, offline and in memory.
//   mise exec -- odin test odin/s3/replay -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/s3/replay-tests
//
// Baseline traces are rendered from the real transition function (m_step) in
// the exact shape `quint run --out-itf` writes. Each test then corrupts the
// trace, either the expected state of one step or the text itself, and
// requires the driver to reject it with the right failure kind and field.
// The independent oracle is the hand-derived traces/*.itf.json, replayed by the
// CLI (see main.odin); the tests here prove that corruption cannot pass.

import "core:fmt"
import "core:strings"
import "core:testing"
import q "../../../vendor/raven/quint-odin"
import s3 ".."

Step :: struct {
	op:  string,
	tok: int,
	tr:  bool,
}

Corruption :: enum {
	Exchanges,
	Phase,
	Published,
	History,
	Stage,
	Outcome,
	Retries_Left,
	Fresh_Sig,
	Pending_Retry,
	Signed_Mode,
}

CORRUPTION_FIELD := [Corruption]string {
	.Exchanges     = "exchanges",
	.Phase         = "phase",
	.Published     = "published",
	.History       = "history",
	.Stage         = "stage",
	.Outcome       = "outcome",
	.Retries_Left  = "retriesLeft",
	.Fresh_Sig     = "freshSig",
	.Pending_Retry = "pendingRetry",
	.Signed_Mode   = "signedMode",
}

// corrupt changes exactly one field to a different value.
corrupt :: proc(s: ^s3.M_State, c: Corruption) {
	switch c {
	case .Exchanges:
		s.exchanges += 1
	case .Phase:
		s.phase = .Failed if s.phase != .Failed else .Done
	case .Published:
		s.published = !s.published
	case .History:
		if s.hist_len > 0 {
			s.history[0] += 1
		} else {
			s.hist_len = 1
			s.history[0] = 1
		}
	case .Stage:
		s.stage = .Orphaned if s.stage != .Orphaned else .None
	case .Outcome:
		s.outcome = .Success if s.outcome != .Success else .Pending
	case .Retries_Left:
		s.retries_left = 0 if s.retries_left != 0 else 1
	case .Fresh_Sig:
		s.fresh_sig = !s.fresh_sig
	case .Pending_Retry:
		s.pending_retry = !s.pending_retry
	case .Signed_Mode:
		s.signed_mode = !s.signed_mode
	}
}

BYTES_OK := []Step {
	{"validateOk", 0, false},
	{"authorizeOk", 0, false},
	{"sign", 0, false},
	{"send", 0, false},
	{"headAccept", 0, false},
	{"writeBody", 0, false},
	{"bodyOk", 0, false},
	{"finish", 0, false},
}

BYTES_RETRY := []Step {
	{"validateOk", 0, false},
	{"authorizeOk", 0, false},
	{"sign", 0, false},
	{"send", 0, false},
	{"transientFail", 0, false},
	{"sign", 0, false},
	{"send", 0, false},
	{"headAccept", 0, false},
	{"bodyOk", 0, false},
	{"finish", 0, false},
}

FILE_PUBLISHED := []Step {
	{"validateOk", 0, false},
	{"authorizeOk", 0, false},
	{"stageCreate", 0, false},
	{"sign", 0, false},
	{"send", 0, false},
	{"headAccept", 0, false},
	{"writeBody", 0, false},
	{"bodyOk", 0, false},
	{"closeOk", 0, false},
	{"renameOk", 0, false},
}

FILE_ORPHAN := []Step {
	{"validateOk", 0, false},
	{"authorizeOk", 0, false},
	{"stageCreate", 0, false},
	{"sign", 0, false},
	{"send", 0, false},
	{"headReject", 0, false},
	{"unlinkFail", 0, false},
}

LIST_CYCLE := []Step {
	{"validateOk", 0, false},
	{"authorizeOk", 0, false},
	{"sign", 0, false},
	{"send", 0, false},
	{"headAccept", 0, false},
	{"bodyOk", 0, false},
	{"pageAccept", 1, true},
	{"sign", 0, false},
	{"send", 0, false},
	{"headAccept", 0, false},
	{"bodyOk", 0, false},
	{"pageAccept", 2, true},
	{"sign", 0, false},
	{"send", 0, false},
	{"headAccept", 0, false},
	{"bodyOk", 0, false},
	{"pageAccept", 1, true},
}

LIST_DONE := []Step {
	{"validateOk", 0, false},
	{"authorizeOk", 0, false},
	{"sign", 0, false},
	{"send", 0, false},
	{"headAccept", 0, false},
	{"bodyOk", 0, false},
	{"pageAccept", 0, false},
}

DENIED := []Step{{"validateOk", 0, false}, {"authorizeDenied", 0, false}}

render_state :: proc(b: ^strings.Builder, s: s3.M_State) {
	fmt.sbprintf(
		b,
		`{{"kind":"%s","phase":"%s","outcome":"%s","signedMode":%v,"authorized":%v,"freshSig":%v,"exchanges":%d,"retriesLeft":%d,"pagesUsed":%d,"history":[`,
		kind_text(s.kind),
		phase_text(s.phase),
		outcome_text(s.outcome),
		s.signed_mode,
		s.authorized,
		s.fresh_sig,
		s.exchanges,
		s.retries_left,
		s.pages_used,
	)
	for i in 0 ..< s.hist_len {
		if i > 0 {
			strings.write_byte(b, ',')
		}
		fmt.sbprintf(b, "%d", s.history[i])
	}
	fmt.sbprintf(
		b,
		`],"accepted":%v,"wrote":%v,"countOk":%v,"closed":%v,"published":%v,"stage":"%s","cleanupFailed":%v,"completeList":%v,"pendingRetry":%v}}`,
		s.accepted,
		s.wrote,
		s.count_ok,
		s.closed,
		s.published,
		stage_text(s.stage),
		s.cleanup_failed,
		s.complete_list,
		s.pending_retry,
	)
}

render_row :: proc(b: ^strings.Builder, index: int, s: s3.M_State, op: string, tok: int, tr: bool) {
	if index > 0 {
		strings.write_string(b, ",\n")
	}
	fmt.sbprintf(b, `{{"#meta":{{"index":%d}},"st":`, index)
	render_state(b, s)
	fmt.sbprintf(b, `,"lastOp":"%s","lastTok":%d,"lastTr":%v}}`, op, tok, tr)
}

// build_trace renders the trace of steps from m_init(kind), running m_step for
// every expected state. corrupt_at < 0 renders it faithfully; otherwise the
// expected state of that index (0 = init) is corrupted with c while the action
// and the implementation side stay untouched.
build_trace :: proc(
	t: ^testing.T,
	kind: s3.M_Kind,
	steps: []Step,
	corrupt_at := -1,
	c := Corruption.Exchanges,
) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(
		&b,
		`{"#meta":{"format":"ITF","source":"odin/s3/specs/s3.qnt"},"vars":["st","lastOp","lastTok","lastTr"],"states":[` + "\n",
	)
	s := s3.m_init(kind)
	shown := s
	if corrupt_at == 0 {
		corrupt(&shown, c)
	}
	render_row(&b, 0, shown, "init", 0, false)
	for step, i in steps {
		op, known := op_from_text(step.op)
		testing.expectf(t, known, "unknown op %q in a scenario", step.op)
		next, enabled := s3.m_step(s, op, step.tok, step.tr)
		testing.expectf(t, enabled, "scenario step %d (%s) is not enabled", i, step.op)
		s = next
		shown = s
		if corrupt_at == i + 1 {
			corrupt(&shown, c)
		}
		render_row(&b, i + 1, shown, step.op, step.tok, step.tr)
	}
	strings.write_string(&b, "\n]}\n")
	return strings.to_string(b)
}

Result :: struct {
	parsed: bool, // the trace decoded as ITF with the declared vars
	ok:     bool,
	kind:   q.Failure_Kind,
	step:   int,
	fields: string, // comma-separated names of the diffs, temp-allocated
}

replay_text :: proc(text: string) -> (res: Result) {
	tr: q.Trace
	if derr := q.parse_trace(&tr, transmute([]byte)text, context.allocator); derr != nil {
		return
	}
	defer q.destroy_trace(&tr)
	res.parsed = true
	f: q.Failure
	res.ok = q.replay_trace(make_driver(), &tr, "inline.itf.json", &f)
	if !res.ok {
		res.kind = f.kind
		res.step = f.step
		names := make([dynamic]string, context.temp_allocator)
		for d in f.diffs {
			append(&names, fmt.tprintf("%s", d.field))
		}
		res.fields = strings.join(names[:], ",", context.temp_allocator)
		q.destroy_failure(&f)
	}
	return
}

rejected :: proc(r: Result) -> bool {
	return !r.parsed || !r.ok
}

replace_first :: proc(text, old, new: string) -> string {
	out, _ := strings.replace(text, old, new, 1, context.temp_allocator)
	return out
}

@(test)
test_replay_accepts_every_scenario :: proc(t: ^testing.T) {
	Scenario :: struct {
		kind:  s3.M_Kind,
		steps: []Step,
	}
	scenarios := [?]Scenario {
		{.Bytes, BYTES_OK},
		{.Bytes, BYTES_RETRY},
		{.File, FILE_PUBLISHED},
		{.File, FILE_ORPHAN},
		{.List, LIST_CYCLE},
		{.List, LIST_DONE},
		{.Bytes, DENIED},
		{.Bytes, nil},
	}
	for sc, i in scenarios {
		res := replay_text(build_trace(t, sc.kind, sc.steps))
		testing.expectf(t, res.parsed && res.ok, "scenario %d must replay (kind %v step %d fields %s)", i, res.kind, res.step, res.fields)
	}
}

@(test)
test_replay_rejects_each_corrupted_field_at_each_step :: proc(t: ^testing.T) {
	Scenario :: struct {
		kind:  s3.M_Kind,
		steps: []Step,
	}
	scenarios := [?]Scenario {
		{.Bytes, BYTES_RETRY},
		{.File, FILE_PUBLISHED},
		{.File, FILE_ORPHAN},
		{.List, LIST_CYCLE},
	}
	for sc, si in scenarios {
		for at in 0 ..= len(sc.steps) {
			for c in Corruption {
				res := replay_text(build_trace(t, sc.kind, sc.steps, at, c))
				testing.expectf(t, res.parsed && !res.ok, "scenario %d state %d corruption %v must be rejected", si, at, c)
				testing.expectf(t, res.kind == .State_Mismatch, "scenario %d state %d corruption %v: kind %v", si, at, c, res.kind)
				testing.expectf(t, res.step == at, "scenario %d corruption %v: failed at %d, corrupted %d", si, c, res.step, at)
				testing.expectf(
					t,
					strings.contains(res.fields, CORRUPTION_FIELD[c]),
					"scenario %d state %d: diffs %q do not name %s",
					si,
					at,
					res.fields,
					CORRUPTION_FIELD[c],
				)
			}
		}
	}
}

@(test)
test_replay_rejects_unknown_disabled_and_restarting_actions :: proc(t: ^testing.T) {
	// Raven resets the temporary allocator after each replay. Keep the
	// source alive across all the independently corrupted copies.
	good := strings.clone(build_trace(t, .Bytes, BYTES_OK), context.allocator)
	defer delete(good)

	// An operation the model does not have.
	res := replay_text(replace_first(good, `"lastOp":"send"`, `"lastOp":"bogus"`))
	testing.expect(t, res.parsed && !res.ok && res.kind == .Action_Rejected && res.step == 4)

	// A real operation that is not enabled: send straight after authorizeOk.
	res = replay_text(replace_first(good, `"lastOp":"sign"`, `"lastOp":"send"`))
	testing.expect(t, res.parsed && !res.ok && res.kind == .Action_Rejected && res.step == 3)

	// init may only be the first state.
	res = replay_text(replace_first(good, `"lastOp":"validateOk"`, `"lastOp":"init"`))
	testing.expect(t, res.parsed && !res.ok && res.kind == .Action_Rejected && res.step == 1)

	// The first state must be init, with the model's kind, token 0 and truncated false.
	res = replay_text(replace_first(good, `"lastOp":"init"`, `"lastOp":"validateOk"`))
	testing.expect(t, res.parsed && !res.ok && res.kind == .Action_Rejected && res.step == 0)
	res = replay_text(replace_first(good, `"kind":"bytes"`, `"kind":"bogus"`))
	testing.expect(t, res.parsed && !res.ok && res.kind == .Action_Rejected && res.step == 0)
	res = replay_text(replace_first(good, `"lastTok":0`, `"lastTok":1`))
	testing.expect(t, res.parsed && !res.ok && res.kind == .Action_Rejected && res.step == 0)
	res = replay_text(replace_first(good, `"lastTr":false`, `"lastTr":true`))
	testing.expect(t, res.parsed && !res.ok && res.kind == .Action_Rejected && res.step == 0)
}

@(test)
test_replay_rejects_page_accept_with_out_of_range_token :: proc(t: ^testing.T) {
	// Raven resets the temporary allocator after each replay. Keep the
	// source alive across all the independently corrupted copies.
	good := strings.clone(build_trace(t, .List, LIST_DONE), context.allocator)
	defer delete(good)
	// The last state is pageAccept with token 0 and not truncated; token 3 is outside 0..2.
	res := replay_text(replace_first(good, `"lastOp":"pageAccept","lastTok":0`, `"lastOp":"pageAccept","lastTok":3`))
	testing.expect(t, res.parsed && !res.ok && res.kind == .Action_Rejected && res.step == 7)
}

@(test)
test_replay_rejects_malformed_traces :: proc(t: ^testing.T) {
	// Raven resets the temporary allocator after each replay. Keep the
	// source alive across all the independently corrupted copies.
	good := strings.clone(build_trace(t, .Bytes, BYTES_OK), context.allocator)
	defer delete(good)

	// Truncated JSON.
	testing.expect(t, rejected(replay_text(good[:len(good) / 2])))
	// Not a trace.
	testing.expect(t, rejected(replay_text("[]")))
	testing.expect(t, rejected(replay_text("")))

	// A variable the declared vars do not list, and one that is missing.
	testing.expect(t, rejected(replay_text(replace_first(good, `"lastTok":0`, `"extra":1,"lastTok":0`))))
	testing.expect(t, rejected(replay_text(replace_first(good, `"lastTr":false`, `"lastX":false`))))

	// A state field that is missing or extra inside st decodes to a failure at that step.
	res := replay_text(replace_first(good, `"signedMode":true,`, ``))
	testing.expect(t, res.parsed && !res.ok && res.kind == .Decode && res.step == 0)
	res = replay_text(replace_first(good, `"phase":"init",`, `"phase":"init","extra":0,`))
	testing.expect(t, res.parsed && !res.ok && res.kind == .Decode && res.step == 0)

	// Wrong types.
	res = replay_text(replace_first(good, `"exchanges":0`, `"exchanges":"0"`))
	testing.expect(t, res.parsed && !res.ok && res.kind == .Decode && res.step == 0)
	res = replay_text(replace_first(good, `"lastTok":0`, `"lastTok":true`))
	testing.expect(t, res.parsed && !res.ok && res.kind == .Decode && res.step == 0)
	res = replay_text(replace_first(good, `"history":[]`, `"history":{"#set":[]}`))
	testing.expect(t, res.parsed && !res.ok && res.kind == .Decode && res.step == 0)

	// No states at all.
	res = replay_text(`{"vars":["st","lastOp","lastTok","lastTr"],"states":[]}`)
	testing.expect(t, res.parsed && !res.ok && res.kind == .Bad_Trace)
}

@(test)
test_replay_checks_machine_safety_independently_of_the_model :: proc(t: ^testing.T) {
	// A trace whose expected state agrees with a machine that has left its
	// invariant still fails, through the independent m_safe check.
	h := Machine {
		s = s3.m_init(.Bytes),
	}
	h.s.signed_mode = false // a downgrade
	e := Expected {
		kind         = "bytes",
		phase        = "init",
		outcome      = "pending",
		signed_mode  = false,
		retries_left = 1,
		stage        = "none",
	}
	diffs := make([dynamic]q.Field_Diff, context.temp_allocator)
	ok := compare(&h, e, &diffs)
	testing.expect(t, !ok)
	named := false
	for d in diffs {
		if d.field == "m_safe" {
			named = true
		}
	}
	testing.expect(t, named)
}

@(test)
test_replay_driver_agrees_with_machine_on_every_enabled_first_step :: proc(t: ^testing.T) {
	// From each fresh machine, the driver accepts exactly the operations m_step enables.
	for kind in s3.M_Kind {
		for name, op in OP_NAMES {
			_, enabled := s3.m_step(s3.m_init(kind), op, 0, false)
			h: Machine
			testing.expect(t, apply_init(&h, Action{op = "init", kind = kind_text(kind)}))
			testing.expectf(
				t,
				apply_step(&h, Action{op = name}) == enabled,
				"kind %v op %s: driver and m_step disagree on enabledness",
				kind,
				name,
			)
		}
	}
}
