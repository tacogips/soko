#+build darwin
package main

import "core:fmt"
import "core:os"
import p "core:sys/posix"
import objectfs "../../objectfs"
import s3 "../../s3"

Observed :: struct {
	name_disk, name, after, stage: string,
	links: [2]string,
	level: int,
	data_disk, cleanup_failed: bool,
}

record :: proc(o: ^Observed, e: Event) {
	if !e.flushed { return }
	switch e.role {
	case .Data: o.data_disk = true
	case .Grandparent: o.links[0] = "durable"; o.level += 1
	case .Root: o.links[1] = "durable"; o.level += 1
	case .Parent: o.name_disk = e.name
	case .Other, .Unknown:
	}
}

crash :: proc(o: Observed, action: Action) -> string {
	if (o.links[0] != "durable" || o.links[1] != "durable") && !action.links_live { return "absent" }
	name := o.name if action.name_lives else o.name_disk
	if name == "new" && !o.data_disk && !action.data_lives { return "torn" }
	return name
}

replay_s3 :: proc(cfg: Config, rows: []Row, mutation: Mutation) -> (string, int) {
	f, ok := fixture(cfg, mutation)
	if !ok { return "s3 fixture", 0 }
	defer os.remove_all(f.dir)
	fault := s3.Stage_Fault{sync = observe_sync, user = &f}
	stage, e := s3.stage_create(f.destination, context.allocator, cfg.durable && mutation != .Plain_S3, &fault)
	if e != .None { return "s3 stage_create", 0 }
	defer s3.stage_discard(&stage)
	bytes := "new"
	if p.write(p.FD(stage.fd), raw_data(bytes), len(bytes)) != len(bytes) { return "s3 write", 0 }
	o := Observed{name_disk = name_at(&f), links = cfg.links, stage = "owned"}

	for row, i in rows {
		action := row.last
		switch action.act {
		case "init", "Rest":
		case "Crash":
			o.after = crash(o, action)
		case "Cleanup":
			fault.deny_cleanup = action.res == "Failed"
			if mutation != .Discard {
				o.cleanup_failed = s3.stage_discard(&stage) != .None
				o.stage = "remnant" if o.cleanup_failed else "removed"
			}
		case:
			before := f.n
			f.fail_at = 0
			fault.point, fault.remaining = .None, 0
			if action.res == "Failed" {
				fault.remaining = 1
				switch action.act {
				case "Close": fault.point = .Close
				case "Rename": fault.point = .Rename
				case "Sync_Data":
					if cfg.durable { f.fail_at = f.n + 1 } else { fault.point = .Sync }
				case "Sync_Ancestor", "Sync_Parent": f.fail_at = f.n + 1
				case: return "s3 action", i
				}
			}
			op, result := s3.stage_step(&stage)
			if fmt.tprint(op) != action.act { return "op", i }
			if action.act == "Sync_Ancestor" && action.res == "Last" {
				for result == .Ok && f.n - before < 64 {
					op, result = s3.stage_step(&stage)
					if op != .Sync_Ancestor { return "op", i }
				}
			}
			if fmt.tprint(result) != action.res { return "result", i }
			for event in f.events[before:f.n] {
				if event.role == .Unknown { return "sync descriptor", i }
				record(&o, event)
			}
			if op == .Rename && result == .Ok { o.stage = "renamed" }
		}
		o.name = name_at(&f)
		_, stage_count := find_stage(&f)
		want_count := 1 if row.stage == "owned" || row.stage == "remnant" else 0
		if stage_count != want_count || o.stage != row.stage { return "stage", i }
		if fmt.tprint(stage.pub.op) != row.op { return "op", i }
		if fmt.tprint(stage.pub.outcome) != row.outcome { return "outcome", i }
		if o.data_disk != row.data_disk { return "dataDisk", i }
		if o.links != row.links || o.level != row.level { return "links", i }
		if o.name != row.name { return "name", i }
		if o.name_disk != row.name_disk { return "nameDisk", i }
		if o.cleanup_failed != row.cleanup_failed { return "cleanupFailed", i }
		if o.after != row.after { return "after", i }
	}
	return "", 0
}

replay_objectfs :: proc(cfg: Config, rows: []Row, mutation: Mutation) -> (string, int) {
	f, ok := fixture(cfg, mutation)
	if !ok { return "objectfs fixture", 0 }
	defer os.remove_all(f.dir)
	base, be := objectfs.trusted_dir_open(f.dir)
	if be != .None { return "objectfs base", 0 }
	defer objectfs.trusted_dir_close(&base)
	// The extra default bucket lets the modeled put make the target bucket.
	store, se := objectfs.store_open(base, "T", "default", durable = cfg.durable && mutation != .Plain_Objectfs)
	if se != .None { return "objectfs open", 0 }
	defer objectfs.store_close(store)
	sc, scope_error := objectfs.store_scope(store, BUCKET)
	if scope_error != .None { return "objectfs scope", 0 }
	store.fault = {sync = observe_sync, user = &f}

	want: [4]Event
	n := 0
	last := rows[len(rows) - 1]
	failure := false
	ancestor := 0
	at := 0
	for row, i in rows[1:] {
		action := row.last
		failed := action.res == "Failed"
		role := Role.Unknown
		switch action.act {
		case "Sync_Data": if cfg.durable { role = .Data }
		case "Sync_Ancestor":
			if action.res != "Last" {
				role = .Grandparent if ancestor == 0 else .Root
				ancestor += 1
			}
		case "Sync_Parent": role = .Parent
		case "Close": if failed { store.fault.point = .Close }
		case "Rename": if failed { store.fault.point = .Rename }
		case "Unlink": if failed { store.fault.point = .Unlink }
		case "Cleanup": if failed { store.fault.deny_cleanup = 1 }
		case "Crash", "Rest": continue
		case: return "objectfs action", i + 1
		}
		at = i + 1
		if action.act == "Sync_Data" && failed && !cfg.durable { store.fault.point = .Sync }
		if role != .Unknown {
			if n >= len(want) { return "objectfs trace sync count", i + 1 }
			want[n] = {role, row.name, !failed}
			n += 1
			if failed { f.fail_at = n }
		}
		if failed && action.act != "Cleanup" { failure = true }
	}
	store.fault.remaining = 1

	state: objectfs.Write_State
	primary: objectfs.Error
	e: objectfs.Error
	if cfg.kind == "remove" {
		e = objectfs.object_delete(sc, KEY, &state)
	} else {
		r, put_error := objectfs.object_put_bytes(sc, KEY, transmute([]byte)string("new"), "", primary = &primary, state = &state)
		e = put_error
		objectfs.put_result_destroy(&r, context.allocator)
	}
	if f.n < n || (last.outcome != "Running" && f.n != n) { return "objectfs syncs", at }
	for event, i in f.events[:n] {
		if event != want[i] { return "objectfs syncs", at }
	}
	if last.outcome == "Running" { return "", 0 }

	expected_error := objectfs.Error.None
	if last.cleanup_failed {
		expected_error = .Cleanup_Failed
		if primary != .Io { return "objectfs primary", at }
	} else if failure {
		expected_error = .Io
	}
	if e != expected_error { return "objectfs error", at }
	if fmt.tprint(state) != last.outcome { return "objectfs outcome", at }
	if last.name != name_at(&f) { return "objectfs name", at }
	_, stage_count := find_stage(&f)
	if stage_count != (1 if last.cleanup_failed else 0) { return "objectfs stage", at }
	return "", 0
}
