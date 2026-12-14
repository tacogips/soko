#+build darwin
package objectfs

// Prefix listing with continuation tokens. The walk descends only through checked directory
// descriptors (openat O_DIRECTORY|O_NOFOLLOW) and uses an independent directory stream per
// directory. Prefix and cursor are byte comparisons only, never paths.

import "base:runtime"
import "core:c"
import "core:strings"

@(private)
MAX_WALK_DEPTH :: 512

@(private)
Names_Ctx :: struct {
	names:     [dynamic]string,
	allocator: runtime.Allocator,
}

@(private)
collect_name :: proc(ctx: rawptr, name: string) -> bool {
	nc := cast(^Names_Ctx)ctx
	if name == "." || name == ".." {
		return false
	}
	append(&nc.names, strings.clone(name, nc.allocator))
	return false
}

@(private)
Walk :: struct {
	prefix:    string,
	keys:      [dynamic]string,
	allocator: runtime.Allocator,
}

// Handles one directory entry. `key` is owned by the caller unless `moved` is returned true,
// in which case it now belongs to `w.keys`.
@(private)
walk_entry :: proc(w: ^Walk, dir: c.int, name: string, key: string, depth: int) -> (moved: bool, err: Error) {
	if len(key) > MAX_KEY_BYTES {
		return false, .None
	}
	st, serr := lstat_at(dir, name)
	if serr != .None {
		return false, .None // vanished or unreadable leaf: not an eligible entry
	}
	if is_reg(st) {
		if strings.has_prefix(key, w.prefix) {
			append(&w.keys, key)
			return true, .None
		}
		return false, .None
	}
	if !is_dir(st) {
		return false, .None // links and special files are skipped
	}
	dirp := strings.concatenate([]string{key, "/"}, w.allocator)
	defer delete(dirp, w.allocator)
	if len(w.prefix) > 0 && !strings.has_prefix(dirp, w.prefix) && !strings.has_prefix(w.prefix, dirp) {
		return false, .None // this subtree cannot contain a match
	}
	child, cerr := open_dir_at(dir, name)
	if cerr == .None {
		defer sys_close(child)
		return false, walk_keys(w, child, key, depth + 1)
	}
	if cerr == .Access_Denied {
		// A symlink swapped in after the check is skipped; a real directory that cannot be
		// opened is a failure that must be reported.
		again, aerr := lstat_at(dir, name)
		if aerr == .None && is_dir(again) {
			return false, .Access_Denied
		}
		return false, .None
	}
	if cerr == .Not_Found || cerr == .Not_Directory {
		return false, .None
	}
	return false, cerr
}

// Appends every eligible key below `dir` (whose key prefix is `rel`) to `w.keys`.
@(private)
walk_keys :: proc(w: ^Walk, dir: c.int, rel: string, depth: int) -> Error {
	if depth > MAX_WALK_DEPTH {
		return .None
	}
	nc := Names_Ctx {
		names     = make([dynamic]string, w.allocator),
		allocator = w.allocator,
	}
	defer {
		for n in nc.names {
			delete(n, w.allocator)
		}
		delete(nc.names)
	}
	if e := each_entry(dir, &nc, collect_name); e != .None {
		return e
	}
	for name in nc.names {
		if !valid_component(name) {
			continue // staging names, invalid managed names, non-UTF-8, dots
		}
		key: string
		if len(rel) == 0 {
			key = strings.clone(name, w.allocator)
		} else {
			key = strings.concatenate([]string{rel, "/", name}, w.allocator)
		}
		moved, werr := walk_entry(w, dir, name, key, depth)
		if !moved {
			delete(key, w.allocator)
		}
		if werr != .None {
			return werr
		}
	}
	return .None
}

// One page of keys matching `req.prefix`, in unsigned byte order, strictly after the cursor.
// A missing bucket lists empty. Concurrent changes have no snapshot guarantee: entries that
// vanish between the walk and the metadata read are omitted.
object_list :: proc(sc: Scope, req: List_Request, allocator := context.allocator) -> (page: List_Page, err: Error) {
	s := sc.store
	limit := effective_limit(req.max_keys)
	if limit == 0 {
		return {}, .None
	}
	bfd, e := walk_dirs(s.root_fd, []string{sc.bucket}, false)
	if e == .Not_Found {
		return {}, .None
	}
	if e != .None {
		return {}, e
	}
	defer sys_close(bfd)

	w := Walk {
		prefix    = req.prefix,
		keys      = make([dynamic]string, allocator),
		allocator = allocator,
	}
	defer {
		for k in w.keys {
			delete(k, allocator)
		}
		delete(w.keys)
	}
	if werr := walk_keys(&w, bfd, "", 0); werr != .None {
		return {}, werr
	}
	sort_unique_keys(&w.keys)

	cursor := pick_cursor(req.continuation_token, req.start_after)
	lo, hi, truncated := page_bounds(w.keys[:], cursor, limit)

	entries := make([dynamic]List_Entry, 0, hi - lo, allocator)
	defer if err != .None {
		for &en in entries {
			delete(en.key, allocator)
			object_meta_destroy(&en.meta, allocator)
		}
		delete(entries)
	}
	for i in lo ..< hi {
		key := w.keys[i]
		meta, found, herr := object_head(sc, key, allocator)
		if herr != .None && herr != .Access_Denied && herr != .Not_Found {
			return {}, herr
		}
		if herr != .None || !found {
			continue
		}
		append(&entries, List_Entry{key = strings.clone(key, allocator), meta = meta})
	}
	page.entries = entries[:]
	page.truncated = truncated
	if truncated {
		page.next_token = strings.clone(w.keys[hi - 1], allocator)
	}
	return page, .None
}

// Drains every page of `prefix` into object IDs (Bukko's `list_prefix`). Free with
// object_ids_destroy.
object_list_ids :: proc(sc: Scope, prefix: string, allocator := context.allocator) -> (ids: []Object_Id, err: Error) {
	out := make([dynamic]Object_Id, allocator)
	token := ""
	for {
		req := List_Request {
			prefix             = prefix,
			continuation_token = token,
			max_keys           = MAX_LIST_PAGE,
		}
		page, perr := object_list(sc, req, allocator)
		if perr != .None {
			for id in out {
				delete(id.bucket, allocator)
				delete(id.key, allocator)
			}
			delete(out)
			if len(token) > 0 {
				delete(token, allocator)
			}
			return nil, perr
		}
		for en in page.entries {
			append(&out, Object_Id{bucket = strings.clone(sc.bucket, allocator), key = strings.clone(en.key, allocator)})
		}
		more := page.truncated
		next := strings.clone(page.next_token, allocator)
		list_page_destroy(&page, allocator)
		if len(token) > 0 {
			delete(token, allocator)
		}
		token = next
		if !more || len(next) == 0 {
			break
		}
	}
	if len(token) > 0 {
		delete(token, allocator)
	}
	return out[:], .None
}
