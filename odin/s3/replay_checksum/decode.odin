#+build darwin
package main

import q "../../../quint-odin"

UNITS :: 2 // of each version
MARK :: 10 // unit u of version v has the mark v * MARK + u
DAMAGED :: 500 // is added to the mark of a unit whose last byte was changed
STRANGE :: 900 // no unit has this mark
NOTHING :: -1 // no version
OLD :: -2 // the only mark of a destination that was not written
MAX_RESTARTS :: 1
MAX_CHANGES :: 2
RETRIES :: 1

// Config is one call.
Config :: struct {
	how, ask: string,
	says:     [2]string, // for each version
	restarts: int,
}

// Marks is a text: n units.
Marks :: struct {
	n:  int,
	at: [UNITS]int,
}

Out :: struct {
	err, seen: string,
	differs:   bool,
}

// Row is one state of ../specs/checksum.qnt. Its strings are constants of this package.
Row :: struct {
	cfg:                        Config,
	server, changes, pinned:    int,
	said:                       string,
	value, stage, dest:         Marks,
	tries, left, misses:        int,
	phase:                      string,
	out:                        Out,
	act, kind:                  string,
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

number :: proc(d: ^Decode, r: q.Record, name: string, lo, hi: int) -> int { return whole(d, q.field_value(r, name), lo, hi) }

whole :: proc(d: ^Decode, v: q.Value, lo, hi: int) -> int {
	n, err := q.expect_int(v, int)
	if err != nil || n < lo || n > hi {
		d.bad = true
		return lo
	}
	return n
}

marks :: proc(d: ^Decode, r: q.Record, name: string) -> (out: Marks) {
	items, err := q.expect_list(q.field_value(r, name))
	if err != nil || len(items) > UNITS {
		d.bad = true
		return
	}
	out.n = len(items)
	for item, i in items {
		m := whole(d, item, OLD, STRANGE)
		out.at[i] = m
		d.bad ||= m != STRANGE && !(m == OLD && name == "dest" && out.n == 1) && !(m >= 0 && m < MARK + UNITS && m % MARK < UNITS) &&
			!(m >= DAMAGED && m < DAMAGED + MARK + UNITS && m % MARK < UNITS)
	}
	return
}

says :: proc(d: ^Decode, r: q.Record, name: string) -> string { return choice(d, r, name, "none", "right", "wrong", "parts", "bad") }

decode :: proc(v: q.Value) -> (row: Row, ok: bool) {
	d: Decode
	r := record(&d, v, "cfg", "server", "changes", "pinned", "said", "value", "stage", "dest", "tries", "left", "misses", "phase", "out", "last")
	cfg := record(&d, q.field_value(r, "cfg"), "how", "ask", "says0", "says1", "restarts")
	out := record(&d, q.field_value(r, "out"), "err", "seen", "differs")
	last := record(&d, q.field_value(r, "last"), "act", "kind")
	row = Row {
		cfg = {
			how = choice(&d, cfg, "how", "bytes", "file", "parts"),
			ask = choice(&d, cfg, "ask", "off", "whole", "range"),
			says = {says(&d, cfg, "says0"), says(&d, cfg, "says1")},
			restarts = number(&d, cfg, "restarts", 0, MAX_RESTARTS),
		},
		server = number(&d, r, "server", 0, 1),
		changes = number(&d, r, "changes", 0, MAX_CHANGES),
		pinned = number(&d, r, "pinned", NOTHING, 1),
		said = says(&d, r, "said"),
		value = marks(&d, r, "value"),
		stage = marks(&d, r, "stage"),
		dest = marks(&d, r, "dest"),
		tries = number(&d, r, "tries", 0, RETRIES),
		left = number(&d, r, "left", 0, MAX_RESTARTS),
		misses = number(&d, r, "misses", 0, 1),
		phase = choice(&d, r, "phase", "head", "get", "done"),
		out = {
			err = choice(&d, out, "err", "", "Invalid_Response", "Unavailable", "Precondition_Failed"),
			seen = choice(&d, out, "seen", "", "Not_Checked", "Verified", "None_Sent", "Not_Whole"),
			differs = flag(&d, out, "differs"),
		},
		act = choice(&d, last, "act", "init", "change", "pin", "answer", "rest"),
		kind = choice(&d, last, "kind", "", "ok", "cut", "damaged", "changed"),
	}
	d.bad ||= (row.act == "answer") != (row.kind != "") || row.cfg.how == "bytes" && row.cfg.restarts > 0
	return row, !d.bad
}

// first_row is the only right beginning of a call.
first_row :: proc(c: Config) -> Row {
	return {
		cfg = c, pinned = NOTHING, said = "none", dest = {1, {0 = OLD}}, left = c.restarts,
		phase = "get" if c.how == "bytes" else "head", act = "init",
	}
}

// follows says whether the event of row is possible after prev and what it means for the server.
// What the client does with it is compared later.
follows :: proc(prev, row: Row) -> bool {
	if row.cfg != prev.cfg { return false }
	if row.act == "change" {
		same := prev
		same.server, same.changes, same.act, same.kind = 1 - prev.server, prev.changes + 1, "change", ""
		return prev.phase != "done" && row == same
	}
	if row.server != prev.server || row.changes != prev.changes { return false }
	switch row.act {
	case "pin": return prev.phase == "head"
	case "answer":
		if prev.phase != "get" { return false }
		if row.kind == "changed" { return row.cfg.how != "bytes" && prev.server != prev.pinned }
		return row.cfg.how == "bytes" || prev.server == prev.pinned
	case "rest": // the call has ended: nothing may change
		same := prev
		same.act, same.kind = "rest", ""
		return prev.phase == "done" && row == same
	}
	return false
}
