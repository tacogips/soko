// Package paging holds the arithmetic of one listing page. It never sees a key: the caller
// compares `keys[search_mid(s)]` with the cursor and reports the answer with `search_step`.
package paging

// The keys before `lo` are at or before the cursor, the keys from `hi` on are after it.
Search :: struct {
	lo: u64,
	hi: u64,
}

Window :: struct {
	lo:        u64,
	hi:        u64,
	truncated: bool,
}

search_begin :: proc(count: u64) -> Search {
	return Search{lo = 0, hi = count}
}

search_mid :: proc(s: Search) -> u64 {
	return s.lo + (s.hi - s.lo) / 2
}

search_step :: proc(s: ^Search, after_cursor: bool) {
	mid := search_mid(s^)
	if after_cursor {
		s.hi = mid
	} else {
		s.lo = mid + 1
	}
}

window :: proc(lo: u64, count: u64, limit: u64) -> Window {
	if limit == 0 {
		return Window{lo = 0, hi = 0, truncated = false}
	}
	if count - lo > limit {
		return Window{lo = lo, hi = lo + limit, truncated = true}
	}
	return Window{lo = lo, hi = count, truncated = false}
}
