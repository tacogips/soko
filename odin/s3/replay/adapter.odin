#+build darwin
package main

import q "../../../quint-odin"

MAX_USED :: 3
NOT_YET :: -1 // Row.heard before the signal is requested

Config :: struct {
	op:              string,
	retries:         int,
	allowed, signed: bool,
}

// Row is one state of ../specs/s3.qnt. Its strings are constants of this package.
Row :: struct {
	cfg:                     Config,
	act, how, fault:         string,
	tok:                     int,
	more:                    bool,
	request, wrote, stage:   string,
	tries, sends, wait:      int,
	status, pages, heard:    int,
	cleanup:                 bool,
	used:                    [MAX_USED]int,
	n_used:                  int,
	phase, err, got:         string,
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

decode :: proc(v: q.Value) -> (row: Row, ok: bool) {
	d: Decode
	r := record(&d, v, "cfg", "request", "tries", "sends", "wait", "status", "wrote", "stage",
		"cleanup", "pages", "used", "heard", "phase", "err", "got", "last")
	cfg := record(&d, q.field_value(r, "cfg"), "op", "retries", "allowed", "signed")
	last := record(&d, q.field_value(r, "last"), "act", "how", "tok", "more", "fault")
	row = Row{
		cfg = {
			op = choice(&d, cfg, "op", "bytes", "file", "list"),
			retries = number(&d, q.field_value(cfg, "retries"), 0, 2),
			allowed = flag(&d, cfg, "allowed"),
			signed = flag(&d, cfg, "signed"),
		},
		act = choice(&d, last, "act", "init", "refuse", "exchange", "cancel", "rest"),
		how = choice(&d, last, "how", "", "clock", "dial", "cut", "busy", "big", "slow", "gone",
			"changed", "moved", "same", "trust", "bad", "stopped", "ok"),
		fault = choice(&d, last, "fault", "", "unlink", "rename", "both"),
		tok = number(&d, q.field_value(last, "tok"), 0, 3),
		more = flag(&d, last, "more"),
		request = choice(&d, r, "request", "head", "get", "page"),
		wrote = choice(&d, r, "wrote", "", "object", "foreign"),
		stage = choice(&d, r, "stage", "none", "owned", "orphaned"),
		tries = number(&d, q.field_value(r, "tries"), 0, 3),
		sends = number(&d, q.field_value(r, "sends"), 0, 9),
		wait = number(&d, q.field_value(r, "wait"), 0, 100),
		status = number(&d, q.field_value(r, "status"), 0, 599),
		pages = number(&d, q.field_value(r, "pages"), 0, 3),
		heard = number(&d, q.field_value(r, "heard"), NOT_YET, 9),
		cleanup = flag(&d, r, "cleanup"),
		phase = choice(&d, r, "phase", "running", "done"),
		err = choice(&d, r, "err", "", "Policy_Denied", "Clock", "Http_Error", "Not_Found_Bucket",
			"Not_Found_Object", "Precondition_Failed", "Redirect_Refused", "Not_Modified",
			"Tls_Validation", "Invalid_Response", "Unavailable", "Page_Missing_Token",
			"Page_Cycle", "Page_Budget", "File_Io", "Invalid_Input"),
		got = choice(&d, r, "got", "", "object", "foreign"),
	}
	used, err := q.expect_list(q.field_value(r, "used"))
	if err != nil || len(used) > MAX_USED { return row, false }
	for item, i in used { row.used[i] = number(&d, item, 1, 3) }
	row.n_used = len(used)
	d.bad ||= (row.act == "exchange") != (row.how != "")
	d.bad ||= row.act != "exchange" && (row.tok != 0 || row.more)
	d.bad ||= row.fault != "" && row.act != "exchange" && (row.act != "cancel" || row.fault != "unlink")
	return row, !d.bad
}
