package s3

import "core:mem"

// Bounded pagination (design.md "Bounded pagination"). The walk owns copies
// of every cursor it has used so cycles are detected without trusting server
// counts. Nothing here allocates from XML-declared sizes.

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
// used + cost <= cap without overflow (proved in proofs/Verified.lean).
budget_ok :: proc "contextless" (cap, used, cost: u64) -> bool {
	return used <= cap && cost <= cap - used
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
		if e := walk_remember(w, tok); e != .None {
			walk_destroy(w)
			return e
		}
	}
	w.phase = .Ready
	return .None
}

walk_destroy :: proc(w: ^Walk) {
	for s in w.seen { if len(s) > 0 { delete(s, w.allocator) } }
	delete(w.seen)
	w^ = {}
}

@(private = "file")
walk_remember :: proc(w: ^Walk, tok: string) -> Error {
	if !budget_ok(w.limits.max_tokens, w.token_bytes, u64(len(tok))) { return .Page_Budget }
	c, e := clone_bytes(transmute([]u8)tok, w.allocator)
	if e != .None { return e }
	if _, err := append(&w.seen, c); err != nil {
		if len(c) > 0 { delete(c, w.allocator) }
		return .Allocation
	}
	w.token_bytes += u64(len(tok))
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
	remaining := w.limits.max_decoded - min(w.decoded, w.limits.max_decoded)
	return min(w.limits.per_response, remaining)
}

// walk_can_request checks that another request fits in the page budget.
walk_can_request :: proc "contextless" (w: ^Walk) -> bool {
	return w.phase == .Ready && w.pages < w.limits.max_pages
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
	if w.pages >= w.limits.max_pages { return {}, walk_fail(w, .Page_Budget) }
	if entries < 0 || !budget_ok(u64(w.limits.max_entries), u64(w.entries), u64(entries)) {
		return {}, walk_fail(w, .Page_Budget)
	}
	if !budget_ok(w.limits.max_decoded, w.decoded, decoded_bytes) { return {}, walk_fail(w, .Page_Budget) }
	w.pages += 1
	w.entries += entries
	w.decoded += decoded_bytes
	if !truncated {
		w.phase = .Done
		return Walk_Step{done = true}, .None
	}
	tok, has := token.?
	if !has || len(tok) == 0 { return {}, walk_fail(w, .Page_Missing_Token) }
	for s in w.seen { if s == tok { return {}, walk_fail(w, .Page_Cycle) } }
	if w.pages >= w.limits.max_pages { return {}, walk_fail(w, .Page_Budget) }
	if e := walk_remember(w, tok); e != .None { return {}, walk_fail(w, e) }
	return Walk_Step{token = w.seen[len(w.seen) - 1]}, .None
}

// walk_fail_request records a failed request. Accumulated output is released
// by the caller; the walk never reports a partial list as complete.
walk_fail_request :: proc(w: ^Walk, e: Error) -> Error {
	return walk_fail(w, e)
}
