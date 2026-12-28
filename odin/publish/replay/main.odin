#+build darwin
package main

import "core:fmt"
import "core:os"
import q "../../../quint-odin"

Config :: struct {
	durable, old: bool,
	kind: string,
	links: [2]string,
}

Action :: struct {
	act, res: string,
	data_lives, name_lives, links_live: bool,
}

Row :: struct {
	last: Action,
	op, outcome, name, name_disk, after, stage: string,
	links: [2]string,
	level: int,
	data_disk, cleanup_failed: bool,
}

Decode :: struct {bad: bool}

rec :: proc(d: ^Decode, v: q.Value) -> q.Record {
	x, err := q.expect_record(v)
	d.bad ||= err != nil
	return x
}

str :: proc(d: ^Decode, v: q.Value) -> string {
	x, err := q.expect_string(v)
	d.bad ||= err != nil
	return x
}

flag :: proc(d: ^Decode, v: q.Value) -> bool {
	x, err := q.expect_bool(v)
	d.bad ||= err != nil
	return x
}

num :: proc(d: ^Decode, v: q.Value) -> int {
	n, err := q.expect_int(v, int)
	d.bad ||= err != nil
	return n
}

links :: proc(d: ^Decode, v: q.Value) -> [2]string {
	m, err := q.expect_map(v)
	if err != nil || len(m) != 2 { d.bad = true; return {} }
	out: [2]string
	for entry in m {
		i := num(d, entry.key)
		if i < 0 || i >= len(out) || out[i] != "" { d.bad = true; return {} }
		out[i] = str(d, entry.value)
		if out[i] != "durable" && out[i] != "mine" && out[i] != "foreign" { d.bad = true }
	}
	return out
}

config :: proc(d: ^Decode, v: q.Value) -> Config {
	o := rec(d, v)
	c := Config{
		durable = flag(d, q.field_value(o, "durable")), old = flag(d, q.field_value(o, "old")),
		kind = str(d, q.field_value(o, "kind")), links = links(d, q.field_value(o, "links")),
	}
	d.bad ||= c.kind != "replace" && c.kind != "remove"
	return c
}

decode :: proc(d: ^Decode, o: q.Record) -> Row {
	last := rec(d, q.field_value(o, "last"))
	return {
		last = {
			act = str(d, q.field_value(last, "act")), res = str(d, q.field_value(last, "res")),
			data_lives = flag(d, q.field_value(last, "dataLives")), name_lives = flag(d, q.field_value(last, "nameLives")),
			links_live = flag(d, q.field_value(last, "linksLive")),
		},
		op = str(d, q.field_value(o, "op")), outcome = str(d, q.field_value(o, "outcome")), name = str(d, q.field_value(o, "name")),
		name_disk = str(d, q.field_value(o, "nameDisk")), after = str(d, q.field_value(o, "after")), stage = str(d, q.field_value(o, "stage")),
		links = links(d, q.field_value(o, "links")), level = num(d, q.field_value(o, "level")),
		data_disk = flag(d, q.field_value(o, "dataDisk")), cleanup_failed = flag(d, q.field_value(o, "cleanupFailed")),
	}
}

Mutation :: enum {None, Parent, Ancestor, Data, Plain_S3, Discard, Plain_Objectfs}

replay_trace :: proc(path: string, mutation := Mutation.None) -> (field: string, state: int, action: string) {
	trace: q.Trace
	parse_error, read_error := q.read_trace(&trace, path, context.allocator)
	if read_error != nil { return "read", 0, "decode" }
	if parse_error != nil { return "parse", 0, "decode" }
	defer q.destroy_trace(&trace)
	if len(trace.states) == 0 { return "states", 0, "decode" }

	d: Decode
	rows, ae := make([]Row, len(trace.states), context.temp_allocator)
	if ae != nil { return "allocation", 0, "decode" }
	cfg := config(&d, q.field_value(rec(&d, trace.states[0]), "cfg"))
	for item, i in trace.states {
		o := rec(&d, item)
		rows[i] = decode(&d, o)
		row_cfg := config(&d, q.field_value(o, "cfg"))
		if d.bad || row_cfg != cfg { return "decode", i, "decode" }
	}
	if rows[0].last.act != "init" { return "init", 0, "decode" }

	if cfg.kind == "replace" {
		s3_field, at := replay_s3(cfg, rows, mutation)
		if s3_field != "" { return s3_field, at, rows[at].last.act }
	}
	fs_field, at := replay_objectfs(cfg, rows, mutation)
	return fs_field, at, rows[at].last.act
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: publish-replay TRACE.itf.json...")
		os.exit(2)
	}
	for path in os.args[1:] {
		field, state, action := replay_trace(path)
		if field != "" {
			fmt.eprintfln("%s step %d action %s kind MISMATCH", path, state, action)
			fmt.eprintfln("  field %s differs", field)
			os.exit(1)
		}
		fmt.printfln("ok %s", path)
		free_all(context.temp_allocator)
	}
}
