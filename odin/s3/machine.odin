package s3

// The request machine: how one logical request is signed, sent, classified and repeated. Every
// exchange of the package goes through send_once. The policy (what is repeated, and after which
// wait) is the proved package ./retry. ./replay runs traces of specs/s3.qnt through this code.

import "core:mem"
import "core:time"
import "../../vendor/odin-http-client/odin/http"
import "../s3xml"
import "../sigv4"
import "effect"

// ---------------------------------------------------------------- request

// Request_Spec describes one logical request. The target, headers and body
// are borrowed for the call. Each attempt builds and signs a fresh head.
Request_Spec :: struct {
	op:         Operation,
	method:     http.Method,
	target:     Target,
	extra:      []sigv4.Header, // after Host, before signing
	source:     http.Source,
	digest:     string, // lowercase hex SHA-256 of the exact body, 64 bytes
	gate:       ^Gate,
	replayable: bool,
	// Called before every attempt (sink preparation). May be nil.
	on_attempt: proc(user: rawptr, attempt: int) -> Error,
	sink:       rawptr,
	max_response: u64, // zero: client cap
	// Reads the answer of an operation that a server may answer with 200 before it has done the
	// work. nil: a 2xx status is the success. It gets every whole 2xx answer, borrows it for the
	// call, and is not called for any other.
	read_body: proc(user: rawptr, r: ^http.Response) -> Body_Answer,
	body_user: rawptr,
	cancel: ^Cancel, // lifetime: the caller of the exchange owns it until it has returned. nil: that of the client
	limit: time.Duration, // zero: the limits of the client; else no single limit is longer
}

// Body_Answer is what a 2xx answer means. Only `Done` is a success; `err` is the error of the
// other two. An `Error` whose code is temporary is repeated, `Nothing` never.
@(private)
Body_Answer :: struct {
	said:   effect.Said,
	err:    Error,
	code:   [128]u8, // safe_token of the error document
	code_n: int,
	rid:    [128]u8, // safe_token, when the answer has no such header
	rid_n:  int,
}

// body_answer translates the outcome of a decoder, and releases it.
@(private)
body_answer :: proc(out: ^s3xml.Outcome, allocator: mem.Allocator) -> (a: Body_Answer) {
	switch out.kind {
	case .Success:
		a.said = .Done
	case .Service_Error:
		a.said = .Error
		code := out.error.code if safe_token(out.error.code) else ""
		a.err = code_error(code)
		a.code_n = copy(a.code[:], code)
		if rid, ok := out.error.request_id.?; ok && safe_token(rid) { a.rid_n = copy(a.rid[:], rid) }
		s3xml.destroy_outcome(out, allocator)
	case .Local_Failure:
		a.err = .Invalid_Response
		#partial switch out.failure {
		case .Limit, .Overflow:
			a.err = .Limit
		case .Allocation:
			a.err = .Allocation
		}
	}
	return a
}

// header_request_id is the validated request id of an answer, borrowed from it, or "".
@(private)
header_request_id :: proc(r: ^http.Response) -> string {
	rid, ok := header_first(as_pairs(r.head.fields), "x-amz-request-id")
	rid = trim_ows(rid)
	return rid if ok && safe_token(rid) else ""
}

EMPTY_SHA256_HEX :: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

@(private)
authorize :: proc(c: ^Client, op: Operation, fail: ^Failure) -> Error {
	if !(required_capabilities(op) <= c.caps) { return set_fail(c, fail, op, .Policy_Denied, 0, "", "", 0) }
	return .None
}

@(private)
set_fail :: proc(
	c: ^Client,
	fail: ^Failure,
	op: Operation,
	e: Error,
	status: int,
	code: string,
	rid: string,
	attempts: int,
	retries: int = 0,
) -> Error {
	if fail == nil { return e }
	failure_destroy(fail)
	fail.err = e
	fail.operation = op
	fail.status = status
	fail.attempts = attempts
	fail.retries = retries
	fail.allocator = c.allocator
	if len(code) > 0 { fail.code, _ = dup(code, c.allocator) }
	if len(rid) > 0 { fail.request_id, _ = dup(rid, c.allocator) }
	return e
}

// safe_token keeps only short printable tokens from server text.
@(private)
safe_token :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > 128 { return false }
	for ch in transmute([]u8)s {
		ok := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') ||
		      ch == '.' || ch == '_' || ch == '-' || ch == ':' || ch == '/' || ch == '=' || ch == '+'
		if !ok { return false }
	}
	return true
}

// error_details extracts the S3 code and request id from a complete non-HEAD
// error body, falling back to the Rust fallback code. The returned strings are
// owned by `c.allocator` when non-empty and not literal.
@(private)
Error_Details :: struct {
	code:       string, // owned unless literal
	code_owned: bool,
	rid:        string, // owned
}

@(private)
details_destroy :: proc(c: ^Client, d: ^Error_Details) {
	if d.code_owned { free_str(d.code, c.allocator) }
	free_str(d.rid, c.allocator)
	d^ = {}
}

@(private)
error_details :: proc(c: ^Client, op: Operation, method: http.Method, resp: ^http.Response) -> Error_Details {
	d: Error_Details
	status := resp.head.status
	d.code = fallback_code(op, status)
	h := as_pairs(resp.head.fields)
	if rid, ok := header_first(h, "x-amz-request-id"); ok && safe_token(trim_ows(rid)) {
		d.rid, _ = dup(trim_ows(rid), c.allocator)
	}
	if method == .HEAD || len(resp.body) == 0 { return d }
	out := s3xml.parse_error(u16(status), string(resp.body), c.allocator)
	#partial switch out.kind {
	case .Service_Error:
		if safe_token(out.error.code) {
			if cc, e := dup(out.error.code, c.allocator); e == .None {
				d.code = cc
				d.code_owned = true
			}
		}
		if len(d.rid) == 0 {
			if rid, ok := out.error.request_id.?; ok && safe_token(rid) { d.rid, _ = dup(rid, c.allocator) }
		}
		s3xml.destroy_outcome(&out, c.allocator)
	}
	return d
}

@(private)
classify_http :: proc(hf: http.Failure, gate: ^Gate) -> (Error, Attempt_Failure) {
	#partial switch hf.err {
	case .Tls_Validation:
		return .Tls_Validation, .Trust
	case .Policy_Denied:
		return .Plain_Http_Not_Allowed, .Trust
	case .Invalid_Input:
		return .Invalid_Input, .Local
	case .Limit:
		// Too much error text does not hide a temporary status.
		if retryable_status(hf.status) { return .Unavailable, .Status }
		return .Limit, .Local
	case .File_Io:
		return .File_Io, .Local
	case .Allocation:
		return .Allocation, .Local
	case .Cancelled:
		if gate != nil && (gate.part != nil || gate.stream != nil) {
			return gate.reason if gate.reason != .None else .Invalid_Response, .Local
		}
	case .Head_Rejected:
		r := Error.Invalid_Response
		if gate != nil && gate.reason != .None { r = gate.reason }
		return r, .Local
	case .Invalid_Framing, .Unsupported_Framing, .Length_Mismatch:
		return .Invalid_Response, .Local
	}
	return .Unavailable, .Transport
}

// build_fields assembles Host plus extras, signs when required and converts to
// HTTP fields. The returned fields and signed head are released by the caller.
@(private)
build_fields :: proc(
	c: ^Client,
	s: ^Request_Spec,
	now: i64,
) -> (
	fields: []http.Field,
	signed: sigv4.Signed_Head,
	err: Error,
) {
	hdrs, herr := make([dynamic]sigv4.Header, 0, len(s.extra) + 1, c.allocator)
	if herr != nil { return nil, {}, .Allocation }
	defer delete(hdrs)
	// Capacity is exact, so these appends cannot grow; the results are checked
	// anyway so a failure is never silent.
	if _, ae := append(&hdrs, sigv4.Header{"host", s.target.host}); ae != nil { return nil, {}, .Allocation }
	for h in s.extra {
		if _, ae := append(&hdrs, h); ae != nil { return nil, {}, .Allocation }
	}

	list: []sigv4.Header = hdrs[:]
	if c.auth == .Anonymous {
		// Anonymous requests skip the signer, so apply its header-injection
		// rule here instead of trusting the lower layer to catch it.
		for h in hdrs {
			if !sigv4.valid_field_value(h.value) { return nil, {}, .Invalid_Header }
		}
	}
	if c.auth == .Signed {
		req := sigv4.Request{method = http.method_name(s.method), uri = s.target.uri, headers = hdrs[:]}
		creds := sigv4.Credentials{c.access_key, c.secret, c.token}
		sh, serr := sigv4.sign_request(req, creds, c.region, sigv4.payload_exact_digest(s.digest), now, c.allocator)
		if serr != .None { return nil, {}, map_sigv4_error(serr) }
		signed = sh
		list = sh.headers
	}
	out, merr := make([]http.Field, len(list), c.allocator)
	if merr != nil {
		if signed.headers != nil { sigv4.signed_head_destroy(&signed) }
		return nil, {}, .Allocation
	}
	for h, i in list { out[i] = http.Field{h.name, h.value} }
	return out, signed, .None
}

// send_once makes every exchange of this package: one attempt with a fresh clock reading and
// signature. It checks the capabilities first, so a client that lost one in the middle of a call
// sends nothing more. `sent` is false when the attempt ended before the transport; `err` says
// why, and `hf` and `resp` are empty. Otherwise the caller examines `hf` and owns `resp`, which
// it releases with http.response_destroy. The signed head is released on every path. `now`
// receives the clock reading.
@(private)
send_once :: proc(c: ^Client, s: ^Request_Spec, now: ^i64) -> (resp: http.Response, hf: http.Failure, sent: bool, err: Error) {
	if !(required_capabilities(s.op) <= c.caps) { return {}, {}, false, .Policy_Denied }
	signal := request_signal(c, s)
	if cancel_requested(signal) { return {}, {err = .Cancelled, phase = .Dial}, true, .None }
	reading, clock_ok := now_unix(c)
	if !clock_ok { return {}, {}, false, .Clock }
	now^ = reading
	fields, signed, ferr := build_fields(c, s, reading)
	if ferr != .None { return {}, {}, false, ferr }
	defer {
		delete(fields, c.allocator)
		if signed.headers != nil { sigv4.signed_head_destroy(&signed) }
	}

	lim := http.default_limits()
	lim.max_upload = c.max_upload
	lim.max_response = s.max_response if s.max_response > 0 else c.max_resp
	lim.max_error = ERROR_BODY_CAP
	if c.connect_to > 0 { lim.connect = c.connect_to }
	if c.request_to > 0 { lim.request = c.request_to }
	lim.idle = c.idle_to if c.idle_to > 0 else lim.request
	if s.limit > 0 {
		lim.connect, lim.request, lim.idle = min(lim.connect, s.limit), min(lim.request, s.limit), min(lim.idle, s.limit)
	}
	lim.cancel = signal
	req := http.Request{
		method      = s.method,
		uri         = s.target.uri,
		headers     = fields,
		source      = s.source,
		allow_plain = c.allow_plain,
		limits      = lim,
		decide      = gate_decide,
		user        = s.gate,
	}
	s.gate.reason = .None
	resp, hf = do_transport(c, req)
	return resp, hf, true, .None
}

// Run_Info reports how a logical request went, for failure bookkeeping after
// run returns. `now` is the clock reading of the last attempt.
Run_Info :: struct {
	attempts: int,
	retries:  int,
	now:      i64,
	effect:   Write_Effect, // operations that write only
	before:   Write_Effect, // the effect of the attempts before the last one
}

// Prev remembers the retryable failure of the previous attempt so a failing
// retry-time cleanup still reports the original cause.
@(private)
Prev :: struct {
	err:    Error,
	status: int,
	code:   [128]u8,
	code_n: int,
	rid:    [128]u8,
	rid_n:  int,
}

@(private)
prev_set :: proc(p: ^Prev, e: Error, status: int, code, rid: string) {
	p^ = {}
	p.err = e
	p.status = status
	if len(code) <= len(p.code) { p.code_n = copy(p.code[:], transmute([]u8)code) }
	if len(rid) <= len(p.rid) { p.rid_n = copy(p.rid[:], transmute([]u8)rid) }
}

// run performs the request with retry. On success the caller owns the
// returned response (2xx only, never 304) and destroys it with
// http.response_destroy using c.allocator.
@(private)
run :: proc(c: ^Client, s: ^Request_Spec, fail: ^Failure, info: ^Run_Info) -> (resp: http.Response, err: Error) {
	budget := retry_budget_init(c.retries)
	attempts := 0
	prev: Prev
	signal := request_signal(c, s)
	info^ = {}
	// set_fail clears the struct, so the effect is added on every way out.
	defer if err != .None && fail != nil { fail.effect = info.effect }
	for {
		info.attempts = attempts
		info.retries = budget.used
		if cancel_requested(signal) {
			// A repeat reserved before the wait did not start.
			info.retries = max(0, attempts - 1)
			return {}, run_cancelled(c, s, fail, prev.status, attempts, info.retries)
		}
		if s.on_attempt != nil {
			if e := s.on_attempt(s.sink, attempts); e != .None {
				if e == .Cleanup_Failed && attempts > 0 && prev.err != .None {
					// Keep the original retryable cause and flag the cleanup.
					set_fail(c, fail, s.op, prev.err, prev.status, string(prev.code[:prev.code_n]), string(prev.rid[:prev.rid_n]), attempts, budget.used)
					if fail != nil { fail.cleanup_failed = true }
					return {}, prev.err
				}
				return {}, set_fail(c, fail, s.op, e, 0, "", "", attempts, budget.used)
			}
		}
		attempts += 1
		info.attempts = attempts
		r, hf, sent, se := send_once(c, s, &info.now)
		if !sent { return {}, set_fail(c, fail, s.op, se, 0, "", "", attempts, budget.used) }

		if hf.err != .None {
			add_reply(info, s.op, reply_of_failure(hf, s.read_body != nil))
			if was_cut(hf, signal) { return {}, run_cancelled(c, s, fail, hf.status, attempts, budget.used) }
			e, kind := classify_http(hf, s.gate)
			if wait, repeat := retry_next(&budget, kind, hf.status, "", s.replayable); repeat {
				prev_set(&prev, e, hf.status, "", "")
				client_sleep(c, wait, signal)
				continue
			}
			return {}, set_fail(c, fail, s.op, e, hf.status, "", "", attempts, budget.used)
		}

		status := r.head.status
		if is_success_status(status) && s.read_body == nil {
			add_reply(info, s.op, reply_of_status(status, ""))
			info.retries = budget.used
			return r, .None
		}
		if is_success_status(status) {
			a := s.read_body(s.body_user, &r)
			code := string(a.code[:a.code_n])
			add_reply(info, s.op, effect.judge_body(true, status_u32(status), true, retryable_code(code), a.said))
			if a.said == .Done {
				info.retries = budget.used
				return r, .None
			}
			// A reader that gives no reason still does not make a success.
			e := a.err if a.err != .None else Error.Invalid_Response
			rid := header_request_id(&r)
			if rid == "" { rid = string(a.rid[:a.rid_n]) }
			if a.said == .Error {
				if wait, repeat := retry_next(&budget, .Status, status, code, s.replayable); repeat {
					prev_set(&prev, e, status, code, rid)
					http.response_destroy(&r)
					client_sleep(c, wait, signal)
					continue
				}
			}
			set_fail(c, fail, s.op, e, status, code, rid, attempts, budget.used)
			http.response_destroy(&r)
			return {}, e
		}

		d := error_details(c, s.op, s.method, &r)
		add_reply(info, s.op, reply_of_status(status, d.code))
		e := map_status(s.op, status, d.code)
		if wait, repeat := retry_next(&budget, .Status, status, d.code, s.replayable); repeat {
			prev_set(&prev, e, status, d.code, d.rid)
			http.response_destroy(&r)
			details_destroy(c, &d)
			client_sleep(c, wait, signal)
			continue
		}
		set_fail(c, fail, s.op, e, status, d.code, d.rid, attempts, budget.used)
		http.response_destroy(&r)
		details_destroy(c, &d)
		return {}, e
	}
}

// Attempt_Info describes one exchange made by run_once. The multipart
// controller owns retry accounting, so this bridge never loops. `dispatched`
// is true once the transport entry was reached; before that no remote effect is
// possible (authorization, clock, signing and header failures).
@(private)
Attempt_Info :: struct {
	dispatched:   bool,
	kind:         Attempt_Failure,
	status:       int,
	code:         [128]u8, // validated S3 code or the status fallback
	code_n:       int,
	service_code: bool, // code was parsed from a service error document
	rid:          [128]u8,
	rid_n:        int,
	cut:          bool, // the signal ended the attempt
	reached:      bool, // with cut: a byte of the request may have reached the server
}

// run_once performs exactly one signed attempt with replay disabled. On a 2xx
// the caller owns the response and destroys it with http.response_destroy.
// Failure details stay value-only in `info`.
//
// Every attempt, including best-effort cleanup, rechecks the signed mode here
// and the capability in send_once before the clock, signer or transport are
// touched, so a client that lost write access mid-upload sends nothing more.
@(private)
run_once :: proc(c: ^Client, s: ^Request_Spec, info: ^Attempt_Info) -> (resp: http.Response, err: Error) {
	if c.auth != .Signed || len(c.access_key) == 0 || len(c.secret) == 0 {
		info^ = {kind = .Local}
		return {}, .Invalid_Credentials
	}
	return attempt_once(c, s, info)
}

@(private)
attempt_once :: proc(c: ^Client, s: ^Request_Spec, info: ^Attempt_Info) -> (http.Response, Error) {
	info^ = {}
	now: i64
	r, hf, sent, se := send_once(c, s, &now)
	info.dispatched = sent
	if !sent {
		info.kind = .Local
		return {}, se
	}
	if was_cut(hf, request_signal(c, s)) {
		info.kind, info.status = .Local, hf.status
		info.cut, info.reached = true, request_sent(hf)
		return {}, .Invalid_Input
	}
	if hf.err != .None {
		e, kind := classify_http(hf, s.gate)
		info.kind = kind
		info.status = hf.status
		return {}, e
	}
	status := r.head.status
	info.status = status
	if is_success_status(status) { return r, .None }

	d := error_details(c, s.op, s.method, &r)
	defer details_destroy(c, &d)
	e := map_status(s.op, status, d.code)
	info.kind = .Status
	info.service_code = d.code_owned
	if len(d.code) <= len(info.code) { info.code_n = copy(info.code[:], transmute([]u8)d.code) }
	if len(d.rid) <= len(info.rid) { info.rid_n = copy(info.rid[:], transmute([]u8)d.rid) }
	http.response_destroy(&r)
	return {}, e
}

// ---------------------------------------------------------------- hooks

@(private)
now_unix :: proc(c: ^Client) -> (i64, bool) {
	if c.hooks.clock != nil { return c.hooks.clock(c.hooks.user) }
	return time.to_unix_seconds(time.now()), true
}

@(private)
do_sleep :: proc(c: ^Client, ms: u64) {
	if c.hooks.sleep != nil {
		c.hooks.sleep(c.hooks.user, ms)
		return
	}
	time.sleep(time.Duration(ms) * time.Millisecond)
}

@(private)
do_transport :: proc(c: ^Client, req: http.Request) -> (http.Response, http.Failure) {
	if c.hooks.transport != nil { return c.hooks.transport(c.hooks.user, req, c.allocator) }
	return client_transport(c, req, c.allocator)
}

// client_transport sends one request as a client without a transport hook does, with the configured
// certificate bundle. A transport hook that adds its own thread or time limit calls this, not
// http.perform, which does not know the bundle. It only reads the client, so another thread may
// call it as long as the client outlives the call.
client_transport :: proc(c: ^Client, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	if c.trust != nil {
		return http.perform_with(req, {user = c.trust, dial = trust_dial}, allocator)
	}
	return http.perform(req, allocator)
}
