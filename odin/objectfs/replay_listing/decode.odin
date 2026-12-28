#+build darwin
package main

import q "../../../quint-odin"

World :: struct {
	contents: [3]int,
	denied: [3]bool,
	blocked: bool,
}

Change :: struct {
	what: string,
	key: int,
}

Page :: struct {
	err: string,
	entries: [3]int, // key IDs in byte order, padded with zero
	omitted: int,
	truncated: bool,
	token: int,
}

Row :: struct {
	world, before: World,
	strict: bool,
	limit: int,
	act: string,
	from: int,
	change: Change,
	page: Page,
	phase: string,
	cursor, omitted: int,
	got: [3]bool,
	repeated: bool,
}

Decode :: struct {bad: bool}

record :: proc(d: ^Decode, v: q.Value, names: ..string) -> q.Record {
	r, err := q.expect_record(v)
	d.bad ||= err != nil || q.require_exact_fields(r, names) != nil
	return r
}

text :: proc(d: ^Decode, r: q.Record, name: string) -> string {
	s, err := q.expect_string(q.field_value(r, name))
	d.bad ||= err != nil
	return s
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

key_set :: proc(d: ^Decode, v: q.Value) -> [3]bool {
	set, err := q.expect_set(v)
	d.bad ||= err != nil
	out: [3]bool
	for item in set {
		k := number(d, item, 1, 3)
		out[k - 1] = true
	}
	return out
}

ordered :: proc(set: [3]bool) -> [3]int {
	out: [3]int
	n := 0
	for present, i in set {
		if present {
			out[n] = i + 1
			n += 1
		}
	}
	return out
}

world :: proc(d: ^Decode, v: q.Value) -> World {
	r := record(d, v, "value", "denied", "blocked")
	w := World{denied = key_set(d, q.field_value(r, "denied")), blocked = flag(d, r, "blocked")}
	values, err := q.expect_map(q.field_value(r, "value"))
	d.bad ||= err != nil || len(values) != 3
	for item in values {
		k := number(d, item.key, 1, 3)
		w.contents[k - 1] = number(d, item.value, 0, 2)
	}
	for denied, i in w.denied {
		d.bad ||= denied && w.contents[i] == 0
	}
	return w
}

decode :: proc(v: q.Value) -> (Row, bool) {
	d: Decode
	r := record(&d, v, "world", "before", "strict", "limit", "phase", "cursor",
		"got", "omitted", "repeated", "steady", "last")
	last := record(&d, q.field_value(r, "last"), "act", "change", "from", "page")
	change := record(&d, q.field_value(last, "change"), "what", "key")
	page := record(&d, q.field_value(last, "page"), "err", "entries", "omitted", "truncated", "token")
	row := Row{
		world = world(&d, q.field_value(r, "world")),
		before = world(&d, q.field_value(r, "before")),
		strict = flag(&d, r, "strict"),
		limit = number(&d, q.field_value(r, "limit"), 1, 2),
		act = text(&d, last, "act"),
		from = number(&d, q.field_value(last, "from"), 0, 3),
		change = {text(&d, change, "what"), number(&d, q.field_value(change, "key"), 0, 3)},
		page = {
			err = text(&d, page, "err"),
			entries = ordered(key_set(&d, q.field_value(page, "entries"))),
			omitted = number(&d, q.field_value(page, "omitted"), 0, 3),
			truncated = flag(&d, page, "truncated"),
			token = number(&d, q.field_value(page, "token"), 0, 3),
		},
		phase = text(&d, r, "phase"),
		cursor = number(&d, q.field_value(r, "cursor"), 0, 3),
		omitted = number(&d, q.field_value(r, "omitted"), 0, 3),
		got = key_set(&d, q.field_value(r, "got")),
		repeated = flag(&d, r, "repeated"),
	}
	_ = key_set(&d, q.field_value(r, "steady")) // model-only history of continuously present keys
	switch row.change.what {
	case "put", "remove", "deny", "allow": d.bad ||= row.change.key == 0
	case "none", "block", "unblock": d.bad ||= row.change.key != 0
	case: d.bad = true
	}
	switch row.act {
	case "init", "drain": d.bad ||= row.change.what != "none"
	case "outside": d.bad ||= row.change.what == "none"
	case "page": // The hook can run any modeled change.
	case: d.bad = true
	}
	switch row.phase {
	case "idle", "listing", "done", "failed":
	case: d.bad = true
	}
	switch row.page.err {
	case "none", "ok", "denied":
	case: d.bad = true
	}
	return row, !d.bad
}
