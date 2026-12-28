#+build darwin
package main

import "core:fmt"
import "core:os"
import "core:strings"
import p "core:sys/posix"
import fs ".."

BUCKET :: "bucket"
@(rodata)
KEYS := [4]string{"", "a-b", "a/b", "a0"}
@(rodata)
BODIES := [3]string{"", "1", "2"}

Fixture :: struct {
	dir: string,
	root: string,
	nested: cstring,
	files: [3]cstring,
	store: ^fs.Store,
	scope: fs.Scope,
}

key_id :: proc(key: string) -> int {
	for candidate, i in KEYS {
		if candidate == key do return i
	}
	return -1
}

start :: proc(f: ^Fixture) -> bool {
	defer if f.store == nil && f.dir != "" { os.remove_all(f.dir) }
	dir, err := os.make_directory_temp(".raven", "listing-replay-*", context.temp_allocator)
	if err != nil do return false
	f.dir = dir
	f.root = fmt.tprintf("%s/store", dir)
	nested := fmt.tprintf("%s/%s/a", f.root, BUCKET)
	if os.make_directory_all(nested) != nil do return false
	nested_c, ne := strings.clone_to_cstring(nested, context.temp_allocator)
	if ne != nil do return false
	f.nested = nested_c
	for i in 1..=len(f.files) {
		path, pe := strings.clone_to_cstring(fmt.tprintf("%s/%s/%s", f.root, BUCKET, KEYS[i]), context.temp_allocator)
		if pe != nil do return false
		f.files[i - 1] = path
	}
	base, be := fs.trusted_dir_open(".raven")
	if be != .None do return false
	defer fs.trusted_dir_close(&base)
	store, se := fs.store_open(base, strings.trim_prefix(f.root, ".raven/"), BUCKET)
	if se != .None do return false
	f.store = store
	f.scope = fs.store_default_scope(store)
	return true
}

put :: proc(f: ^Fixture, key, value: int) -> bool {
	res, err := fs.object_put_bytes(f.scope, KEYS[key], transmute([]u8)BODIES[value], "", context.temp_allocator)
	fs.put_result_destroy(&res, context.temp_allocator)
	return err == .None
}

set_mode :: proc(path: cstring, mode: u16) -> bool {
	return p.chmod(path, transmute(p.mode_t)mode) == .OK
}

mode_of :: proc(path: cstring) -> (mode: u16, exists, ok: bool) {
	st: p.stat_t
	if p.lstat(path, &st) != .OK do return 0, false, p.get_errno() == .ENOENT
	return transmute(u16)st.st_mode & 0o777, true, true
}

read_file :: proc(path: cstring) -> (value: int, denied, ok: bool) {
	mode, exists, stat_ok := mode_of(path)
	if !exists || !stat_ok do return 0, false, stat_ok
	denied = mode == 0
	if denied && !set_mode(path, 0o644) do return 0, false, false
	body, err := os.read_entire_file(string(path), context.temp_allocator)
	if denied && !set_mode(path, 0) do return 0, false, false
	if err != nil do return 0, false, false
	defer delete(body, context.temp_allocator)
	switch string(body) {
	case "1": return 1, denied, true
	case "2": return 2, denied, true
	}
	return 0, false, false
}

snapshot :: proc(f: ^Fixture) -> (w: World, ok: bool) {
	mode, exists, stat_ok := mode_of(f.nested)
	if !exists || !stat_ok do return {}, false
	w.blocked = mode == 0
	if w.blocked && !set_mode(f.nested, 0o755) do return {}, false
	all_read := true
	for path, i in f.files {
		value, denied, read_ok := read_file(path)
		w.contents[i], w.denied[i] = value, denied
		all_read &&= read_ok
	}
	if w.blocked && !set_mode(f.nested, 0) do return {}, false
	return w, all_read
}

seed :: proc(f: ^Fixture, w: World) -> bool {
	for value, i in w.contents {
		if value == 0 do continue
		if !put(f, i + 1, value) do return false
		if w.denied[i] && !set_mode(f.files[i], 0) do return false
	}
	return !w.blocked || set_mode(f.nested, 0)
}

permissions_bind :: proc(f: ^Fixture) -> bool {
	path, ce := strings.clone_to_cstring(fmt.tprintf("%s/probe", f.dir), context.temp_allocator)
	if ce != nil || os.write_entire_file(string(path), "probe") != nil do return false
	defer p.unlink(path)
	if !set_mode(path, 0) do return false
	fd := p.open(path, {})
	if fd != p.FD(-1) {
		p.close(fd)
		return false
	}
	return p.get_errno() == .EACCES
}

apply :: proc(f: ^Fixture, change: Change, mutation: Mutation) -> bool {
	switch change.what {
	case "none": return true
	case "block": return set_mode(f.nested, 0)
	case "unblock": return set_mode(f.nested, 0o755)
	}
	key := change.key
	switch change.what {
	case "put":
		value, _, ok := read_file(f.files[key - 1])
		if !ok || !put(f, key, 3 - max(value, 1)) do return false
		if mutation == .Contents && key == 3 {
			value, _, ok = read_file(f.files[0])
			return ok && put(f, 1, 3 - max(value, 1))
		}
		return true
	case "remove": return fs.object_delete(f.scope, KEYS[key]) == .None
	case "deny": return set_mode(f.files[key - 1], 0)
	case "allow": return set_mode(f.files[key - 1], 0o644)
	}
	return false
}

cleanup :: proc(f: ^Fixture) -> bool {
	// Restore search rights before removing the fixture.
	if !set_mode(f.nested, 0o755) do return false
	return os.remove_all(f.dir) == nil
}
