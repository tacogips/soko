package s3

import "core:mem"
import "pages"

// Bounded pagination (design.md "Bounded pagination"). The walk owns copies
// of every cursor it has used so cycles are detected without trusting server
// counts. Nothing here allocates from XML-declared sizes. The counters and the
// decision are the proved package ./pages; this file keeps the tokens.

Walk_Limits :: struct {
	max_pages:   int,
	max_entries: int,
	max_decoded: u64, // cumulative decoded bytes over all pages
	max_tokens:  u64, // retained cursor bytes including the initial cursor
	per_response: u64, // finite per-response byte cap
}

Walk_Phase :: enum {
	Ready, // a request may be sent
	Done, // list complete
	Failed,
}

Walk :: struct {
	limits:      Walk_Limits,
	phase:       Walk_Phase,
	err:         Error,
	pages:       int,
	entries:     int,
	decoded:     u64,
	token_bytes: u64,
	seen:        [dynamic]string, // owned cursors, in use order
	allocator:   mem.Allocator,
}

// budget_ok is `cost <= cap - used` under used <= cap, equivalent to
// used + cost <= cap without overflow (proved in pages/proofs/Totals.lean).
budget_ok :: proc "contextless" (cap, used, cost: u64) -> bool {
	context = {}
	return pages.fits(cap, used, cost)
}

// walk_state gives the limits and counters to ./pages. No int here is negative:
// walk_init refuses such limits, and the counters start at zero and only grow.
@(private = "file")
walk_state :: proc "contextless" (w: ^Walk) -> (l: pages.Limits, c: pages.Counts) {
	l = {
		pages    = count_u64(w.limits.max_pages),
		entries  = count_u64(w.limits.max_entries),
		bytes    = w.limits.max_decoded,
		tokens   = w.limits.max_tokens,
		response = w.limits.per_response,
	}
	c = {pages = count_u64(w.pages), entries = count_u64(w.entries), bytes = w.decoded, tokens = w.token_bytes}
	return
}

default_walk_limits :: proc "contextless" (c: Config) -> Walk_Limits {
	l := Walk_Limits{
		max_pages    = c.max_pages > 0 ? c.max_pages : DEFAULT_MAX_PAGES,
		max_entries  = c.max_entries > 0 ? c.max_entries : DEFAULT_MAX_ENTRIES,
		max_decoded  = c.max_decoded_bytes > 0 ? c.max_decoded_bytes : DEFAULT_MAX_DECODED,
		max_tokens   = c.max_token_bytes > 0 ? c.max_token_bytes : DEFAULT_MAX_TOKENS,
		per_response = c.max_response_bytes > 0 ? c.max_response_bytes : u64(16 << 20),
	}
	return l
}

// walk_init starts a walk. An initial cursor, when present, is copied, counts
// against the token budget and participates in cycle detection.
walk_init :: proc(w: ^Walk, limits: Walk_Limits, initial: Maybe(string), allocator: mem.Allocator) -> Error {
	w^ = {}
	if limits.max_pages <= 0 || limits.max_entries < 0 { return .Invalid_Input }
	w.limits = limits
	w.allocator = allocator
	seen, merr := make([dynamic]string, 0, 4, allocator)
	if merr != nil { w^ = {}; return .Allocation }
	w.seen = seen
	if tok, ok := initial.?; ok {
		e := Error.Page_Budget
		if budget_ok(limits.max_tokens, 0, u64(len(tok))) { e = walk_remember(w, tok) }
		if e != .None {
			walk_destroy(w)
			return e
		}
		w.token_bytes = u64(len(tok))
	}
	w.phase = .Ready
	return .None
}

walk_destroy :: proc(w: ^Walk) {
	for s in w.seen { if len(s) > 0 { delete(s, w.allocator) } }
	delete(w.seen)
	w^ = {}
}

// walk_remember keeps a copy of the token. The caller charges its length.
@(private = "file")
walk_remember :: proc(w: ^Walk, tok: string) -> Error {
	c, e := clone_bytes(transmute([]u8)tok, w.allocator)
	if e != .None { return e }
	if _, err := append(&w.seen, c); err != nil {
		if len(c) > 0 { delete(c, w.allocator) }
		return .Allocation
	}
	return .None
}

@(private = "file")
walk_fail :: proc(w: ^Walk, e: Error) -> Error {
	w.phase = .Failed
	w.err = e
	return e
}

// walk_response_cap is min(per-response cap, remaining decoded budget): the
// byte cap HTTP must enforce for the next successful page.
walk_response_cap :: proc "contextless" (w: ^Walk) -> u64 {
	context = {}
	return pages.room(walk_state(w))
}

// walk_can_request checks that another request fits in the page budget.
walk_can_request :: proc "contextless" (w: ^Walk) -> bool {
	context = {}
	return w.phase == .Ready && pages.may_ask(walk_state(w))
}

// Walk_Step is the decision after accepting one page.
Walk_Step :: struct {
	done:  bool,
	token: string, // next cursor, borrowed from the walk, valid until destroy
}

// walk_accept charges an accepted page (including empty ones) and decides the
// next step. `entries` counts Contents plus CommonPrefixes before filtering.
// Stop on false IsTruncated even with a stray token. On true require a
// nonempty unseen token and a page left in the budget.
walk_accept :: proc(
	w: ^Walk,
	entries: int,
	decoded_bytes: u64,
	truncated: bool,
	token: Maybe(string),
) -> (step: Walk_Step, err: Error) {
	if w.phase != .Ready { return {}, .Invalid_Input }
	if entries < 0 { return {}, walk_fail(w, .Page_Budget) }
	next := token.? or_else ""
	repeated := false
	if truncated && len(next) > 0 {
		for s in w.seen { if s == next { repeated = true; break } }
	}
	limits, counts := walk_state(w)
	verdict := pages.accept(&counts, limits, {
		entries = u64(entries), bytes = decoded_bytes, truncated = truncated, token = u64(len(next)), repeated = repeated,
	})
	// Safe casts: accept keeps both counters within limits that were an int.
	w.pages, w.entries, w.decoded = int(counts.pages), int(counts.entries), counts.bytes
	switch verdict {
	case .Done:
		w.phase = .Done
		return Walk_Step{done = true}, .None
	case .Budget:
		return {}, walk_fail(w, .Page_Budget)
	case .Missing_Token:
		return {}, walk_fail(w, .Page_Missing_Token)
	case .Cycle:
		return {}, walk_fail(w, .Page_Cycle)
	case .Next:
	}
	// The token is paid for only when the walk holds its copy.
	if e := walk_remember(w, next); e != .None { return {}, walk_fail(w, e) }
	w.token_bytes = counts.tokens
	return Walk_Step{token = w.seen[len(w.seen) - 1]}, .None
}

// walk_fail_request records a failed request. Accumulated output is released
// by the caller; the walk never reports a partial list as complete.
walk_fail_request :: proc(w: ^Walk, e: Error) -> Error {
	return walk_fail(w, e)
}
