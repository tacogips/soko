package main

// Typed view of one state of model/sigv4.qnt as it appears in an ITF trace.
//
// These declarations and adapter.odin follow the shape that `raven-quint
// codegen` emits for a model with `action: {"var": "last"}`, but they were
// written by hand: the codegen step could not be run when this driver was
// written. They can be replaced by generated files (same names) later.

Action_Init :: struct {}

Action_Validate :: struct {
	o:     string,
	valid: bool,
	tok:   bool,
	host:  string,
	exp:   string,
	prior: bool,
	pay:   string,
	hid:   i64,
}

Action_Canonicalize :: struct {}
Action_Strip_Auth :: struct {}
Action_Compute_Fail :: struct {}
Action_Sign :: struct {}
Action_Finish :: struct {}
Action_Reset :: struct {}

Action :: union {
	Action_Init,
	Action_Validate,
	Action_Canonicalize,
	Action_Strip_Auth,
	Action_Compute_Fail,
	Action_Sign,
	Action_Finish,
	Action_Reset,
}

// Expected holds every state variable except `last`. Strings alias the
// per-step decode arena and are only valid during the step.
Expected :: struct {
	phase:               string,
	op:                  string,
	in_valid:            bool,
	in_token:            bool,
	in_host:             string,
	in_expiry:           string,
	in_prior_auth:       bool,
	in_payload:          string,
	head_id:             i64,
	orig_head:           i64,
	canon_token:         bool,
	canon_has_signature: bool,
	digest:              i64,
	result:              string,
	out_token:           bool,
	calls:               i64,
	prev_returned_token: bool,
}
