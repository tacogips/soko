package main

import q "../../../quint-odin"

// Two is one value for each of the keys a and b.
Two :: [2]bool
Words :: [2]string

Config :: struct {
	retries: int,
	old:     Two,
}

Row :: struct {
	cfg:      Config,
	act, how: string,
	does:     Two,
	say:      Words,
	stranger: bool,
	store:    Two,
	did:      Two,
	attempts: int,
	phase:    string,
	err:      string,
	status:   int,
	effect:   string,
	outcome:  Words,
	effects:  Words,
}

Decode :: struct {
	bad: bool,
}

record :: proc(d: ^Decode, v: q.Value, names: ..string) -> q.Record {
	r, err := q.expect_record(v)
	d.bad ||= err != nil || q.require_exact_fields(r, names) != nil
	return r
}

// choice accepts only the listed names, and returns the listed one, not a part of the trace.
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

two :: proc(d: ^Decode, r: q.Record, name: string) -> Two {
	pair := record(d, q.field_value(r, name), "a", "b")
	return {flag(d, pair, "a"), flag(d, pair, "b")}
}

words :: proc(d: ^Decode, r: q.Record, name: string, allowed: ..string) -> Words {
	pair := record(d, q.field_value(r, name), "a", "b")
	return {choice(d, pair, "a", ..allowed), choice(d, pair, "b", ..allowed)}
}

decode :: proc(v: q.Value) -> (row: Row, ok: bool) {
	d: Decode
	r := record(&d, v, "cfg", "store", "did", "attempts", "phase", "err", "status", "effect", "outcome", "effects", "last")
	cfg := record(&d, q.field_value(r, "cfg"), "retries", "old")
	last := record(&d, q.field_value(r, "last"), "act", "how", "does", "say", "stranger")
	row = Row{
		cfg = {retries = number(&d, cfg, "retries", 0, 2), old = two(&d, cfg, "old")},
		act = choice(&d, last, "act", "init", "exchange", "rest"),
		how = choice(&d, last, "how", "", "dial", "lost", "cut", "busy", "deny", "late", "inside", "garbled", "answer"),
		does = two(&d, last, "does"),
		say = words(&d, last, "say", "", "deleted", "denied", "failed", "silent", "both"),
		stranger = flag(&d, last, "stranger"),
		store = two(&d, r, "store"),
		did = two(&d, r, "did"),
		attempts = number(&d, r, "attempts", 0, 3),
		phase = choice(&d, r, "phase", "running", "done"),
		err = choice(&d, r, "err", "", "Unavailable", "Access_Denied", "Invalid_Response"),
		status = number(&d, r, "status", 0, 599),
		effect = choice(&d, r, "effect", "None", "Unknown", "Committed"),
		outcome = words(&d, r, "outcome", "", "Deleted", "Failed", "Unclear"),
		effects = words(&d, r, "effects", "", "None", "Unknown", "Committed"),
	}
	d.bad ||= (row.act == "exchange") != (row.how != "")
	for i in 0 ..< 2 { d.bad ||= (row.how == "answer") != (row.say[i] != "") }
	d.bad ||= row.stranger && row.how != "answer"
	d.bad ||= row.act != "exchange" && row.does != {}
	return row, !d.bad
}
