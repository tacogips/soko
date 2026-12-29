#+build darwin
package main

import q "../../../quint-odin"

MAX_PARTS :: 3
NOTHING :: -1 // no piece of the memory

Parts :: bit_set[0 ..< MAX_PARTS]

// Config is one upload of parts - 1 full pieces and one byte.
Config :: struct {
	parts, workers: int,
	only, old:      bool, // create_only; an object of somebody else is there
}

// Row is one state of ../specs/bytes.qnt. Its strings are constants of this package.
Row :: struct {
	cfg:                         Config,
	act, kind:                   string,
	event_part:                  int, // of `last`
	given, claimed:              int,
	held, acked, told:           Parts,
	tries, stored, made:         [MAX_PARTS]int,
	object, phase, err:          string,
	part:                        int, // the part that failed first, from 1
	effect, abort:               string,
	open, stopped:               bool,
	cancelled, refused:          bool,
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

// table reads a map from 0 to MAX_PARTS - 1.
table :: proc(d: ^Decode, v: q.Value, lo, hi: int) -> (out: [MAX_PARTS]int) {
	items, err := q.expect_map(v)
	if err != nil || len(items) != MAX_PARTS {
		d.bad = true
		return
	}
	seen: Parts
	for item in items {
		i := number(d, item.key, 0, MAX_PARTS - 1)
		seen += {i}
		out[i] = number(d, item.value, lo, hi)
	}
	d.bad ||= card(seen) != MAX_PARTS
	return
}

decode :: proc(v: q.Value) -> (row: Row, ok: bool) {
	d: Decode
	r := record(&d, v,
		"cfg", "given", "held", "acked", "tries", "stored", "told", "stopped", "claimed", "object", "made", "open",
		"phase", "err", "part", "cancelled", "refused", "effect", "abort", "last")
	cfg := record(&d, q.field_value(r, "cfg"), "parts", "workers", "only", "old")
	last := record(&d, q.field_value(r, "last"), "act", "part", "kind")
	row = Row{
		cfg = {
			parts = number(&d, q.field_value(cfg, "parts"), 2, MAX_PARTS),
			workers = number(&d, q.field_value(cfg, "workers"), 1, MAX_PARTS),
			only = flag(&d, cfg, "only"),
			old = flag(&d, cfg, "old"),
		},
		act = choice(&d, last, "act", "init", "answer", "late", "cancel", "commit", "clean", "rest"),
		kind = choice(&d, last, "kind", "", "ok", "busy", "lost", "denied", "untagged", "answer"),
		event_part = number(&d, q.field_value(last, "part"), 0, MAX_PARTS - 1),
		given = number(&d, q.field_value(r, "given"), 0, MAX_PARTS),
		claimed = number(&d, q.field_value(r, "claimed"), 0, MAX_PARTS),
		held = part_set(&d, q.field_value(r, "held")),
		acked = part_set(&d, q.field_value(r, "acked")),
		told = part_set(&d, q.field_value(r, "told")),
		tries = table(&d, q.field_value(r, "tries"), 0, 9),
		stored = table(&d, q.field_value(r, "stored"), NOTHING, MAX_PARTS - 1),
		made = table(&d, q.field_value(r, "made"), NOTHING, MAX_PARTS - 1),
		object = choice(&d, r, "object", "absent", "theirs", "ours"),
		phase = choice(&d, r, "phase", "running", "abort", "done"),
		err = choice(&d, r, "err", "", "Unavailable", "Access_Denied", "Invalid_Response", "Invalid_Input", "Precondition_Failed"),
		part = number(&d, q.field_value(r, "part"), 0, MAX_PARTS),
		effect = choice(&d, r, "effect", "None", "Commit_Unknown", "Committed"),
		abort = choice(&d, r, "abort", "Unneeded", "Succeeded", "Failed"),
		open = flag(&d, r, "open"),
		stopped = flag(&d, r, "stopped"),
		cancelled = flag(&d, r, "cancelled"),
		refused = flag(&d, r, "refused"),
	}
	switch row.act {
	case "answer":
		d.bad ||= row.kind == "" || row.kind == "answer"
	case "late":
		d.bad ||= row.kind != "ok" && row.kind != "busy"
	case "commit":
		d.bad ||= row.kind != "answer" && row.kind != "lost" || row.event_part != 0
	case:
		d.bad ||= row.kind != "" || row.event_part != 0
	}
	return row, !d.bad
}

// first_row is the state in which every worker has its first part.
first_row :: proc(c: Config) -> (row: Row) {
	row = Row{
		cfg = c, act = "init", given = min(c.parts, c.workers), stored = NOTHING, made = NOTHING,
		object = "theirs" if c.old else "absent", open = true, phase = "running", effect = "None", abort = "Unneeded",
	}
	for p in 0 ..< row.given {
		row.held += {p}
		row.tries[p] = 1
	}
	return
}

// follows says whether the action of row is possible after prev. Its effect is compared later.
follows :: proc(prev, row: Row) -> bool {
	if row.cfg != prev.cfg { return false }
	switch row.act {
	case "answer":
		return prev.phase == "running" && !prev.stopped && row.event_part in prev.held
	case "late":
		return prev.phase == "running" && prev.stopped && row.event_part in prev.held && !(prev.cancelled && row.kind == "busy")
	case "cancel":
		return prev.phase == "running" && !prev.stopped && row.cfg.workers > 1
	case "commit":
		return prev.phase == "running" && !prev.stopped && prev.held == {}
	case "clean":
		return prev.phase == "abort"
	case "rest": // the call has ended: nothing may change
		same := prev
		same.act, same.kind, same.event_part = "rest", "", 0
		return prev.phase == "done" && row == same
	}
	return false
}
