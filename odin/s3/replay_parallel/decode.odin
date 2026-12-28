#+build darwin
package main

import q "../../../quint-odin"

MAX_PARTS :: 3
MAX_UNITS :: 6 // of the file
MAX_TOTAL :: 8 // of the object
NOTHING :: -1 // a unit of the stage that was not written
OLD :: -2 // a unit of the destination before the publication

Parts :: bit_set[0 ..< MAX_PARTS]

// Config is one download, in units of UNIT.
Config :: struct {
	total, first, length, size, workers: int,
	ranged:                              bool,
	digest:                              string,
}

Cause :: struct {
	err:                 string,
	part, attempts:      int,
	cancelled, mismatch: bool,
}

// Row is one state of ../specs/parallel.qnt. Its strings are constants of this package.
Row :: struct {
	cfg:            Config,
	act, kind:      string,
	part:           int,
	given, claimed: int,
	held, finished: Parts,
	tries:          [MAX_PARTS]int,
	stage, dest:    [MAX_UNITS]int,
	stopped:        bool,
	phase:          string,
	cause:          Cause,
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

part_set :: proc(d: ^Decode, v: q.Value) -> (out: Parts) {
	items, err := q.expect_set(v)
	d.bad ||= err != nil
	for item in items { out += {number(d, item, 0, MAX_PARTS - 1)} }
	d.bad ||= card(out) != len(items)
	return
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
	r := record(&d, v, "cfg", "given", "held", "finished", "tries", "stage", "dest", "stopped", "claimed", "phase", "cause", "last")
	cfg := record(&d, q.field_value(r, "cfg"), "total", "first", "length", "size", "workers", "ranged", "digest")
	cause := record(&d, q.field_value(r, "cause"), "err", "part", "attempts", "cancelled", "mismatch")
	last := record(&d, q.field_value(r, "last"), "act", "part", "kind")
	row = Row {
		cfg = {
			total = number(&d, q.field_value(cfg, "total"), 1, MAX_TOTAL),
			first = number(&d, q.field_value(cfg, "first"), 0, MAX_TOTAL - 1),
			length = number(&d, q.field_value(cfg, "length"), 1, MAX_UNITS),
			size = number(&d, q.field_value(cfg, "size"), 1, MAX_UNITS),
			workers = number(&d, q.field_value(cfg, "workers"), 1, 3),
			ranged = flag(&d, cfg, "ranged"),
			digest = choice(&d, cfg, "digest", "none", "right", "wrong"),
		},
		act = choice(&d, last, "act", "init", "answer", "late", "cancel", "settle", "rest"),
		kind = choice(&d, last, "kind", "", "ok", "busy", "cut", "changed", "other", "ignored"),
		part = number(&d, q.field_value(last, "part"), 0, MAX_PARTS - 1),
		given = number(&d, q.field_value(r, "given"), 0, MAX_PARTS),
		claimed = number(&d, q.field_value(r, "claimed"), 0, MAX_PARTS),
		held = part_set(&d, q.field_value(r, "held")),
		finished = part_set(&d, q.field_value(r, "finished")),
		stopped = flag(&d, r, "stopped"),
		phase = choice(&d, r, "phase", "running", "done"),
		cause = {
			err = choice(&d, cause, "err", "", "Unavailable", "Invalid_Response", "Precondition_Failed", "Invalid_Input"),
			part = number(&d, q.field_value(cause, "part"), 0, MAX_PARTS),
			attempts = number(&d, q.field_value(cause, "attempts"), 0, 9),
			cancelled = flag(&d, cause, "cancelled"),
			mismatch = flag(&d, cause, "mismatch"),
		},
	}
	table(&d, q.field_value(r, "tries"), row.tries[:], 0, 9)
	table(&d, q.field_value(r, "stage"), row.stage[:], NOTHING, MAX_TOTAL - 1)
	table(&d, q.field_value(r, "dest"), row.dest[:], OLD, MAX_TOTAL - 1)
	c := row.cfg
	d.bad ||= c.first + c.length > c.total || (!c.ranged && c.length != c.total)
	d.bad ||= c.length <= c.size || (c.length + c.size - 1) / c.size > MAX_PARTS // else there are no parts
	d.bad ||= c.digest == "wrong" && c.first == 0 // the runner takes the digest of the object's start
	d.bad ||= (row.act == "answer") != (row.kind != "") || (row.part != 0 && row.act != "answer" && row.act != "late")
	return row, !d.bad
}

// follows says whether the action of row is possible after prev. Its effect is compared later.
follows :: proc(prev, row: Row) -> bool {
	if row.cfg != prev.cfg { return false }
	switch row.act {
	case "answer": return prev.phase == "running" && !prev.stopped && row.part in prev.held
	case "late": return prev.phase == "running" && prev.stopped && row.part in prev.held
	case "cancel": return prev.phase == "running" && !prev.stopped
	case "settle": return prev.phase == "running" && prev.held == {}
	case "rest": // the call has ended: nothing may change
		same := prev
		same.act, same.kind, same.part = "rest", "", 0
		return prev.phase == "done" && row == same
	}
	return false
}
