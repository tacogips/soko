package main

import "core:mem"
import q "../../../vendor/raven/quint-odin"

// Decoders for the typed Action and Expected values. Hand-written in the shape
// of the generated adapters (see types.odin). Nothing here reads implementation
// state, and decode_action never looks at the expected fields.

STATE_FIELDS := [?]string {
	"phase",
	"op",
	"in_valid",
	"in_token",
	"in_host",
	"in_expiry",
	"in_prior_auth",
	"in_payload",
	"head_id",
	"orig_head",
	"canon_token",
	"canon_has_signature",
	"digest",
	"result",
	"out_token",
	"calls",
	"prev_returned_token",
	"last",
}

decode_validate :: proc(v: q.Value) -> (r: Action_Validate, err: q.Decode_Error) {
	rec := q.expect_record(v) or_return
	q.require_exact_fields(rec, {"o", "valid", "tok", "host", "exp", "prior", "pay", "hid"}) or_return
	r.o = q.expect_string(q.field_value(rec, "o")) or_return
	r.valid = q.expect_bool(q.field_value(rec, "valid")) or_return
	r.tok = q.expect_bool(q.field_value(rec, "tok")) or_return
	r.host = q.expect_string(q.field_value(rec, "host")) or_return
	r.exp = q.expect_string(q.field_value(rec, "exp")) or_return
	r.prior = q.expect_bool(q.field_value(rec, "prior")) or_return
	r.pay = q.expect_string(q.field_value(rec, "pay")) or_return
	r.hid = q.expect_int(q.field_value(rec, "hid"), i64) or_return
	return
}

decode_last :: proc(v: q.Value) -> (Action, q.Decode_Error) {
	idx, payload, err := q.decode_variant(
		v,
		{"Init", "Validate", "Canonicalize", "StripAuth", "ComputeFail", "Sign", "Finish", "Reset"},
	)
	if err != nil {return nil, err}
	if idx == 1 {
		x, e := decode_validate(payload)
		if e != nil {return nil, q.in_field(e, "Validate")}
		return x, nil
	}
	if e := q.expect_unit(payload); e != nil {
		return nil, q.in_field(e, "unit variant")
	}
	switch idx {
	case 0:
		return Action_Init{}, nil
	case 2:
		return Action_Canonicalize{}, nil
	case 3:
		return Action_Strip_Auth{}, nil
	case 4:
		return Action_Compute_Fail{}, nil
	case 5:
		return Action_Sign{}, nil
	case 6:
		return Action_Finish{}, nil
	case 7:
		return Action_Reset{}, nil
	}
	return nil, q.Decode_Fault{.Type_Mismatch, "unreachable variant index", 0}
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (Action, q.Decode_Error) {
	if e := q.require_exact_fields(row, STATE_FIELDS[:]); e != nil {
		return nil, e
	}
	return decode_last(q.field_value(row, "last"))
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_FIELDS[:]) or_return
	r.phase = q.expect_string(q.field_value(row, "phase")) or_return
	r.op = q.expect_string(q.field_value(row, "op")) or_return
	r.in_valid = q.expect_bool(q.field_value(row, "in_valid")) or_return
	r.in_token = q.expect_bool(q.field_value(row, "in_token")) or_return
	r.in_host = q.expect_string(q.field_value(row, "in_host")) or_return
	r.in_expiry = q.expect_string(q.field_value(row, "in_expiry")) or_return
	r.in_prior_auth = q.expect_bool(q.field_value(row, "in_prior_auth")) or_return
	r.in_payload = q.expect_string(q.field_value(row, "in_payload")) or_return
	r.head_id = q.expect_int(q.field_value(row, "head_id"), i64) or_return
	r.orig_head = q.expect_int(q.field_value(row, "orig_head"), i64) or_return
	r.canon_token = q.expect_bool(q.field_value(row, "canon_token")) or_return
	r.canon_has_signature = q.expect_bool(q.field_value(row, "canon_has_signature")) or_return
	r.digest = q.expect_int(q.field_value(row, "digest"), i64) or_return
	r.result = q.expect_string(q.field_value(row, "result")) or_return
	r.out_token = q.expect_bool(q.field_value(row, "out_token")) or_return
	r.calls = q.expect_int(q.field_value(row, "calls"), i64) or_return
	r.prev_returned_token = q.expect_bool(q.field_value(row, "prev_returned_token")) or_return
	return
}
