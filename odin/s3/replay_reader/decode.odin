package main

import q "../../../quint-odin"

SIZE :: 10 // units of the object
RETRIES :: 1

// Span is a range in units.
Span :: struct {
	at, len: int,
}

MAX_WANTS :: 5
MAX_SPANS :: 2

// Ask is one call that a trace may name, written down apart from the model.
Ask :: struct {
	name:  string,
	wants: [MAX_WANTS]Span,
	n:     int,
	spans: [MAX_SPANS]Span, // the requests that it must send, if the tail does not answer it
	m:     int,
	tail:  bool, // prefetch_tail
	one:   bool, // read_range
}

ASKS := [?]Ask {
	{name = "joined", wants = {{5, 2}, {0, 2}, {3, 1}, {0, 0}, {5, 2}}, n = 5, spans = {{0, 4}, {5, 2}}, m = 2},
	{name = "long", wants = {0 = {1, 7}, 1 = {2, 2}, 2 = {9, 1}}, n = 3, spans = {{1, 7}, {9, 1}}, m = 2},
	{name = "empty", wants = {0 = {10, 0}}, n = 1},
	{name = "one", wants = {0 = {6, 3}}, n = 1, spans = {0 = {6, 3}}, m = 1, one = true},
	{name = "early", wants = {0 = {5, 3}}, n = 1, spans = {0 = {5, 3}}, m = 1, one = true},
	{name = "tail4", wants = {0 = {6, 4}}, n = 1, spans = {0 = {6, 4}}, m = 1, tail = true},
	{name = "tail2", wants = {0 = {8, 2}}, n = 1, spans = {0 = {8, 2}}, m = 1, tail = true},
}

Unit :: struct {
	v, i: int, // version of the object, place in it
}

Units :: struct {
	of: [SIZE]Unit,
	n:  int,
}

Row :: struct {
	now, pinned:      int,
	kept, had:        Span,
	bytes:            Units,
	ask:              int, // index in ASKS, -1 before the first call
	got:              [MAX_SPANS]Units,
	n_got:            int,
	tries, sent:      int,
	out:              [MAX_WANTS]Units,
	n_out:            int,
	err, phase:       string,
	act, kind:        string,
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

number :: proc(d: ^Decode, v: q.Value, lo, hi: int) -> int {
	n, err := q.expect_int(v, int)
	if err != nil || n < lo || n > hi {
		d.bad = true
		return lo
	}
	return n
}

items :: proc(d: ^Decode, v: q.Value, most: int) -> []q.Value {
	list, err := q.expect_list(v)
	if err != nil || len(list) > most {
		d.bad = true
		return nil
	}
	return ([]q.Value)(list)
}

span :: proc(d: ^Decode, v: q.Value) -> Span {
	r := record(d, v, "at", "len")
	return {number(d, q.field_value(r, "at"), 0, SIZE), number(d, q.field_value(r, "len"), 0, SIZE)}
}

units :: proc(d: ^Decode, v: q.Value) -> (u: Units) {
	for item in items(d, v, SIZE) {
		pair, err := q.expect_tuple(item, 2)
		if err != nil {
			d.bad = true
			return
		}
		u.of[u.n] = {number(d, pair[0], 1, 2), number(d, pair[1], 0, SIZE - 1)}
		u.n += 1
	}
	return
}

// ask finds the call and compares what the model says about it with the table above.
ask :: proc(d: ^Decode, v: q.Value) -> int {
	r := record(d, v, "name", "wants", "spans", "tail")
	name, ne := q.expect_string(q.field_value(r, "name"))
	tail, te := q.expect_bool(q.field_value(r, "tail"))
	a := Ask{tail = tail}
	for item in items(d, q.field_value(r, "wants"), MAX_WANTS) {
		a.wants[a.n] = span(d, item)
		a.n += 1
	}
	for item in items(d, q.field_value(r, "spans"), MAX_SPANS) {
		a.spans[a.m] = span(d, item)
		a.m += 1
	}
	d.bad ||= ne != nil || te != nil
	for known, i in ASKS {
		if known.name != name { continue }
		a.name, a.one = known.name, known.one
		d.bad ||= a != known
		return i
	}
	d.bad ||= name != "" || a != {}
	return -1
}

decode :: proc(v: q.Value) -> (row: Row, ok: bool) {
	d: Decode
	r := record(&d, v, "now", "pinned", "kept", "bytes", "had", "ask", "got", "tries", "sent", "out", "err", "phase", "last")
	last := record(&d, q.field_value(r, "last"), "act", "kind")
	row = Row{
		now = number(&d, q.field_value(r, "now"), 1, 2),
		pinned = number(&d, q.field_value(r, "pinned"), 0, 2),
		kept = span(&d, q.field_value(r, "kept")),
		had = span(&d, q.field_value(r, "had")),
		bytes = units(&d, q.field_value(r, "bytes")),
		ask = ask(&d, q.field_value(r, "ask")),
		tries = number(&d, q.field_value(r, "tries"), 0, RETRIES + 1),
		sent = number(&d, q.field_value(r, "sent"), 0, MAX_SPANS * (RETRIES + 1)),
		err = choice(&d, r, "err", "", "Unavailable", "Precondition_Failed", "Not_Found_Object", "Invalid_Response"),
		phase = choice(&d, r, "phase", "closed", "idle", "running"),
		act = choice(&d, last, "act", "init", "open", "call", "answer", "replace", "rest"),
	}
	for item in items(&d, q.field_value(r, "got"), MAX_SPANS) {
		row.got[row.n_got] = units(&d, item)
		row.n_got += 1
	}
	for item in items(&d, q.field_value(r, "out"), MAX_WANTS) {
		row.out[row.n_out] = units(&d, item)
		row.n_out += 1
	}
	switch row.act {
	case "open":
		row.kind = choice(&d, last, "kind", "ok", "weak", "unsized", "gone")
	case "call":
		row.kind = choice(&d, last, "kind", "joined", "long", "empty", "one", "early", "tail4", "tail2")
		d.bad ||= row.ask < 0 || ASKS[max(row.ask, 0)].name != row.kind
	case "answer":
		row.kind = choice(&d, last, "kind", "serve", "ignored", "busy", "cut")
	case:
		row.kind = choice(&d, last, "kind", "")
	}
	return row, !d.bad
}

// follows says whether a row may come after another one. It looks at what the world does. What the
// reader must do is left to the comparison with it.
follows :: proc(before, row: Row) -> bool {
	if row.now != before.now + (1 if row.act == "replace" else 0) { return false }
	if row.act != "call" && (row.ask != before.ask || row.had != before.had) { return false }
	switch row.act {
	case "open":
		return before.act == "init"
	case "call":
		return before.phase == "idle"
	case "answer":
		return before.phase == "running"
	case "replace": // nothing but the object changes
		same := before
		same.now, same.act, same.kind = row.now, row.act, row.kind
		return before.phase != "closed" && row == same
	case "rest":
		same := before
		same.act, same.kind = "rest", ""
		return before.phase == "closed" && before.act != "init" && row == same
	}
	return false
}
