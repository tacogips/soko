#+build darwin
package main

import q "../../../quint-odin"

MAX_UNITS :: 5 // of the file and of the longest version
MAX_RESTARTS :: 2
MAX_CHANGES :: 4
MARK :: 10 // unit u of version v has the mark v * MARK + u
MAX_MARK :: 2 * MARK + MAX_UNITS - 1
NOTHING :: -1 // a unit of the stage that was not written, or no version
OLD :: -2 // a unit of the destination before the publication

// LENGTHS are the units of each version.
@(rodata)
LENGTHS := [?]int{5, 2, 3}

// Config is one call. It wants the units from `first` to the end of the object; 0 asks for no range.
Config :: struct {
	how:             string,
	first, restarts: int,
	jammed:          bool,
}

Cause :: struct {
	err:   string,
	part:  int,
	dirty: bool,
}

// Row is one state of ../specs/restart.qnt. Its strings are constants of this package.
Row :: struct {
	cfg:                    Config,
	server, changes:        int,
	pinned, piece, tries:   int,
	stage, dest:            [MAX_UNITS]int,
	left, used, heads:      int,
	phase:                  string,
	cause:                  Cause,
	act, kind:              string,
	version:                int,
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

number :: proc(d: ^Decode, v: q.Value, lo, hi: int) -> int {
	n, err := q.expect_int(v, int)
	if err != nil || n < lo || n > hi {
		d.bad = true
		return lo
	}
	return n
}

// table reads a map from 0 to len(out) - 1.
table :: proc(d: ^Decode, v: q.Value, out: []int, lo, hi: int) {
	items, err := q.expect_map(v)
	if err != nil || len(items) != len(out) {
		d.bad = true
		return
	}
	seen: bit_set[0 ..< 64]
	for item in items {
		i := number(d, item.key, 0, len(out) - 1)
		seen += {i}
		out[i] = number(d, item.value, lo, hi)
	}
	d.bad ||= card(seen) != len(out)
}

decode :: proc(v: q.Value) -> (row: Row, ok: bool) {
	d: Decode
	r := record(&d, v, "cfg", "server", "changes", "pinned", "piece", "tries", "stage", "dest", "left", "used", "heads", "phase", "cause", "last")
	cfg := record(&d, q.field_value(r, "cfg"), "how", "first", "restarts", "jammed")
	cause := record(&d, q.field_value(r, "cause"), "err", "part", "dirty")
	last := record(&d, q.field_value(r, "last"), "act", "version", "kind")
	row = Row {
		cfg = {
			how = choice(&d, cfg, "how", "file", "parts"),
			first = number(&d, q.field_value(cfg, "first"), 0, MAX_UNITS - 1),
			restarts = number(&d, q.field_value(cfg, "restarts"), 0, MAX_RESTARTS),
			jammed = flag(&d, cfg, "jammed"),
		},
		server = number(&d, q.field_value(r, "server"), 0, len(LENGTHS) - 1),
		changes = number(&d, q.field_value(r, "changes"), 0, MAX_CHANGES),
		pinned = number(&d, q.field_value(r, "pinned"), NOTHING, len(LENGTHS) - 1),
		piece = number(&d, q.field_value(r, "piece"), 0, MAX_UNITS - 1),
		tries = number(&d, q.field_value(r, "tries"), 0, RETRIES),
		left = number(&d, q.field_value(r, "left"), 0, MAX_RESTARTS),
		used = number(&d, q.field_value(r, "used"), 0, MAX_RESTARTS),
		heads = number(&d, q.field_value(r, "heads"), 0, MAX_RESTARTS + 1),
		phase = choice(&d, r, "phase", "head", "get", "done"),
		cause = {
			err = choice(&d, cause, "err", "", "Precondition_Failed", "Unavailable", "Not_Found_Object", "Invalid_Range"),
			part = number(&d, q.field_value(cause, "part"), 0, MAX_UNITS),
			dirty = flag(&d, cause, "dirty"),
		},
		act = choice(&d, last, "act", "init", "change", "pin", "answer", "rest"),
		kind = choice(&d, last, "kind", "", "ok", "cut", "missing", "changed", "other"),
		version = number(&d, q.field_value(last, "version"), 0, len(LENGTHS) - 1),
	}
	table(&d, q.field_value(r, "stage"), row.stage[:], NOTHING, MAX_MARK)
	table(&d, q.field_value(r, "dest"), row.dest[:], OLD, MAX_MARK)
	d.bad ||= (row.act == "answer") != (row.kind != "")
	return row, !d.bad
}

// follows says whether the event of row is possible after prev and what it means for the server.
// What the client does with it is compared later.
follows :: proc(prev, row: Row) -> bool {
	if row.cfg != prev.cfg { return false }
	if row.act == "change" {
		return prev.phase != "done" && row.version != prev.server && row.server == row.version && row.changes == prev.changes + 1
	}
	if row.server != prev.server || row.changes != prev.changes { return false }
	switch row.act {
	case "pin": return prev.phase == "head" && row.version == prev.server
	case "answer":
		if prev.phase != "get" || row.version != prev.pinned { return false }
		switch row.kind {
		case "ok", "cut": return prev.server == prev.pinned
		case "changed", "other": return prev.server != prev.pinned
		}
		return true // missing
	case "rest": // the call has ended: nothing may change
		same := prev
		same.act, same.kind, same.version = "rest", "", 0
		return prev.phase == "done" && row == same
	}
	return false
}
