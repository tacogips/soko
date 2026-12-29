package main

import q "../../../quint-odin"

VERSIONS :: 3
MAX_RETRIES :: 1
MAX_SENDS :: 2 * (MAX_RETRIES + 1)

Entry :: struct {
	what: string, // "none", "good", "bad" or "alien"
	v:    int, // version that a good entry holds
}

Row :: struct {
	retries, version:   int,
	disk, before:       Entry,
	held, asked:        int,
	plain:              bool,
	tries, sends:       int,
	named:              int,
	ends:               string,
	out:                int,
	err:                string,
	hit, stored:        bool,
	trouble:            string,
	left:               int,
	phase:              string,
	act, how:           string,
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

number :: proc(d: ^Decode, r: q.Record, name: string, hi: int) -> int {
	n, err := q.expect_int(q.field_value(r, name), int)
	if err != nil || n < 0 || n > hi {
		d.bad = true
		return 0
	}
	return n
}

flag :: proc(d: ^Decode, r: q.Record, name: string) -> bool {
	b, err := q.expect_bool(q.field_value(r, name))
	d.bad ||= err != nil
	return b
}

entry :: proc(d: ^Decode, v: q.Value) -> Entry {
	r := record(d, v, "what", "v")
	e := Entry{choice(d, r, "what", "none", "good", "bad", "alien"), number(d, r, "v", VERSIONS)}
	d.bad ||= (e.what == "good") != (e.v != 0)
	return e
}

decode :: proc(v: q.Value) -> (row: Row, ok: bool) {
	d: Decode
	r := record(
		&d, v, "retries", "version", "disk", "before", "held", "asked", "plain", "tries", "sends", "named", "ends", "out",
		"err", "hit", "stored", "trouble", "left", "phase", "last",
	)
	last := record(&d, q.field_value(r, "last"), "act", "how")
	row = Row{
		retries = number(&d, r, "retries", MAX_RETRIES),
		version = number(&d, r, "version", VERSIONS),
		disk = entry(&d, q.field_value(r, "disk")),
		before = entry(&d, q.field_value(r, "before")),
		held = number(&d, r, "held", VERSIONS),
		asked = number(&d, r, "asked", VERSIONS),
		plain = flag(&d, r, "plain"),
		tries = number(&d, r, "tries", MAX_RETRIES + 1),
		sends = number(&d, r, "sends", MAX_SENDS),
		named = number(&d, r, "named", VERSIONS),
		ends = choice(&d, r, "ends", "", "new", "same", "error"),
		out = number(&d, r, "out", VERSIONS),
		err = choice(&d, r, "err", "", "Unavailable", "Not_Found_Object", "Access_Denied", "Not_Modified"),
		hit = flag(&d, r, "hit"),
		stored = flag(&d, r, "stored"),
		trouble = choice(&d, r, "trouble", "", "Damaged", "Write_Failed", "Cleanup_Failed"),
		left = number(&d, r, "left", 2),
		phase = choice(&d, r, "phase", "idle", "ask", "write"),
		act = choice(&d, last, "act", "init", "call", "answer", "store", "replace", "damage", "rest"),
	}
	switch row.act {
	case "answer":
		row.how = choice(&d, last, "how", "serve", "weak", "deaf", "other", "blank", "odd", "busy", "lost", "gone", "denied")
	case "store":
		row.how = choice(&d, last, "how", "ok", "sync", "close", "rename", "jammed", "killed_early", "killed_late")
	case "damage":
		row.how = choice(&d, last, "how", "flip", "cut", "alien", "remove")
	case:
		row.how = choice(&d, last, "how", "")
	}
	return row, !d.bad
}

// follows says whether a row may come after another one. It looks at what the world does. What the
// client must do is left to the comparison with it.
follows :: proc(b, row: Row) -> bool {
	if row.retries != b.retries || row.version != b.version + (1 if row.act == "replace" else 0) { return false }
	same := b // for the actions that do not touch the call
	same.before, same.act, same.how = b.disk, row.act, row.how
	switch row.act {
	case "call":
		return b.phase == "idle"
	case "answer":
		switch row.how {
		case "other": if b.asked == 0 || b.asked == b.version { return false }
		case "blank": if b.asked == 0 || b.asked != b.version { return false }
		case "odd":   if b.asked != 0 { return false }
		case "deaf":  if b.asked == 0 { return false }
		}
		return b.phase == "ask"
	case "store":
		return b.phase == "write"
	case "replace":
		same.version = row.version
		return b.phase != "write" && row == same
	case "damage":
		same.disk = {what = "none" if row.how == "remove" else "alien" if row.how == "alien" else "bad"}
		return b.phase == "idle" && b.disk.what == "good" && row == same
	case "rest":
		return b.phase == "idle" && row == same
	}
	return false
}
