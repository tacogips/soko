#+build darwin
package main

// Tests of the replay driver itself with in-memory ITF documents. traces_test.odin
// replays the checked-in traces.

import "core:fmt"
import "core:strings"
import "core:testing"
import q "../../../../quint-odin"
import tc "../../../tracecheck"
import s3 "../.."

// replay_doc returns how a document ends; .None means that it agrees.
replay_doc :: proc(doc: string) -> q.Failure_Kind {
	f := tc.run(driver(), doc)
	defer q.destroy_failure(&f)
	return f.kind
}

mask_json :: proc(m: u32) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"#set":[`)
	first := true
	for i in 1 ..= 30 {
		if m & (u32(1) << u32(i)) != 0 {
			if !first {
				strings.write_string(&sb, ",")
			}
			first = false
			fmt.sbprintf(&sb, "%d", i)
		}
	}
	strings.write_string(&sb, `]}`)
	return strings.to_string(sb)
}

state_json :: proc(e: Exp) -> string {
	return fmt.tprintf(
		`{{"op":"%s","in_part":%d,"in_n":%d,"in_flag":%v,"in_flag2":%v,"in_res":"%s","in_cause":"%s","st":{{` +
		`"cfg_mode":"%s","mode":"%s","known":%v,"size":%d,"needs_check":%v,"workers":%d,"phase":"%s","session":"%s",` +
		`"authorized":%v,"failed":%v,"cause":"%s","effect":"%s","abort":"%s","cancelled":%v,"eof_seen":%v,` +
		`"verified":%v,"carry":%v,"issued_set":%s,"acked_set":%s,"dead_set":%s,"issued_n":%d,"acked_n":%d,` +
		`"in_flight":%d,"bytes":%d,"attempts":%d,"req_retries":%d,"completes":%d,"aborts":%d,` +
		`"part_tries":{{"#map":[[1,{{"#bigint":"%d"}}],[2,%d],[3,%d]]}},"create_only":%v,"write":"%s","acked_bytes":%d,` +
		`"lens":{{"#map":[[1,%d],[2,%d],[3,%d]]}}}}}}`,
		e.op, e.in_part, e.in_n, e.in_flag, e.in_flag2, e.in_res, e.in_cause,
		e.cfg_mode, e.mode, e.known, e.size, e.needs_check, e.workers, e.phase, e.session,
		e.authorized, e.failed, e.cause, e.effect, e.abort, e.cancelled, e.eof_seen,
		e.verified, e.carry, mask_json(e.issued_set), mask_json(e.acked_set), mask_json(e.dead_set),
		e.issued_n, e.acked_n, e.in_flight, e.bytes, e.attempts, e.req_retries, e.completes, e.aborts,
		e.tries[1], e.tries[2], e.tries[3], e.create_only, e.write, e.acked_bytes,
		e.lens[1], e.lens[2], e.lens[3],
	)
}

doc_json :: proc(states: []Exp) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"#meta":{"format":"ITF"},"vars":["op","in_part","in_n","in_flag","in_flag2","in_res","in_cause","st"],"states":[`)
	for s, i in states {
		if i > 0 {
			strings.write_string(&sb, ",")
		}
		strings.write_string(&sb, state_json(s))
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb)
}

// Expected states are written by hand from the model's rules, not produced by
// the controller: a reader upload that ends at EOF inside the threshold.
init_state :: proc() -> Exp {
	return Exp{
		op = "init", in_res = "ok", in_cause = "none",
		cfg_mode = "probe", mode = "probe", phase = "init", session = "none", cause = "none",
		effect = "none", abort = "unneeded", workers = 2, write = "none",
	}
}

single_trace :: proc() -> [4]Exp {
	s0 := init_state()
	s1 := s0
	s1.op, s1.in_flag, s1.phase, s1.authorized = "authorize", true, "ready", true
	s2 := s1
	s2.op, s2.in_flag, s2.mode, s2.phase, s2.attempts = "probe", true, "single", "single_put", 1
	s3 := s2
	s3.op, s3.in_flag, s3.phase, s3.effect = "single_result", false, "succeeded", "committed"
	return {s0, s1, s2, s3}
}

@(test)
test_happy_single_trace_replays :: proc(t: ^testing.T) {
	tr := single_trace()
	testing.expect_value(t, replay_doc(doc_json(tr[:])), q.Failure_Kind.None)
}

@(test)
test_denied_trace_replays :: proc(t: ^testing.T) {
	s0 := init_state()
	s1 := s0
	s1.op, s1.in_flag, s1.phase, s1.failed, s1.cause = "authorize", false, "failed", true, "denied"
	tr := [2]Exp{s0, s1}
	testing.expect_value(t, replay_doc(doc_json(tr[:])), q.Failure_Kind.None)
}

@(test)
test_corrupted_expected_state_diverges :: proc(t: ^testing.T) {
	tr := single_trace()
	tr[2].phase = "ready" // the controller is in single_put
	testing.expect_value(t, replay_doc(doc_json(tr[:])), q.Failure_Kind.State_Mismatch)
	tr = single_trace()
	tr[3].effect = "none" // a success must report the committed effect
	testing.expect_value(t, replay_doc(doc_json(tr[:])), q.Failure_Kind.State_Mismatch)
	tr = single_trace()
	tr[1].issued_set = u32(1) << 1 // identity the controller never issued
	testing.expect_value(t, replay_doc(doc_json(tr[:])), q.Failure_Kind.State_Mismatch)
	tr = single_trace()
	tr[3].tries[2] = 1
	testing.expect_value(t, replay_doc(doc_json(tr[:])), q.Failure_Kind.State_Mismatch)
}

@(test)
test_action_the_controller_rejects_diverges :: proc(t: ^testing.T) {
	s0 := init_state()
	s1 := s0
	s1.op = "begin_complete" // illegal from init: the model could not have taken it
	tr := [2]Exp{s0, s1}
	testing.expect_value(t, replay_doc(doc_json(tr[:])), q.Failure_Kind.Action_Rejected)
}

@(test)
test_malformed_inputs_are_refused :: proc(t: ^testing.T) {
	testing.expect_value(t, replay_doc("{not json"), q.Failure_Kind.Parse)
	testing.expect_value(t, replay_doc(`{"states":[]}`), q.Failure_Kind.Bad_Trace)
	testing.expect_value(t, replay_doc(`{"states":[1]}`), q.Failure_Kind.Parse)

	tr := single_trace()
	tr[1].op = "teleport"
	testing.expect_value(t, replay_doc(doc_json(tr[:])), q.Failure_Kind.Decode)
	tr = single_trace()
	tr[0].op = "authorize"
	testing.expect_value(t, replay_doc(doc_json(tr[:])), q.Failure_Kind.Action_Rejected)
	tr = single_trace()
	tr[2].op = "init"
	testing.expect_value(t, replay_doc(doc_json(tr[:])), q.Failure_Kind.Action_Rejected)
	tr = single_trace()
	tr[0].cfg_mode = "bogus"
	testing.expect_value(t, replay_doc(doc_json(tr[:])), q.Failure_Kind.Decode)
	tr = single_trace()
	tr[1].in_res = "maybe"
	testing.expect_value(t, replay_doc(doc_json(tr[:])), q.Failure_Kind.Decode)
	tr = single_trace()
	tr[1].in_part = -1
	testing.expect_value(t, replay_doc(doc_json(tr[:])), q.Failure_Kind.Decode)
}

@(test)
test_bigint_and_missing_fields :: proc(t: ^testing.T) {
	// part_tries[1] is written as {"#bigint":"0"} by state_json; a document with a
	// field removed must not decode.
	tr := single_trace()
	good := doc_json(tr[:])
	broken, _ := strings.replace(good, `"carry":false,`, "", 1, context.temp_allocator)
	testing.expect_value(t, replay_doc(broken), q.Failure_Kind.Decode)
}

@(test)
test_independent_safety_flags_a_corrupt_controller :: proc(t: ^testing.T) {
	// Drive the real controller to a legal state, then break one identity by hand.
	c: s3.Ctl
	ok := s3.ctl_init(&c, s3.Ctl_Config{mode = .Probe, part_size = MODEL_D, max_parts = MODEL_MAXP, workers = MODEL_W, retries = MODEL_RETRIES}, context.allocator) == .None
	testing.expect(t, ok)
	defer s3.ctl_destroy(&c, context.allocator)
	testing.expect(t, independent_safe(&c))
	c.parts[0] = .Issued // issued without the counters knowing
	testing.expect(t, !independent_safe(&c))
}

single_cfg_state :: proc() -> Exp {
	s := init_state()
	s.cfg_mode, s.mode, s.known, s.size, s.workers = "single", "single", true, 1, 1
	return s
}

// A proven single PUT whose local tag could not be retained: Committed with a
// local failure, no session, no abort.
@(test)
test_commit_local_trace_replays :: proc(t: ^testing.T) {
	s0 := single_cfg_state()
	s1 := s0
	s1.op, s1.in_flag, s1.phase, s1.authorized = "authorize", true, "ready", true
	s2 := s1
	s2.op, s2.phase, s2.attempts = "probe", "single_put", 1
	s3 := s2
	s3.op, s3.in_flag, s3.phase, s3.failed, s3.cause, s3.effect = "commit_local", false, "failed", true, "local", "committed"
	tr := [4]Exp{s0, s1, s2, s3}
	testing.expect_value(t, replay_doc(doc_json(tr[:])), q.Failure_Kind.None)
	// A model that claimed cleanup after the commit must diverge.
	tr[3].abort = "succeeded"
	testing.expect_value(t, replay_doc(doc_json(tr[:])), q.Failure_Kind.State_Mismatch)
	tr[3].abort = "unneeded"
	tr[3].effect = "commit_unknown"
	testing.expect_value(t, replay_doc(doc_json(tr[:])), q.Failure_Kind.State_Mismatch)
}

// A cancellation observed while idle in the retry backoff stops the request.
@(test)
test_idle_cancel_trace_replays :: proc(t: ^testing.T) {
	s0 := single_cfg_state()
	s1 := s0
	s1.op, s1.in_flag, s1.phase, s1.authorized = "authorize", true, "ready", true
	s2 := s1
	s2.op, s2.phase, s2.attempts = "probe", "single_put", 1
	s3 := s2
	s3.op, s3.in_flag, s3.in_res, s3.req_retries, s3.attempts = "single_result", false, "retryable", 1, 2
	s4 := s3
	s4.op, s4.in_flag, s4.in_res, s4.phase, s4.failed, s4.cancelled, s4.cause = "cancel", true, "ok", "failed", true, true, "cancelled"
	tr := [5]Exp{s0, s1, s2, s3, s4}
	testing.expect_value(t, replay_doc(doc_json(tr[:])), q.Failure_Kind.None)
	// The same event without the idle flag only records the cancellation.
	tr[4].in_flag = false
	testing.expect_value(t, replay_doc(doc_json(tr[:])), q.Failure_Kind.State_Mismatch)
}

@(test)
test_duplicate_set_and_map_entries_are_malformed :: proc(t: ^testing.T) {
	tr := single_trace()
	good := doc_json(tr[:])
	dup_set, _ := strings.replace(good, `"issued_set":{"#set":[]}`, `"issued_set":{"#set":[1,1]}`, 1, context.temp_allocator)
	testing.expect(t, dup_set != good)
	testing.expect_value(t, replay_doc(dup_set), q.Failure_Kind.Parse)
	dup_map, _ := strings.replace(good, `[2,0]`, `[1,0]`, 1, context.temp_allocator)
	testing.expect(t, dup_map != good)
	testing.expect_value(t, replay_doc(dup_map), q.Failure_Kind.Parse)
}

@(test)
test_worker_count_is_validated :: proc(t: ^testing.T) {
	tr := single_trace()
	tr[0].workers = 0
	testing.expect_value(t, replay_doc(doc_json(tr[:])), q.Failure_Kind.Decode)
	tr = single_trace()
	tr[0].workers = MODEL_W + 1
	testing.expect_value(t, replay_doc(doc_json(tr[:])), q.Failure_Kind.Decode)
	tr = single_trace()
	tr[0].workers = 1 // a different slot budget than the later states claim
	testing.expect_value(t, replay_doc(doc_json(tr[:])), q.Failure_Kind.State_Mismatch)
}

@(test)
test_independent_safety_checks_budgets_and_effects :: proc(t: ^testing.T) {
	c: s3.Ctl
	ok := s3.ctl_init(&c, s3.Ctl_Config{mode = .Probe, part_size = MODEL_D, max_parts = MODEL_MAXP, workers = MODEL_W, retries = MODEL_RETRIES}, context.allocator) == .None
	testing.expect(t, ok)
	defer s3.ctl_destroy(&c, context.allocator)
	testing.expect(t, independent_safe(&c))

	c.part_tries[0] = MODEL_RETRIES + 1
	testing.expect(t, !independent_safe(&c))
	c.part_tries[0] = 0

	c.req_retries = MODEL_RETRIES + 1
	testing.expect(t, !independent_safe(&c))
	c.req_retries = 0

	c.attempts = MODEL_RETRIES + 2
	testing.expect(t, !independent_safe(&c))
	c.attempts = 0

	c.verified = true // verification without the end of input
	testing.expect(t, !independent_safe(&c))
	c.verified = false

	c.session = .Unknown // an unknown session without its effect
	testing.expect(t, !independent_safe(&c))
	c.session = .None
	c.effect = .Session_Unknown // the effect without the session
	testing.expect(t, !independent_safe(&c))
	c.effect = .None

	c.abort = .Succeeded // cleanup without a failure or an abort count
	testing.expect(t, !independent_safe(&c))
	c.abort = .Unneeded

	c.effect = .Committed // a failed commit that is not the terminal local failure
	c.failed = true
	testing.expect(t, !independent_safe(&c))
	c.phase, c.cause = .Failed, .Local
	testing.expect(t, independent_safe(&c))
	c.aborts = 1
	testing.expect(t, !independent_safe(&c))
}
