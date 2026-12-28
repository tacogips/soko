#+build darwin
package main

import "core:fmt"
import "core:os"
import q "../../../quint-odin"
import fs ".."

Mutation :: enum {None, Entries, Omitted, Strict, Token, Contents}

Hook :: struct {
	fixture: ^Fixture,
	change: Change,
	mutation: Mutation,
	hit, ok: bool,
}

change_during_page :: proc(user: rawptr, step: fs.List_Step, _: string) {
	if step != .Page do return
	h := cast(^Hook)user
	h.hit = true
	h.ok = apply(h.fixture, h.change, h.mutation)
}

status :: proc(err: fs.Error) -> string {
	#partial switch err {
	case .None: return "ok"
	case .Access_Denied: return "denied"
	}
	return fmt.tprintf("%v", err)
}

Caller :: struct {
	cursor: int,
	got: [3]bool,
	top, omitted: int,
	phase: string,
	repeated: bool,
}

page_call :: proc(f: ^Fixture, caller: ^Caller, row: Row, mutation: Mutation) -> (page: Page, ok: bool) {
	al := context.temp_allocator
	strict := row.strict && mutation != .Strict
	if row.act == "drain" {
		ids, err := fs.object_list_ids(f.scope, "", al, strict, &page.omitted)
		defer fs.object_ids_destroy(ids, al)
		page.err = status(err)
		if len(ids) > len(page.entries) do return page, false
		for id, i in ids {
			page.entries[i] = key_id(id.key)
			if id.bucket != BUCKET do return page, false
		}
		return page, true
	}

	h := Hook{fixture = f, change = row.change, mutation = mutation}
	if row.change.what != "none" {
		f.store.fault = fs.Fault{on_list = change_during_page, user = &h}
	}
	actual, err := fs.object_list(f.scope, {
		strict = strict, max_keys = u32(row.limit), continuation_token = KEYS[caller.cursor],
	}, al)
	f.store.fault = {}
	defer fs.list_page_destroy(&actual, al)
	page.err, page.truncated, page.omitted, page.token = status(err), actual.truncated, actual.omitted, key_id(actual.next_token)
	if len(actual.entries) > len(page.entries) do return page, false
	for entry, i in actual.entries {
		page.entries[i] = key_id(entry.key)
	}
	if mutation == .Entries {
		page.entries = {page.entries[1], page.entries[2], 0}
	}
	if mutation == .Omitted do page.omitted = 0
	if mutation == .Token && page.truncated {
		page.token = 0
		for id in page.entries {
			if id != 0 do page.token = id
		}
	}
	return page, row.change.what == "none" || (h.hit && h.ok)
}

compare_page :: proc(a, e: Page) -> string {
	if a.err != e.err do return "error"
	if a.entries != e.entries do return "entries"
	if a.omitted != e.omitted do return "omitted"
	if a.truncated != e.truncated do return "truncated"
	if a.token != e.token do return "token"
	return ""
}

compare_world :: proc(a, e: World) -> string {
	if a.contents != e.contents do return "contents"
	if a.denied != e.denied do return "denied"
	if a.blocked != e.blocked do return "blocked"
	return ""
}

update_caller :: proc(c: ^Caller, page: Page) {
	c.omitted += page.omitted
	for id in page.entries {
		if id == 0 do break
		c.repeated ||= id <= c.top
		c.top = max(c.top, id)
		c.got[id - 1] = true
	}
	c.phase = "failed" if page.err != "ok" else ("listing" if page.truncated else "done")
	if page.truncated do c.cursor = page.token
}

compare_caller :: proc(c: Caller, row: Row) -> string {
	if c.cursor != row.cursor do return "cursor"
	if c.phase != row.phase do return "phase"
	if c.got != row.got do return "got"
	if c.omitted != row.omitted do return "total omitted"
	if c.repeated != row.repeated do return "repeated"
	return ""
}

replay_trace :: proc(path: string, mutation := Mutation.None) -> (code: int, field: string, step: int, action: string) {
	trace: q.Trace
	pe, re := q.read_trace(&trace, path, context.allocator)
	if pe != nil || re != nil do return 2, "read trace", 0, "decode"
	defer q.destroy_trace(&trace)
	if len(trace.states) == 0 do return 2, "empty trace", 0, "decode"

	initial, decoded := decode(trace.states[0])
	if !decoded || initial.act != "init" do return 2, "initial state", 0, "decode"
	f: Fixture
	if !start(&f) do return 2, "fixture", 0, "init"
	defer fs.store_close(f.store)
	if !permissions_bind(&f) {
		_ = cleanup(&f)
		return 2, "permission changes must bind; use an ordinary user", 0, "init"
	}
	if !seed(&f, initial.world) do return 2, "seed", 0, "init"
	preserved := true
	defer if preserved {
		// A mutation control fails on purpose, so only a real failure keeps its files.
		if mutation != .None {
			_ = cleanup(&f)
		} else {
			fmt.eprintfln("fixture kept at %s", f.dir)
		}
	}

	caller := Caller{phase = "idle"}
	previous, ok := snapshot(&f)
	if !ok do return 1, "initial snapshot", 0, "init"
	for v, i in trace.states {
		row, valid := decode(v)
		if !valid || (row.act == "init") != (i == 0) ||
		   row.strict != initial.strict || row.limit != initial.limit {
			return 2, "state", i, "decode"
		}
		if diff := compare_world(previous, row.before); diff != "" do return 1, diff, i, row.act
		if row.from != caller.cursor do return 1, "from", i, row.act
		actual := Page{err = "none"}
		switch row.act {
		case "init":
		case "outside":
			if !apply(&f, row.change, mutation) do return 1, "outside change", i, row.act
		case "page", "drain":
			actual, ok = page_call(&f, &caller, row, mutation)
			if !ok do return 1, "page action", i, row.act
		}
		if diff := compare_page(actual, row.page); diff != "" do return 1, diff, i, row.act
		if row.act == "page" || row.act == "drain" do update_caller(&caller, actual)
		if diff := compare_caller(caller, row); diff != "" do return 1, diff, i, row.act
		got, readable := snapshot(&f)
		if !readable do return 1, "snapshot", i, row.act
		if diff := compare_world(got, row.world); diff != "" do return 1, diff, i, row.act
		previous = got
	}
	if !cleanup(&f) do return 2, "fixture cleanup", len(trace.states) - 1, "cleanup"
	preserved = false
	return 0, "", 0, ""
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: listing-replay TRACE.itf.json...")
		os.exit(2)
	}
	for path in os.args[1:] {
		code, field, step, action := replay_trace(path)
		switch code {
		case 1:
			fmt.eprintfln("%s step %d action %s kind MISMATCH", path, step, action)
			fmt.eprintfln("  field %s differs", field)
		case 2:
			fmt.eprintfln("%s step %d action %s: %s", path, step, action, field)
		}
		if code != 0 do os.exit(code)
		fmt.printfln("ok %s", path)
		free_all(context.temp_allocator)
	}
}
