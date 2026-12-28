#+build darwin
package main

import q "../../../quint-odin"

PARTS :: 3 // of the longest version
MAX_CALLS :: 3
MARK :: 10 // unit u of version v has the mark v * MARK + u; a call that begins at unit f has the name v * MARK + f
MAX_MARK :: 2 * MARK + PARTS
NOTHING :: -1
OLD :: -2 // a unit of the destination before the first publication
TORN :: -3 // damaged bytes, or a damaged entry

// LENGTHS are the units of each version. One unit is one part.
@(rodata)
LENGTHS := [?]int{3, 3, 2}

Entry :: struct {
	name, bytes: int,
}

NO_ENTRY :: Entry{NOTHING, NOTHING}

Last :: struct {
	act:            string,
	version, first: int,
	digest, kind:   string,
	part:           int,
	data:           bool,
}

// Row is one state of ../specs/resume.qnt. Its strings are constants of this package.
Row :: struct {
	server:            int,
	data:              [PARTS]int,
	table:             [PARTS]Entry,
	fresh, gets, kept: [PARTS]bool,
	phase:             string,
	name:              int,
	digest:            string,
	at:                int,
	err:               string,
	dest:              [PARTS]int,
	shown, calls:      int,
	last:              Last,
}

// parts_of is the number of units that a call wants.
parts_of :: proc(name: int) -> int { return LENGTHS[name / MARK] - name % MARK }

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

number :: proc(d: ^Decode, v: q.Value, lo, hi: int) -> int {
	n, err := q.expect_int(v, int)
	if err != nil || n < lo || n > hi {
		d.bad = true
		return lo
	}
	return n
}

members :: proc(d: ^Decode, v: q.Value) -> (out: [PARTS]bool) {
	items, err := q.expect_set(v)
	d.bad ||= err != nil
	for item in items {
		p := number(d, item, 0, PARTS - 1)
		d.bad ||= out[p]
		out[p] = true
	}
	return
}

// by_part gives the values of a map from every part.
by_part :: proc(d: ^Decode, v: q.Value) -> (out: [PARTS]q.Value) {
	items, err := q.expect_map(v)
	d.bad ||= err != nil || len(items) != PARTS
	seen: [PARTS]bool
	for item in items {
		p := number(d, item.key, 0, PARTS - 1)
		d.bad ||= seen[p]
		seen[p] = true
		out[p] = item.value
	}
	return
}

decode :: proc(v: q.Value) -> (row: Row, ok: bool) {
	d: Decode
	r := record(&d, v, "server", "data", "table", "fresh", "phase", "name", "digest", "at", "gets", "kept", "err", "dest", "shown", "calls", "last")
	last := record(&d, q.field_value(r, "last"), "act", "version", "first", "digest", "kind", "part", "data")
	data, data_error := q.expect_bool(q.field_value(last, "data"))
	d.bad ||= data_error != nil
	row = Row {
		server = number(&d, q.field_value(r, "server"), 0, len(LENGTHS) - 1),
		fresh = members(&d, q.field_value(r, "fresh")),
		gets = members(&d, q.field_value(r, "gets")),
		kept = members(&d, q.field_value(r, "kept")),
		phase = choice(&d, r, "phase", "idle", "running"),
		name = number(&d, q.field_value(r, "name"), OLD, 2 * MARK + 1),
		digest = choice(&d, r, "digest", "right", "wrong"),
		at = number(&d, q.field_value(r, "at"), 0, PARTS),
		err = choice(&d, r, "err", "", "dead", "Unavailable", "Precondition_Failed", "Invalid_Response", "File_Io"),
		shown = number(&d, q.field_value(r, "shown"), OLD, 2 * MARK + 1),
		calls = number(&d, q.field_value(r, "calls"), 0, MAX_CALLS),
		last = {
			act = choice(&d, last, "act", "init", "change", "call", "answer", "die", "settle", "lose", "rest"),
			version = number(&d, q.field_value(last, "version"), 0, len(LENGTHS) - 1),
			first = number(&d, q.field_value(last, "first"), 0, 1),
			digest = choice(&d, last, "digest", "", "right", "wrong"),
			kind = choice(&d, last, "kind", "", "ok", "cut", "changed", "left", "fault"),
			part = number(&d, q.field_value(last, "part"), 0, PARTS - 1),
			data = data,
		},
	}
	// Names are 0, 1, 10, 11, 20 and 21, or OLD.
	for name in ([2]int{row.name, row.shown}) { d.bad ||= name != OLD && (name < 0 || name % MARK > 1) }
	for value, p in by_part(&d, q.field_value(r, "data")) { row.data[p] = number(&d, value, TORN, MAX_MARK) }
	for value, p in by_part(&d, q.field_value(r, "dest")) { row.dest[p] = number(&d, value, OLD, MAX_MARK) }
	for value, p in by_part(&d, q.field_value(r, "table")) {
		entry := record(&d, value, "name", "bytes")
		row.table[p] = {number(&d, q.field_value(entry, "name"), TORN, MAX_MARK), number(&d, q.field_value(entry, "bytes"), TORN, MAX_MARK)}
	}
	return row, !d.bad
}

// follows says whether the event of row is possible after prev and what it means for the server,
// the caller and the disk. What the client does with it is compared later.
follows :: proc(prev, row: Row) -> bool {
	last := row.last
	calls := prev.calls + 1 if last.act == "call" else prev.calls
	server := last.version if last.act == "change" else prev.server
	if row.calls != calls || row.server != server { return false }
	if last.act != "call" && row.name != prev.name { return false }
	if last.act != "answer" && last.act != "settle" && last.kind != "" { return false }
	running := prev.phase == "running"
	asking := running && prev.at < parts_of(prev.name)
	switch last.act {
	case "change":
		return last.version != prev.server && row.phase == prev.phase && (!running || row.digest == prev.digest)
	case "call":
		return !running && row.phase == "running" && row.name == row.server * MARK + last.first && last.digest != "" && row.digest == last.digest
	case "answer":
		if !asking || last.part != prev.at || row.digest != prev.digest { return false }
		same := prev.server == prev.name / MARK
		switch last.kind {
		case "ok": return same && row.phase == "running"
		case "cut": return same && row.phase == "idle"
		case "changed": return !same && row.phase == "idle"
		}
	case "die":
		return asking && row.phase == "idle" && row.digest == prev.digest
	case "settle":
		if !running || asking || row.phase != "idle" || row.digest != prev.digest { return false }
		return last.kind == "" || (last.kind == "left" || last.kind == "fault") && row.digest == "right"
	case "lose":
		return !running && row.phase == "idle" && prev.fresh[last.part] && prev.data[last.part] != NOTHING
	case "rest": // nothing may change
		same := prev
		same.last = {act = "rest"}
		return !running && prev.calls == MAX_CALLS && row == same
	}
	return false
}
