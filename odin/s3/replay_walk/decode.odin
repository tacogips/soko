#+build darwin
package main

import q "../../../quint-odin"

MAX_USED :: 3 // different tokens of the model
MAX_LISTED :: 12 // four answers with two objects and one prefix

// Config holds the limits of the client. bytes and response are in units of UNIT.
Config :: struct {
	pages, entries, bytes, tokens, response: int,
}

Page :: struct {
	size, text:              int, // units
	objects, prefixes, tok:  int,
	more:                    bool,
}

// List is a sequence without memory of its own. k > 0 is object k, k < 0 is prefix -k.
List :: struct {
	at: [MAX_LISTED]int,
	n:  int,
}

// Row is one state of ../specs/walk.qnt. Its strings are constants of this package.
Row :: struct {
	cfg:                           Config,
	act, why:                      string,
	page:                          Page,
	pages, entries, bytes, tokens: int,
	used, given, out:              List,
	room:                          int,
	phase, err:                    string,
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

number :: proc(d: ^Decode, v: q.Value, lo, hi: int) -> int {
	n, err := q.expect_int(v, int)
	if err != nil || n < lo || n > hi {
		d.bad = true
		return lo
	}
	return n
}

list :: proc(d: ^Decode, v: q.Value, most, lo, hi: int) -> (out: List) {
	items, err := q.expect_list(v)
	if err != nil || len(items) > most {
		d.bad = true
		return
	}
	for item, i in items {
		out.at[i] = number(d, item, lo, hi)
		d.bad ||= out.at[i] == 0
	}
	out.n = len(items)
	return
}

decode :: proc(v: q.Value) -> (row: Row, ok: bool) {
	d: Decode
	r := record(&d, v, "cfg", "pages", "entries", "bytes", "tokens", "used", "given", "out", "room", "phase", "err", "last")
	cfg := record(&d, q.field_value(r, "cfg"), "pages", "entries", "bytes", "tokens", "response")
	last := record(&d, q.field_value(r, "last"), "act", "page", "why")
	page := record(&d, q.field_value(last, "page"), "size", "text", "objects", "prefixes", "tok", "more")
	more, more_err := q.expect_bool(q.field_value(page, "more"))
	d.bad ||= more_err != nil
	row = Row{
		cfg = {
			pages = number(&d, q.field_value(cfg, "pages"), 1, 4),
			entries = number(&d, q.field_value(cfg, "entries"), 1, MAX_LISTED),
			bytes = number(&d, q.field_value(cfg, "bytes"), 1, 9),
			tokens = number(&d, q.field_value(cfg, "tokens"), 1, 9),
			response = number(&d, q.field_value(cfg, "response"), 1, 9),
		},
		act = choice(&d, last, "act", "init", "page", "fail", "rest"),
		why = choice(&d, last, "why", "", "gone", "garbage"),
		page = {
			size = number(&d, q.field_value(page, "size"), 0, 9),
			text = number(&d, q.field_value(page, "text"), 0, 9),
			objects = number(&d, q.field_value(page, "objects"), 0, 2),
			prefixes = number(&d, q.field_value(page, "prefixes"), 0, 1),
			tok = number(&d, q.field_value(page, "tok"), 0, MAX_USED),
			more = more,
		},
		pages = number(&d, q.field_value(r, "pages"), 0, 9),
		entries = number(&d, q.field_value(r, "entries"), 0, 99),
		bytes = number(&d, q.field_value(r, "bytes"), 0, 99),
		tokens = number(&d, q.field_value(r, "tokens"), 0, 99),
		used = list(&d, q.field_value(r, "used"), MAX_USED, 1, MAX_USED),
		given = list(&d, q.field_value(r, "given"), MAX_LISTED, -MAX_LISTED, MAX_LISTED),
		out = list(&d, q.field_value(r, "out"), MAX_LISTED, -MAX_LISTED, MAX_LISTED),
		room = number(&d, q.field_value(r, "room"), 0, 9),
		phase = choice(&d, r, "phase", "running", "done"),
		err = choice(&d, r, "err", "", "Limit", "Page_Budget", "Page_Missing_Token", "Page_Cycle",
			"Not_Found_Bucket", "Invalid_Response"),
	}
	d.bad ||= (row.act == "fail") != (row.why != "")
	if row.act == "page" {
		d.bad ||= row.page.text < 1 || row.page.size <= row.page.text // an answer has markup too
	} else {
		d.bad ||= row.page != {}
	}
	return row, !d.bad
}
