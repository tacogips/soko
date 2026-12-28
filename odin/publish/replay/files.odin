#+build darwin
package main

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import p "core:sys/posix"
import "../disk"
import objectfs "../../objectfs"
import s3 "../../s3"

BUCKET :: "bucket"
KEY :: "p/f"
Role :: enum {Other, Data, Grandparent, Root, Parent, Unknown}

Event :: struct {
	role: Role,
	name: string,
	flushed: bool,
}

Fixture :: struct {
	dir, root, grandparent, parent, destination: string,
	events: [80]Event,
	n: int,
	fail_at: int, // one-based sync call
	mutation: Mutation,
}

fixture :: proc(cfg: Config, mutation: Mutation) -> (Fixture, bool) {
	dir, e := os.make_directory_temp(".raven", "publish-replay-*", context.temp_allocator)
	if e != nil { return {}, false }
	f := Fixture{dir = dir, mutation = mutation}
	f.root = fmt.tprintf("%s/T", dir)
	f.grandparent = fmt.tprintf("%s/%s", f.root, BUCKET)
	f.parent = fmt.tprintf("%s/p", f.grandparent)
	f.destination = fmt.tprintf("%s/f", f.parent)
	ok := false
	defer if !ok { os.remove_all(dir) }
	seed := f.root
	if cfg.links[1] != "mine" { seed = f.grandparent }
	if cfg.links[0] != "mine" { seed = f.parent }
	if os.make_directory_all(seed) != nil { return {}, false }
	if cfg.old && os.write_entire_file(f.destination, "old") != nil { return {}, false }
	ok = true
	return f, true
}

name_at :: proc(f: ^Fixture) -> string {
	bytes, e := os.read_entire_file(f.destination, context.temp_allocator)
	if e != nil {
		path, ce := strings.clone_to_cstring(f.destination, context.temp_allocator)
		if ce != nil { return "error" }
		st: p.stat_t
		if p.lstat(path, &st) == .FAIL && p.get_errno() == .ENOENT { return "absent" }
		return "error"
	}
	switch string(bytes) {
	case "old": return "old"
	case "new": return "new"
	}
	return "wrong bytes"
}

same_inode :: proc(st: ^p.stat_t, path: string) -> bool {
	cs, e := strings.clone_to_cstring(path, context.temp_allocator)
	if e != nil { return false }
	named: p.stat_t
	return p.stat(cs, &named) == .OK && st.st_dev == named.st_dev && st.st_ino == named.st_ino
}

find_stage :: proc(f: ^Fixture) -> (string, int) {
	entries, e := os.read_directory_by_path(f.parent, -1, context.temp_allocator)
	if e != nil { return "", -1 }
	count := 0
	name := ""
	for entry in entries {
		if strings.has_prefix(entry.name, objectfs.STAGE_PREFIX) || strings.has_prefix(entry.name, s3.STAGE_PREFIX) {
			count += 1
			name = fmt.tprintf("%s/%s", f.parent, entry.name)
		}
	}
	return name, count
}

role_of :: proc(f: ^Fixture, fd: c.int) -> Role {
	st: p.stat_t
	if p.fstat(p.FD(fd), &st) != .OK { return .Unknown }
	switch transmute(u16)st.st_mode & 0o170000 {
	case 0o100000:
		path, count := find_stage(f)
		if count == 1 && same_inode(&st, path) { return .Data }
		return .Unknown
	case 0o040000:
		if same_inode(&st, f.parent) { return .Parent }
		if same_inode(&st, f.grandparent) { return .Grandparent }
		if same_inode(&st, f.root) { return .Root }
		return .Other
	}
	return .Unknown
}

observe_sync :: proc(user: rawptr, fd: c.int) -> c.int {
	f := (^Fixture)(user)
	if f.n >= len(f.events) { return p.EIO }
	event := &f.events[f.n]
	event.role, event.name = role_of(f, fd), name_at(f)
	f.n += 1
	if f.n == f.fail_at { return p.EIO }
	switch f.mutation {
	case .Data: if event.role == .Data { return 0 }
	case .Ancestor: if event.role == .Grandparent { return 0 }
	case .Parent: if event.role == .Parent { return 0 }
	case .None, .Plain_S3, .Discard, .Plain_Objectfs:
	}
	e := disk.sync_full(fd)
	event.flushed = e == 0
	return e
}
