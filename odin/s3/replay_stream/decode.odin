package main

import q "../../../quint-odin"

Config :: struct {
	kind:    string,
	retries: int,
}

Piece :: struct {
	v, i: int, // version of the object, place of the piece in it
}

MAX_TOLD :: 2
MAX_HEARD :: 3

Row :: struct {
	cfg:                          Config,
	act, how, say:                string,
	tries, wait, status:          int,
	version, sent:                int,
	told:                         [MAX_TOLD]int,
	n_told, tell_try:             int,
	heard:                        [MAX_HEARD]Piece,
	n_heard:                      int,
	phase, err:                   string,
	cancelled:                    bool,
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

items :: proc(d: ^Decode, r: q.Record, name: string, most: int) -> []q.Value {
	list, err := q.expect_list(q.field_value(r, name))
	if err != nil || len(list) > most {
		d.bad = true
		return nil
	}
	return ([]q.Value)(list)
}

pieces_of :: proc(kind: string) -> int {
	switch kind {
	case "empty": return 0
	case "range": return 2
	}
	return 3
}

decode :: proc(v: q.Value) -> (row: Row, ok: bool) {
	d: Decode
	r := record(&d, v, "cfg", "tries", "wait", "status", "version", "sent", "told", "tellTry", "heard", "phase", "err", "cancelled", "last")
	cfg := record(&d, q.field_value(r, "cfg"), "kind", "retries")
	last := record(&d, q.field_value(r, "last"), "act", "how", "say")
	row = Row{
		cfg = {
			kind = choice(&d, cfg, "kind", "whole", "range", "unsized", "empty"),
			retries = number(&d, q.field_value(cfg, "retries"), 0, 2),
		},
		act = choice(&d, last, "act", "init", "refuse", "accept", "piece", "break", "end", "rest"),
		how = choice(&d, last, "how", "", "dial", "trust", "busy", "gone", "changed", "same", "other", "large", "cut", "garbled"),
		say = choice(&d, last, "say", "", "go", "stop", "refuse"),
		tries = number(&d, q.field_value(r, "tries"), 0, 3),
		wait = number(&d, q.field_value(r, "wait"), 0, 100),
		status = number(&d, q.field_value(r, "status"), 0, 599),
		version = number(&d, q.field_value(r, "version"), 0, 2),
		sent = number(&d, q.field_value(r, "sent"), 0, 3),
		tell_try = number(&d, q.field_value(r, "tellTry"), 0, 3),
		phase = choice(&d, r, "phase", "idle", "body", "done"),
		err = choice(&d, r, "err", "", "Unavailable", "Tls_Validation", "Not_Found_Object", "Precondition_Failed",
			"Not_Modified", "Invalid_Response", "Limit", "Invalid_Input"),
		cancelled = flag(&d, r, "cancelled"),
	}
	for item in items(&d, r, "told", MAX_TOLD) {
		row.told[row.n_told] = number(&d, item, 1, 2)
		row.n_told += 1
	}
	for item in items(&d, r, "heard", MAX_HEARD) {
		p := record(&d, item, "v", "i")
		row.heard[row.n_heard] = {v = number(&d, q.field_value(p, "v"), 1, 2), i = number(&d, q.field_value(p, "i"), 0, 2)}
		row.n_heard += 1
	}
	switch row.act {
	case "refuse":
		d.bad ||= row.how == "" || row.how == "cut" || row.how == "garbled" || row.say != ""
		d.bad ||= row.how == "large" && row.cfg.kind != "whole" && row.cfg.kind != "range"
	case "break":
		d.bad ||= row.how != "cut" && row.how != "garbled" || row.say != ""
	case "piece":
		d.bad ||= row.how != "" || row.say == ""
	case "end":
		d.bad ||= row.how != "" || row.say != "go" && row.say != "refuse"
	case:
		d.bad ||= row.how != "" || row.say != ""
	}
	return row, !d.bad
}

// follows says whether a row may come after another one. It looks at what the network does. What the
// client must do is left to the comparison with it.
follows :: proc(before, row: Row) -> bool {
	if row.cfg != before.cfg { return false }
	switch row.act {
	case "refuse":
		return before.phase == "idle" && row.version == 0 && row.sent == 0
	case "accept":
		return before.phase == "idle" && row.version != 0 && row.sent == 0
	case "piece":
		return before.phase == "body" && row.version == before.version && row.sent == before.sent + 1 && row.sent <= pieces_of(row.cfg.kind)
	case "break":
		return before.phase == "body" && row.version == 0 && row.sent == 0
	case "end":
		return before.phase == "body" && row.version == before.version && row.sent == before.sent
	case "rest": // the call has ended: nothing may change
		same := before
		same.act, same.how, same.say = "rest", "", ""
		return before.phase == "done" && row == same
	}
	return false
}
