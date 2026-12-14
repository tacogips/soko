#+build darwin
package main

import "core:mem"
import q "../../../vendor/raven/quint-odin"

// Typed view of one state of specs/s3.qnt as it appears in an ITF trace,
// hand-written in the shape `raven-quint codegen` emits (the model's action is
// spread over the flat variables lastOp/lastTok/lastTr). Decoding is strict:
// every record must have exactly the listed fields, so a trace from a model
// with an added or renamed variable fails instead of being half-compared.

// Action is the input of one step. `kind` is only set at init, where it is the
// model's nondeterministic choice (it is read from st.kind because init has no
// other place to record it). decode_action never reads any other expected
// field.
Action :: struct {
	op:   string,
	tok:  i64,
	tr:   bool,
	kind: string,
}

Expected :: struct {
	kind:           string,
	phase:          string,
	outcome:        string,
	signed_mode:    bool,
	authorized:     bool,
	fresh_sig:      bool,
	exchanges:      i64,
	retries_left:   i64,
	pages_used:     i64,
	history:        []i64,
	accepted:       bool,
	wrote:          bool,
	count_ok:       bool,
	closed:         bool,
	published:      bool,
	stage:          string,
	cleanup_failed: bool,
	complete_list:  bool,
	pending_retry:  bool,
}

STATE_VARS := [?]string{"st", "lastOp", "lastTok", "lastTr"}

ST_FIELDS := [?]string {
	"kind",
	"phase",
	"outcome",
	"signedMode",
	"authorized",
	"freshSig",
	"exchanges",
	"retriesLeft",
	"pagesUsed",
	"history",
	"accepted",
	"wrote",
	"countOk",
	"closed",
	"published",
	"stage",
	"cleanupFailed",
	"completeList",
	"pendingRetry",
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (r: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	r.op = q.expect_string(q.field_value(row, "lastOp")) or_return
	r.tok = q.expect_int(q.field_value(row, "lastTok"), i64) or_return
	r.tr = q.expect_bool(q.field_value(row, "lastTr")) or_return
	if r.op == "init" {
		st := q.expect_record(q.field_value(row, "st")) or_return
		q.require_exact_fields(st, ST_FIELDS[:]) or_return
		r.kind = q.expect_string(q.field_value(st, "kind")) or_return
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(st, ST_FIELDS[:]) or_return
	r.kind = q.expect_string(q.field_value(st, "kind")) or_return
	r.phase = q.expect_string(q.field_value(st, "phase")) or_return
	r.outcome = q.expect_string(q.field_value(st, "outcome")) or_return
	r.signed_mode = q.expect_bool(q.field_value(st, "signedMode")) or_return
	r.authorized = q.expect_bool(q.field_value(st, "authorized")) or_return
	r.fresh_sig = q.expect_bool(q.field_value(st, "freshSig")) or_return
	r.exchanges = q.expect_int(q.field_value(st, "exchanges"), i64) or_return
	r.retries_left = q.expect_int(q.field_value(st, "retriesLeft"), i64) or_return
	r.pages_used = q.expect_int(q.field_value(st, "pagesUsed"), i64) or_return
	items := q.expect_list(q.field_value(st, "history")) or_return
	r.history = q.alloc_slice(i64, len(items), a) or_return
	for item, i in items {
		r.history[i] = q.expect_int(item, i64) or_return
	}
	r.accepted = q.expect_bool(q.field_value(st, "accepted")) or_return
	r.wrote = q.expect_bool(q.field_value(st, "wrote")) or_return
	r.count_ok = q.expect_bool(q.field_value(st, "countOk")) or_return
	r.closed = q.expect_bool(q.field_value(st, "closed")) or_return
	r.published = q.expect_bool(q.field_value(st, "published")) or_return
	r.stage = q.expect_string(q.field_value(st, "stage")) or_return
	r.cleanup_failed = q.expect_bool(q.field_value(st, "cleanupFailed")) or_return
	r.complete_list = q.expect_bool(q.field_value(st, "completeList")) or_return
	r.pending_retry = q.expect_bool(q.field_value(st, "pendingRetry")) or_return
	return
}
