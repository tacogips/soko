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
	failed:    bool, // an allocation failed; the walk reports Out_Of_Memory
}

@(private)
collect_name :: proc(ctx: rawptr, name: string) -> bool {
	nc := cast(^Names_Ctx)ctx
	if name == "." || name == ".." {
		return false
	}
	copy_name, cerr := strings.clone(name, nc.allocator)
	if cerr != .None {
		nc.failed = true
		return true // stop the enumeration
	}
	if _, aerr := append(&nc.names, copy_name); aerr != .None {
		delete(copy_name, nc.allocator)
		nc.failed = true
		return true
	}
	return false
}

@(private)
Walk :: struct {
	store:     ^Store,
	prefix:    string,
	keys:      [dynamic]string,
	allocator: runtime.Allocator,
}

@(private)
list_hook :: proc(s: ^Store, step: List_Step, key: string) {
	if s.fault.on_list != nil {
		s.fault.on_list(s.fault.user, step, key)
	}
}

// Handles one directory entry. `key` is owned by the caller unless `moved` is returned true,
// in which case it now belongs to `w.keys`.
@(private)
walk_entry :: proc(w: ^Walk, dir: c.int, name: string, key: string, depth: int) -> (moved: bool, err: Error) {
	if len(key) > MAX_KEY_BYTES {
		return false, .None
	}
	list_hook(w.store, .Name, key)
	if fault_fires(w.store, .Stat) {
		return false, .Io
	}
	st, serr := lstat_at(dir, name)
	if serr == .Not_Found {
		return false, .None // vanished
	}
	if serr != .None {
		return false, serr
	}
	if is_reg(st) {
		if strings.has_prefix(key, w.prefix) {
			if _, aerr := append(&w.keys, key); aerr != .None {
				return false, .Out_Of_Memory // `key` stays with the caller
			}
			return true, .None
		}
		return false, .None
	}
	if !is_dir(st) {
		return false, .None // links and special files are skipped
	}
	dirp, perr := strings.concatenate([]string{key, "/"}, w.allocator)
	if perr != .None {
		return false, .Out_Of_Memory
	}
	defer delete(dirp, w.allocator)
	if len(w.prefix) > 0 && !strings.has_prefix(dirp, w.prefix) && !strings.has_prefix(w.prefix, dirp) {
		return false, .None // this subtree cannot contain a match
	}
	list_hook(w.store, .Directory, key)
	child, cerr := open_dir_at(dir, name)
	if cerr == .None {
		defer sys_close(child)
		return false, walk_keys(w, child, key, depth + 1)
	}
	if cerr == .Access_Denied {
		// A symlink swapped in after the check is skipped; a real directory that cannot be
		// opened is a failure that must be reported.
		again, aerr := lstat_at(dir, name)
		if aerr == .Not_Found {
			return false, .None
		}
		if aerr != .None {
			return false, aerr
		}
		if is_dir(again) {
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
	names, nerr := make([dynamic]string, w.allocator)
	if nerr != .None {
		return .Out_Of_Memory
	}
	nc := Names_Ctx {
		names     = names,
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
	if nc.failed {
		return .Out_Of_Memory
	}
	for name in nc.names {
		if !valid_component(name) {
			continue // staging names, invalid managed names, non-UTF-8, dots
		}
		key: string
		kerr: runtime.Allocator_Error
		if len(rel) == 0 {
			key, kerr = strings.clone(name, w.allocator)
		} else {
			key, kerr = strings.concatenate([]string{rel, "/", name}, w.allocator)
		}
		if kerr != .None {
			return .Out_Of_Memory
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
// vanish between the walk and the metadata read are skipped. A denied metadata read is counted
// in page.omitted, or fails the whole page when req.strict is set.
object_list :: proc(sc: Scope, req: List_Request, allocator := context.allocator) -> (page: List_Page, err: Error) {
	s := sc.store
	limit := effective_limit(req.max_keys)
	// The bucket directory is validated first, so a denied, linked or non-directory bucket is
	// an error even for max_keys = 0 (Rust `validate_root_dir` precedes pagination).
	bfd, e := walk_dirs(s.root_fd, []string{sc.bucket}, false, true)
	if e == .Not_Found {
		return {}, .None
	}
	if e != .None {
		return {}, e
	}
	defer sys_close(bfd)
	if limit == 0 {
		return {}, .None
	}

	keys, kerr := make([dynamic]string, allocator)
	if kerr != .None {
		return {}, .Out_Of_Memory
	}
	w := Walk {
		store     = s,
		prefix    = req.prefix,
		keys      = keys,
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
	sort_unique_keys(&w.keys, true, allocator)

	cursor := pick_cursor(req.continuation_token, req.start_after)
	lo, hi, truncated := page_bounds(w.keys[:], cursor, limit)
	list_hook(s, .Page, "")

	entries, merr := make([dynamic]List_Entry, 0, hi - lo, allocator)
	if merr != .None {
		return {}, .Out_Of_Memory
	}
	published := false
	defer if !published {
		for &en in entries {
			delete(en.key, allocator)
			object_meta_destroy(&en.meta, allocator)
		}
		delete(entries)
	}
	omitted := 0
	for i in lo ..< hi {
		key := w.keys[i]
		meta, found, herr := object_head(sc, key, allocator)
		if herr == .Access_Denied && !req.strict {
			omitted += 1
			continue
		}
		if herr == .Not_Found {
			continue
		}
		if herr != .None {
			return {}, herr
		}
		if !found {
			continue
		}
		key_copy, kerr := clone_checked(key, allocator)
		if kerr != .None {
			object_meta_destroy(&meta, allocator)
			return {}, kerr
		}
		if _, aerr := append(&entries, List_Entry{key = key_copy, meta = meta}); aerr != .None {
			delete(key_copy, allocator)
			object_meta_destroy(&meta, allocator)
			return {}, .Out_Of_Memory
		}
	}
	token: string
	if truncated {
		terr: Error
		token, terr = clone_checked(w.keys[hi - 1], allocator)
		if terr != .None {
			return {}, terr
		}
	}
	// A vanished or inaccessible object can leave spare capacity even
	// though the array was preallocated to the original page length.
	exact, compact_err := take_exact(entries)
	if compact_err != .None {
		delete(token, allocator)
		return {}, compact_err
	}
	published = true
	return List_Page{entries = exact, truncated = truncated, next_token = token, omitted = omitted}, .None
}

// Drains every page of `prefix` into object IDs (Bukko's `list_prefix`). Free with
// object_ids_destroy. `strict` fails the call instead of leaving out an object whose metadata
// read is denied. `omitted` receives the number of such objects on success and 0 on failure.
object_list_ids :: proc(
	sc: Scope,
	prefix: string,
	allocator := context.allocator,
	strict := false,
	omitted: ^int = nil,
) -> (
	ids: []Object_Id,
	err: Error,
) {
	if omitted != nil {
		omitted^ = 0
	}
	out, oerr := make([dynamic]Object_Id, allocator)
	if oerr != .None {
		return nil, .Out_Of_Memory
	}
	total_omitted := 0
	token := ""
	fail :: proc(acc: ^[dynamic]Object_Id, tok: string, al: runtime.Allocator, cause: Error) -> ([]Object_Id, Error) {
		for id in acc {
			delete(id.bucket, al)
			delete(id.key, al)
		}
		delete(acc^)
		if len(tok) > 0 {
			delete(tok, al)
		}
		return nil, cause
	}
	for {
		req := List_Request {
			prefix             = prefix,
			continuation_token = token,
			max_keys           = MAX_LIST_PAGE,
			strict             = strict,
		}
		page, perr := object_list(sc, req, allocator)
		if perr != .None {
			return fail(&out, token, allocator, perr)
		}
		for en in page.entries {
			b, berr := clone_checked(sc.bucket, allocator)
			k, kerr := clone_checked(en.key, allocator)
			if berr != .None || kerr != .None {
				delete(b, allocator)
				delete(k, allocator)
				list_page_destroy(&page, allocator)
				return fail(&out, token, allocator, .Out_Of_Memory)
			}
			if _, aerr := append(&out, Object_Id{bucket = b, key = k}); aerr != .None {
				delete(b, allocator)
				delete(k, allocator)
				list_page_destroy(&page, allocator)
				return fail(&out, token, allocator, .Out_Of_Memory)
			}
		}
		total_omitted += page.omitted // at most one per listed name, so it cannot overflow
		more := page.truncated
		next, nerr := clone_checked(page.next_token, allocator)
		list_page_destroy(&page, allocator)
		if nerr != .None {
			return fail(&out, token, allocator, nerr)
		}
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
	exact, compact_err := take_exact(out)
	if compact_err != .None {
		return fail(&out, "", allocator, compact_err)
	}
	if omitted != nil {
		omitted^ = total_omitted
	}
	return exact, .None
}

// Transfer the elements to an exactly sized allocation. A slice loses the
// capacity required by sized frees. On failure the caller still owns src.
@(private)
take_exact :: proc(src: [dynamic]$T) -> ([]T, Error) {
	if len(src) == 0 {
		delete(src)
		return nil, .None
	}
	if len(src) == cap(src) {
		return src[:], .None
	}
	dst, err := make([]T, len(src), src.allocator)
	if err != nil {
		return nil, .Out_Of_Memory
	}
	copy(dst, src[:])
	delete(src)
	return dst, .None
}
