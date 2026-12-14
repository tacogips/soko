package http

// Opens one fresh connection to an authorized target. Injectable so tests can
// count dials. The returned Conn owns the descriptor until `close`.
Dialer :: struct {
	user: rawptr,
	dial: proc(user: rawptr, t: ^Target, l: Limits) -> (Conn, Error, Phase),
}

// Validates everything locally, dials once, runs one exchange, closes.
// Nothing is dialed unless validation and policy pass. No retry, no redirect.
perform_with :: proc(
	req: Request,
	dialer: Dialer,
	allocator := context.allocator,
) -> (
	resp: Response,
	fail: Failure,
) {
	// Dialers allocate their connection state from the caller's allocator.
	// (TLS worker threads always use a thread-safe allocator instead.)
	context.allocator = allocator
	r := req
	target, terr := parse_uri(r.uri, r.allow_plain)
	if terr != .None { return {}, Failure{err = terr, phase = .Validate} }
	limits, lerr := normalize_limits(r.limits)
	if lerr != .None { return {}, Failure{err = lerr, phase = .Validate} }
	r.limits = limits
	body_len := source_len(r.source)
	if body_len > limits.max_upload { return {}, Failure{err = .Limit, phase = .Validate} }
	switch s in r.source {
	case File_Region:
		if e := validate_region(s, true); e != .None { return {}, Failure{err = e, phase = .Validate} }
	case []u8:
	}
	head_bytes, herr := build_request_head(r.method, &target, r.headers, body_len, allocator)
	if herr != .None { return {}, Failure{err = herr, phase = .Validate} }
	defer delete(head_bytes, allocator)
	if dialer.dial == nil { return {}, Failure{err = .Connect, phase = .Dial} }

	// The connect budget (resolution, TCP and TLS) is nested inside the
	// request budget, which runs from the start of this call.
	dial_limits := limits
	dial_limits.connect = min(limits.connect, limits.request)
	conn, derr, dphase := dialer.dial(dialer.user, &target, dial_limits)
	if derr != .None { return {}, Failure{err = derr, phase = dphase} }
	defer if conn.close != nil { conn.close(conn.user) }
	return exchange(&conn, &r, head_bytes, allocator)
}

// Default entry point using core:net and OS-trust TLS for HTTPS.
perform :: proc(req: Request, allocator := context.allocator) -> (Response, Failure) {
	return perform_with(req, net_dialer(), allocator)
}
