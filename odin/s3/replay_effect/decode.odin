package main

import q "../../../quint-odin"

Config :: struct {
	kind:    string,
	retries: int,
	old:     bool,
}

Row :: struct {
	cfg:             Config,
	act, how, rival: string,
	does:            bool,
	store:           string,
	applied:         bool,
	attempts:        int,
	phase, err:      string,
	status:          int,
	effect:          string,
}

Decode :: struct {
	bad: bool,
}

record :: proc(d: ^Decode, v: q.Value, names: ..string) -> q.Record {
	r, err := q.expect_record(v)
	d.bad ||= err != nil || q.require_exact_fields(r, names) != nil
	return r
}

// choice accepts only the listed names.
choice :: proc(d: ^Decode, r: q.Record, name: string, allowed: ..string) -> string {
	s, err := q.expect_string(q.field_value(r, name))
	if err == nil {
		for a in allowed { if a == s { return a } }
	}
	d.bad = true
	return ""
}

flag :: proc(d: ^Decode, r: q.Record, name: string) -> bool {
	b, err := q.expect_bool(q.field_value(r, name))
	d.bad ||= err != nil
	return b
}

number :: proc(d: ^Decode, r: q.Record, name: string, lo, hi: int) -> int {
	n, err := q.expect_int(q.field_value(r, name), int)
	if err != nil || n < lo || n > hi {
		d.bad = true
		return lo
	}
	return n
}

decode :: proc(v: q.Value) -> (row: Row, ok: bool) {
	d: Decode
	r := record(&d, v, "cfg", "store", "applied", "attempts", "phase", "err", "status", "effect", "last")
	cfg := record(&d, q.field_value(r, "cfg"), "kind", "retries", "old")
	last := record(&d, q.field_value(r, "last"), "act", "how", "does", "rival")
	row = Row{
		cfg = {
			kind = choice(&d, cfg, "kind", "put", "create", "replace", "delete", "copy", "make", "drop"),
			retries = number(&d, cfg, "retries", 0, 2),
			old = flag(&d, cfg, "old"),
		},
		act = choice(&d, last, "act", "init", "exchange", "rest"),
		how = choice(&d, last, "how", "", "dial", "lost", "cut", "busy", "deny", "answer", "late", "inside", "garbled"),
		does = flag(&d, last, "does"),
		rival = choice(&d, last, "rival", "", "write", "remove"),
		store = choice(&d, r, "store", "absent", "old", "ours", "theirs"),
		applied = flag(&d, r, "applied"),
		attempts = number(&d, r, "attempts", 0, 3),
		phase = choice(&d, r, "phase", "running", "done"),
		err = choice(&d, r, "err", "", "Unavailable", "Access_Denied", "Precondition_Failed", "Not_Found_Object", "Not_Found_Bucket", "Http_Error", "Invalid_Response"),
		status = number(&d, r, "status", 0, 599),
		effect = choice(&d, r, "effect", "None", "Unknown", "Committed"),
	}
	d.bad ||= (row.act == "exchange") != (row.how != "")
	d.bad ||= row.cfg.kind != "copy" && (row.how == "late" || row.how == "inside" || row.how == "garbled")
	d.bad ||= row.act != "exchange" && (row.does || row.rival != "")
	return row, !d.bad
}
