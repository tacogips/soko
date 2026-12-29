#+build darwin
package main

import "core:mem"
import q "../../../../quint-odin"
import s3 "../.."

// Decoding of one state of ../upload.qnt. An unknown, missing or repeated field,
// name or element is an error of the trace, not a divergence.

// Exp is one decoded trace state. Its strings live as long as the trace.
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
	create_only:                                               bool,
	write:                                                     string,
	acked_bytes:                                               int,
	lens:                                                      [32]int,
}

// Action is what the runner takes from a state: the configuration of an init
// state, or the event of a later one.
Action :: union {
	s3.Ctl_Config,
	s3.Ctl_Event,
}

ROW_FIELDS := [?]string{"st", "op", "in_part", "in_n", "in_flag", "in_flag2", "in_res", "in_cause"}

ST_FIELDS := [?]string {
	"cfg_mode", "mode", "known", "size", "needs_check", "workers", "phase", "session", "authorized",
	"failed", "cause", "effect", "abort", "cancelled", "eof_seen", "verified", "carry", "issued_set",
	"acked_set", "dead_set", "issued_n", "acked_n", "in_flight", "bytes", "attempts", "req_retries",
	"completes", "aborts", "part_tries", "create_only", "write", "acked_bytes", "lens",
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

text :: proc(r: q.Record, k: string) -> (s: string, err: q.Decode_Error) {
	v, e := q.expect_string(q.field_value(r, k))
	return v, q.in_field(e, k)
}

number :: proc(r: q.Record, k: string) -> (n: int, err: q.Decode_Error) {
	v, e := q.expect_int(q.field_value(r, k), int)
	return v, q.in_field(e, k)
}

flag :: proc(r: q.Record, k: string) -> (b: bool, err: q.Decode_Error) {
	v, e := q.expect_bool(q.field_value(r, k))
	return v, q.in_field(e, k)
}

// mask reads a set of part numbers 1..30 into a bit mask.
mask :: proc(r: q.Record, k: string) -> (m: u32, err: q.Decode_Error) {
	items := q.expect_set(q.field_value(r, k)) or_return
	for item in items {
		n := q.expect_int(item, int) or_return
		if n < 1 || n > 30 { return 0, fault("part number out of range") }
		m |= u32(1) << u32(n)
	}
	return m, nil
}

// by_part reads a map with one number for each part. The decoder has refused repeated keys, so
// three keys in range are all keys.
by_part :: proc(r: q.Record, k: string) -> (out: [32]int, err: q.Decode_Error) {
	entries := q.expect_map(q.field_value(r, k)) or_return
	if len(entries) != MODEL_MAXP { return {}, fault("a map has the wrong size") }
	for entry in entries {
		i := q.expect_int(entry.key, int) or_return
		n := q.expect_int(entry.value, int) or_return
		if i < 1 || i > MODEL_MAXP || n < 0 { return {}, fault("a map is out of range") }
		out[i] = n
	}
	return out, nil
}

decode_row :: proc(row: q.Record) -> (e: Exp, err: q.Decode_Error) {
	q.require_exact_fields(row, ROW_FIELDS[:]) or_return
	st := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(st, ST_FIELDS[:]) or_return
	e.op = text(row, "op") or_return
	e.in_part = number(row, "in_part") or_return
	e.in_n = number(row, "in_n") or_return
	e.in_flag = flag(row, "in_flag") or_return
	e.in_flag2 = flag(row, "in_flag2") or_return
	e.in_res = text(row, "in_res") or_return
	e.in_cause = text(row, "in_cause") or_return

	e.cfg_mode = text(st, "cfg_mode") or_return
	e.mode = text(st, "mode") or_return
	e.phase = text(st, "phase") or_return
	e.session = text(st, "session") or_return
	e.cause = text(st, "cause") or_return
	e.effect = text(st, "effect") or_return
	e.abort = text(st, "abort") or_return
	e.known = flag(st, "known") or_return
	e.needs_check = flag(st, "needs_check") or_return
	e.authorized = flag(st, "authorized") or_return
	e.failed = flag(st, "failed") or_return
	e.cancelled = flag(st, "cancelled") or_return
	e.eof_seen = flag(st, "eof_seen") or_return
	e.verified = flag(st, "verified") or_return
	e.carry = flag(st, "carry") or_return
	e.size = number(st, "size") or_return
	e.issued_n = number(st, "issued_n") or_return
	e.acked_n = number(st, "acked_n") or_return
	e.in_flight = number(st, "in_flight") or_return
	e.bytes = number(st, "bytes") or_return
	e.attempts = number(st, "attempts") or_return
	e.req_retries = number(st, "req_retries") or_return
	e.completes = number(st, "completes") or_return
	e.aborts = number(st, "aborts") or_return
	e.workers = number(st, "workers") or_return
	e.issued_set = mask(st, "issued_set") or_return
	e.acked_set = mask(st, "acked_set") or_return
	e.dead_set = mask(st, "dead_set") or_return

	e.tries = by_part(st, "part_tries") or_return
	e.create_only = flag(st, "create_only") or_return
	e.write = text(st, "write") or_return
	e.acked_bytes = number(st, "acked_bytes") or_return
	e.lens = by_part(st, "lens") or_return
	return e, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	e := decode_row(row) or_return
	if e.op == "init" {
		cfg, ok := config_of(&e)
		if !ok { return nil, fault("bad configuration") }
		return cfg, nil
	}
	ev, ok := event_of(&e)
	if !ok { return nil, fault("unknown or out of range inputs") }
	return ev, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (Exp, q.Decode_Error) {
	return decode_row(row)
}
