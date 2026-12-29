package main

import q "../../../quint-odin"

Config :: struct {
	parts:   bool, // the source goes by parts, else in one PUT
	retries: int,
	old:     bool, // somebody else's object is there
}

Row :: struct {
	cfg:                         Config,
	act, how, rival:             string,
	does:                        bool,
	store:                       string,
	applied, replaced, open:     bool,
	attempts:                    int,
	phase, err, refusal, effect: string,
	cancelled:                   bool,
	abort:                       string,
}

Decode :: struct {
	bad: bool,
}

record :: proc(d: ^Decode, v: q.Value, names: ..string) -> q.Record {
	r, err := q.expect_record(v)
	d.bad ||= err != nil || q.require_exact_fields(r, names) != nil
	return r
}

// choice accepts only the listed names, and returns the constant, not the text of the trace.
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
	r := record(&d, v, "cfg", "store", "applied", "replaced", "open", "attempts", "phase", "err", "refusal", "effect", "cancelled", "abort", "last")
	cfg := record(&d, q.field_value(r, "cfg"), "parts", "retries", "old")
	last := record(&d, q.field_value(r, "last"), "act", "how", "does", "rival")
	row = Row{
		cfg = {parts = flag(&d, cfg, "parts"), retries = number(&d, cfg, "retries", 0, 2), old = flag(&d, cfg, "old")},
		act = choice(&d, last, "act", "init", "commit", "cancel", "clean", "rest"),
		how = choice(&d, last, "how", "", "answer", "embedded", "lost", "busy", "deny", "conflict", "unknown"),
		does = flag(&d, last, "does"),
		rival = choice(&d, last, "rival", "", "write", "remove"),
		store = choice(&d, r, "store", "absent", "theirs", "ours"),
		applied = flag(&d, r, "applied"),
		replaced = flag(&d, r, "replaced"),
		open = flag(&d, r, "open"),
		attempts = number(&d, r, "attempts", 0, 3),
		phase = choice(&d, r, "phase", "running", "abort", "done"),
		err = choice(&d, r, "err", "", "Unavailable", "Precondition_Failed", "Http_Error", "Unsupported", "Not_Found_Object", "Access_Denied", "Invalid_Input"),
		refusal = choice(&d, r, "refusal", "None", "Exists", "Conflict", "Unsupported"),
		effect = choice(&d, r, "effect", "None", "Commit_Unknown", "Committed"),
		cancelled = flag(&d, r, "cancelled"),
		abort = choice(&d, r, "abort", "Unneeded", "Succeeded", "Failed", "Unknown"),
	}
	switch row.act {
	case "commit":
		d.bad ||= row.how == "" || row.does && row.how != "lost" && row.how != "busy"
		d.bad ||= row.how == "embedded" && !row.cfg.parts
	case "clean":
		d.bad ||= row.how != "answer" && row.how != "lost" || row.does && row.how != "lost" || row.rival != ""
	case:
		d.bad ||= row.how != "" || row.does || row.rival != ""
	}
	return row, !d.bad
}

// follows says whether a row may come after another one. What the values must be is left to the
// comparison with the client.
follows :: proc(before, row: Row) -> bool {
	if row.cfg != before.cfg { return false }
	switch row.act {
	case "commit":
		return before.phase == "running"
	case "cancel":
		return before.phase == "running" && before.act == "commit"
	case "clean":
		return before.phase == "abort"
	case "rest": // the call has ended: nothing may change
		same := before
		same.act, same.how, same.does, same.rival = "rest", "", false, ""
		return before.phase == "done" && row == same
	}
	return false
}
