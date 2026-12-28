package s3

import "core:mem"
import "core:slice"
import "core:strings"
import "core:time"
import "../../vendor/odin-http-client/odin/http"
import "../s3xml"
import "../sigv4"

// Synchronous signed S3 client for Bukko. One public call equals at most
// (retries + 1) exchanges per page. Composition only: signing is ../sigv4,
// the exchange is ../http and XML decoding is ../s3xml.

Clock :: proc(user: rawptr) -> (unix_seconds: i64, ok: bool)
Sleep :: proc(user: rawptr, ms: u64)
Transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure)

// Hooks inject time, sleeping and the exchange. Nil members select the real
// clock, time.sleep and http.perform.
Hooks :: struct {
	user:      rawptr,
	clock:     Clock,
	sleep:     Sleep,
	transport: Transport,
}

Client :: struct {
	allocator:   mem.Allocator,
	endpoint:    string, // owned copy
	parts:       Endpoint_Parts, // aliases endpoint
	region:      string,
	addressing:  Addressing,
	auth:        Auth_Mode,
	access_key:  string,
	secret:      string,
	token:       Maybe(string),
	caps:        Capabilities,
	allow_plain: bool,
	retries:     int,
	scratch_dir: string,
	max_upload:  u64,
	max_resp:    u64,
	walk_limits: Walk_Limits,
	connect_to:  time.Duration,
	request_to:  time.Duration,
	idle_to:     time.Duration,
	hooks:       Hooks,
	stage_fault: ^Stage_Fault, // borrowed test hook for file downloads
	snapshot_fault: ^Snapshot_Fault, // borrowed test hook for file uploads, used on the calling thread
	trust:       ^Trust, // lifetime: owned by this Client until client_destroy
}

// default_config enables every capability explicitly and the default retry
// budget. Callers narrow `capabilities`; an explicit empty set denies all.
default_config :: proc() -> Config {
	return Config{retries = DEFAULT_RETRIES, capabilities = ALL_CAPABILITIES}
}

@(private = "file")
dup :: proc(s: string, allocator: mem.Allocator) -> (string, Error) {
	return clone_bytes(transmute([]u8)s, allocator)
}

@(private = "file")
free_str :: proc(s: string, allocator: mem.Allocator) {
	if len(s) > 0 { delete(s, allocator) }
}

map_sigv4_error :: proc "contextless" (e: sigv4.Error) -> Error {
	#partial switch e {
	case .None:
		return .None
	case .Allocation:
		return .Allocation
	case .Overflow:
		return .Limit
	case .Invalid_Time:
		return .Clock
	case .Invalid_Method, .Invalid_Header_Name, .Invalid_Header_Value:
		return .Invalid_Header
	case .Invalid_Access_Key, .Invalid_Token:
		return .Invalid_Credentials
	case .Invalid_Region:
		return .Invalid_Region
	}
	return .Invalid_Input
}

// client_init validates and copies configuration. Nothing is sent. Signed
// mode requires complete credentials; anonymous mode must be explicit and
// rejects supplied credentials rather than silently dropping them.
client_init :: proc(c: ^Client, cfg: Config, hooks: Hooks = {}, allocator := context.allocator) -> Error {
	c^ = {}
	if cfg.connect_timeout < 0 || cfg.request_timeout < 0 || cfg.idle_timeout < 0 { return .Invalid_Input }
	if cfg.max_pages < 0 || cfg.max_entries < 0 { return .Invalid_Input }
	parts, perr := parse_endpoint(cfg.endpoint)
	if perr != .None { return perr }
	if e := check_trust(parts, cfg.allow_plain_http); e != .None { return e }
	if !valid_region(cfg.region) { return .Invalid_Region }
	if cfg.addressing == .Virtual_Host && parts.kind != .Dns { return .Invalid_Endpoint }

	cred := cfg.credentials
	tok, has_tok := cred.session_token.?
	switch cfg.auth {
	case .Signed:
		if len(cred.access_key_id) == 0 || len(cred.secret_access_key) == 0 { return .Invalid_Credentials }
		if has_tok && len(tok) == 0 { return .Invalid_Credentials }
		// Dry-run the real signer so incomplete or unsafe signing inputs fail
		// before any I/O, using a fixed instant and no network.
		probe_hdr := [1]sigv4.Header{{"host", "probe.invalid"}}
		probe := sigv4.Request{method = "GET", uri = "https://probe.invalid/", headers = probe_hdr[:]}
		creds := sigv4.Credentials{cred.access_key_id, cred.secret_access_key, cred.session_token}
		sh, serr := sigv4.sign_request(probe, creds, cfg.region, sigv4.payload_unsigned(), 0, allocator)
		if serr != .None { return map_sigv4_error(serr) }
		sigv4.signed_head_destroy(&sh)
	case .Anonymous:
		if len(cred.access_key_id) > 0 || len(cred.secret_access_key) > 0 || has_tok { return .Invalid_Credentials }
	}

	c.allocator = allocator
	e: Error
	if c.endpoint, e = dup(cfg.endpoint, allocator); e != .None { return e }
	// Re-parse so the aliases point into the owned copy.
	c.parts, _ = parse_endpoint(c.endpoint)
	if c.region, e = dup(cfg.region, allocator); e != .None { client_destroy(c); return e }
	c.addressing = cfg.addressing
	c.auth = cfg.auth
	if cfg.auth == .Signed {
		if c.access_key, e = dup(cred.access_key_id, allocator); e != .None { client_destroy(c); return e }
		if c.secret, e = dup(cred.secret_access_key, allocator); e != .None { client_destroy(c); return e }
		if has_tok {
			t, te := dup(tok, allocator)
			if te != .None { client_destroy(c); return te }
			c.token = t
		}
	}
	// Only an absent (nil) set selects everything; an explicit empty set stays
	// deny-all.
	caps, caps_set := cfg.capabilities.?
	c.caps = caps if caps_set else ALL_CAPABILITIES
	c.connect_to = cfg.connect_timeout
	c.request_to = cfg.request_timeout
	c.idle_to = cfg.idle_timeout
	c.allow_plain = cfg.allow_plain_http
	c.retries = cfg.retries < 0 ? DEFAULT_RETRIES : cfg.retries
	if c.scratch_dir, e = dup(cfg.scratch_dir, allocator); e != .None { client_destroy(c); return e }
	c.max_upload = cfg.max_upload_bytes > 0 ? cfg.max_upload_bytes : http.DEFAULT_MEMORY_CAP
	c.max_resp = cfg.max_response_bytes > 0 ? cfg.max_response_bytes : http.DEFAULT_MEMORY_CAP
	c.walk_limits = default_walk_limits(cfg)
	c.walk_limits.per_response = c.max_resp
	c.hooks = hooks
	if c.trust, e = trust_create(cfg.ca_cert_pem, cfg.ca_cert_path, allocator); e != .None {
		client_destroy(c)
		return e
	}
	return .None
}

// client_destroy releases retained fields once, wiping the secret.
client_destroy :: proc(c: ^Client) {
	a := c.allocator
	free_str(c.endpoint, a)
	free_str(c.region, a)
	free_str(c.access_key, a)
	if len(c.secret) > 0 {
		mem.zero_explicit(raw_data(c.secret), len(c.secret))
		delete(c.secret, a)
	}
	if t, ok := c.token.?; ok && len(t) > 0 {
		mem.zero_explicit(raw_data(t), len(t))
		delete(t, a)
	}
	free_str(c.scratch_dir, a)
	trust_destroy(c.trust)
	c^ = {}
}

// ---------------------------------------------------------------- hooks

@(private = "file")
now_unix :: proc(c: ^Client) -> (i64, bool) {
	if c.hooks.clock != nil { return c.hooks.clock(c.hooks.user) }
	return time.to_unix_seconds(time.now()), true
}

@(private = "file")
do_sleep :: proc(c: ^Client, ms: u64) {
	if c.hooks.sleep != nil {
		c.hooks.sleep(c.hooks.user, ms)
		return
	}
	time.sleep(time.Duration(ms) * time.Millisecond)
}

@(private = "file")
do_transport :: proc(c: ^Client, req: http.Request) -> (http.Response, http.Failure) {
	if c.hooks.transport != nil { return c.hooks.transport(c.hooks.user, req, c.allocator) }
	if c.trust != nil {
		return http.perform_with(req, {user = c.trust, dial = trust_dial}, c.allocator)
	}
	return http.perform(req, c.allocator)
}

// ---------------------------------------------------------------- gate

// Gate decides on the borrowed final head before any sink write. It records
// why it rejected so the caller reports the right typed cause.
Gate :: struct {
	op:         Operation,
	max_memory: u64, // success cap for memory sinks
	// Range checks (GET only).
	want_range:   bool,
	spec:         Range_Spec,
	pin_total:    Maybe(u64),
	pin_etag:     Maybe(string), // strong opaque tag
	expect_len:   Maybe(u64), // exact decoded length when known
	file:         bool,
	region:       http.File_Region,
	part:         ^Part_Sink, // lifetime: borrowed from the worker for one attempt
	// Outputs.
	reason:       Error,
}

// as_pairs reinterprets without copying; the layouts must match exactly.
#assert(size_of(Header_Pair) == size_of(http.Field))
#assert(align_of(Header_Pair) == align_of(http.Field))
#assert(offset_of(Header_Pair, name) == offset_of(http.Field, name))
#assert(offset_of(Header_Pair, value) == offset_of(http.Field, value))

@(private)
as_pairs :: proc(f: []http.Field) -> []Header_Pair {
	return slice.reinterpret([]Header_Pair, f)
}

gate_decide :: proc(user: rawptr, head: ^http.Head) -> http.Decision {
	g := (^Gate)(user)
	status := head.status
	if !is_success_status(status) {
		return http.Decision{action = .Memory, limit = ERROR_BODY_CAP}
	}
	if g.op != .Get_Object {
		return http.Decision{action = .Memory, limit = g.max_memory}
	}
	h := as_pairs(head.fields)
	if g.part != nil { return part_decide(g, status, h) }
	if g.want_range {
		raw, one := header_first(h, "content-range")
		if status != 206 || header_count(h, "content-range") != 1 || !one {
			g.reason = .Invalid_Response
			return http.Decision{action = .Reject}
		}
		cr, ok := parse_content_range(raw)
		if !ok {
			g.reason = .Invalid_Response
			return http.Decision{action = .Reject}
		}
		total := cr.total
		if t, pinned := g.pin_total.?; pinned {
			if t != total {
				g.reason = .Invalid_Response
				return http.Decision{action = .Reject}
			}
		}
		res, rerr := resolve_range(g.spec, total)
		if rerr != .None {
			g.reason = .Invalid_Response
			return http.Decision{action = .Reject}
		}
		exp := Chunk_Expectation{first = res.first, last = res.last, has_total = true, total = total}
		if tag, pinned := g.pin_etag.?; pinned {
			exp.has_etag = true
			exp.etag = tag
		}
		if _, e := validate_range_head(status, h, exp); e != .None {
			g.reason = e
			return http.Decision{action = .Reject}
		}
		return sink_decision(g, res.length)
	}
	// Whole representation: 200 only; an unsolicited 206 is rejected.
	if status != 200 {
		g.reason = .Invalid_Response
		return http.Decision{action = .Reject}
	}
	if header_count(h, "content-length") > 1 || header_count(h, "etag") > 1 {
		g.reason = .Invalid_Response
		return http.Decision{action = .Reject}
	}
	if tag, pinned := g.pin_etag.?; pinned {
		raw, found := header_first(h, "etag")
		got, ok := parse_etag(trim_ows(raw))
		if !found || !ok || !strong_eq(got, ETag{false, tag}) {
			g.reason = .Precondition_Failed
			return http.Decision{action = .Reject}
		}
	}
	if n, known := g.expect_len.?; known { return sink_decision(g, n) }
	return sink_decision(g, g.max_memory)
}

@(private = "file")
sink_decision :: proc(g: ^Gate, length: u64) -> http.Decision {
	if g.file {
		r := g.region
		r.length = length
		return http.Decision{action = .File, limit = length, expected = length, region = r}
	}
	if length > g.max_memory {
		g.reason = .Limit
		return http.Decision{action = .Reject}
	}
	if _, known := g.expect_len.?; known || g.want_range {
		return http.Decision{action = .Memory, limit = length, expected = length}
	}
	return http.Decision{action = .Memory, limit = g.max_memory}
}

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
}

EMPTY_SHA256_HEX :: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

@(private)
authorize :: proc(c: ^Client, op: Operation, fail: ^Failure) -> Error {
	if capability_for(op) not_in c.caps { return set_fail(c, fail, op, .Policy_Denied, 0, "", "", 0) }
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
@(private = "file")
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
@(private = "file")
Error_Details :: struct {
	code:       string, // owned unless literal
	code_owned: bool,
	rid:        string, // owned
}

@(private = "file")
details_destroy :: proc(c: ^Client, d: ^Error_Details) {
	if d.code_owned { free_str(d.code, c.allocator) }
	free_str(d.rid, c.allocator)
	d^ = {}
}

@(private = "file")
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

@(private = "file")
classify_http :: proc(e: http.Error, gate: ^Gate) -> (Error, Attempt_Failure) {
	#partial switch e {
	case .Tls_Validation:
		return .Tls_Validation, .Trust
	case .Policy_Denied:
		return .Plain_Http_Not_Allowed, .Trust
	case .Invalid_Input:
		return .Invalid_Input, .Local
	case .Limit:
		return .Limit, .Local
	case .File_Io:
		return .File_Io, .Local
	case .Allocation:
		return .Allocation, .Local
	case .Cancelled:
		if gate != nil && gate.part != nil {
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
@(private = "file")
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

// Run_Info reports how a logical request went, for failure bookkeeping after
// run returns. `now` is the clock reading of the last attempt.
Run_Info :: struct {
	attempts: int,
	retries:  int,
	now:      i64,
	effect:   Write_Effect, // PUT and DELETE only
}

// Prev remembers the retryable failure of the previous attempt so a failing
// retry-time cleanup still reports the original cause.
@(private = "file")
Prev :: struct {
	err:    Error,
	status: int,
	code:   [128]u8,
	code_n: int,
	rid:    [128]u8,
	rid_n:  int,
}

@(private = "file")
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
@(private = "file")
run :: proc(c: ^Client, s: ^Request_Spec, fail: ^Failure, info: ^Run_Info) -> (resp: http.Response, err: Error) {
	budget := retry_budget_init(c.retries)
	attempts := 0
	prev: Prev
	info^ = {}
	// set_fail clears the struct, so the effect is added on every way out.
	defer if err != .None && fail != nil { fail.effect = info.effect }
	for {
		info.attempts = attempts
		info.retries = budget.used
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
		now, clock_ok := now_unix(c)
		if !clock_ok { return {}, set_fail(c, fail, s.op, .Clock, 0, "", "", attempts, budget.used) }
		info.now = now
		fields, signed, ferr := build_fields(c, s, now)
		if ferr != .None { return {}, set_fail(c, fail, s.op, ferr, 0, "", "", attempts, budget.used) }

		lim := http.default_limits()
		lim.max_upload = c.max_upload
		lim.max_response = c.max_resp
		lim.max_error = ERROR_BODY_CAP
		if c.connect_to > 0 { lim.connect = c.connect_to }
		if c.request_to > 0 { lim.request = c.request_to }
		lim.idle = c.idle_to if c.idle_to > 0 else lim.request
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
		r, hf := do_transport(c, req)
		delete(fields, c.allocator)
		if signed.headers != nil { sigv4.signed_head_destroy(&signed) }

		if hf.err != .None {
			add_reply(info, s.op, reply_of_failure(hf))
			e, kind := classify_http(hf.err, s.gate)
			if should_retry(kind, hf.status, "", s.replayable, budget.remaining) {
				prev_set(&prev, e, hf.status, "", "")
				idx, _ := retry_take(&budget)
				do_sleep(c, backoff_ms(idx))
				continue
			}
			return {}, set_fail(c, fail, s.op, e, hf.status, "", "", attempts, budget.used)
		}

		status := r.head.status
		if is_success_status(status) {
			add_reply(info, s.op, reply_of_status(status, ""))
			info.retries = budget.used
			return r, .None
		}

		d := error_details(c, s.op, s.method, &r)
		add_reply(info, s.op, reply_of_status(status, d.code))
		e := map_status(s.op, status, d.code)
		if should_retry(.Status, status, d.code, s.replayable, budget.remaining) {
			prev_set(&prev, e, status, d.code, d.rid)
			http.response_destroy(&r)
			details_destroy(c, &d)
			idx, _ := retry_take(&budget)
			do_sleep(c, backoff_ms(idx))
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
@(private = "package")
Attempt_Info :: struct {
	dispatched:   bool,
	kind:         Attempt_Failure,
	status:       int,
	code:         [128]u8, // validated S3 code or the status fallback
	code_n:       int,
	service_code: bool, // code was parsed from a service error document
	rid:          [128]u8,
	rid_n:        int,
}

// run_once performs exactly one signed attempt with replay disabled. On a 2xx
// the caller owns the response and destroys it with http.response_destroy.
// Failure details stay value-only in `info`.
//
// Every attempt, including best-effort cleanup, rechecks the signed mode and
// the capability of the operation before the clock, signer or transport are
// touched, so a client that lost write access mid-upload sends nothing more.
@(private = "package")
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
	if capability_for(s.op) not_in c.caps {
		info.kind = .Local
		return {}, .Policy_Denied
	}
	now, clock_ok := now_unix(c)
	if !clock_ok {
		info.kind = .Local
		return {}, .Clock
	}
	fields, signed, ferr := build_fields(c, s, now)
	if ferr != .None {
		info.kind = .Local
		return {}, ferr
	}
	lim := http.default_limits()
	lim.max_upload = c.max_upload
	lim.max_response = s.max_response if s.max_response > 0 else c.max_resp
	lim.max_error = ERROR_BODY_CAP
	if c.connect_to > 0 { lim.connect = c.connect_to }
	if c.request_to > 0 { lim.request = c.request_to }
	lim.idle = c.idle_to if c.idle_to > 0 else lim.request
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
	info.dispatched = true
	r, hf := do_transport(c, req)
	delete(fields, c.allocator)
	if signed.headers != nil { sigv4.signed_head_destroy(&signed) }
	if hf.err != .None {
		e, kind := classify_http(hf.err, s.gate)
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

// client_sleep sleeps through the client's hook (real sleep when nil).
@(private = "package")
client_sleep :: proc(c: ^Client, ms: u64) {
	do_sleep(c, ms)
}

// year_at reuses the attempt's own clock reading instead of consuming
// another tick.
@(private = "file")
year_at :: proc "contextless" (now: i64) -> i64 {
	return year_of_unix(now)
}

// ---------------------------------------------------------------- HEAD bucket

head_bucket :: proc(c: ^Client, bucket: string, fail: ^Failure = nil) -> Error {
	if e := authorize(c, .Head_Bucket, fail); e != .None { return e }
	t, te := build_target(c.parts, c.addressing, bucket, nil, nil, c.allocator)
	if te != .None { return set_fail(c, fail, .Head_Bucket, te, 0, "", "", 0) }
	defer target_destroy(&t, c.allocator)
	g := Gate{op = .Head_Bucket, max_memory = ERROR_BODY_CAP}
	s := Request_Spec{op = .Head_Bucket, method = .HEAD, target = t, digest = EMPTY_SHA256_HEX, gate = &g, replayable = true}
	info: Run_Info
	r, e := run(c, &s, fail, &info)
	if e != .None { return e }
	http.response_destroy(&r)
	return .None
}

// ---------------------------------------------------------------- HEAD object

// Condition is an If-Match / If-None-Match header value in wire form, e.g.
// `"abc"`, or the wildcard `*`. It is validated before any I/O or signing.
@(private)
condition_ok :: proc "contextless" (s: string) -> bool {
	if s == "*" { return true }
	_, valid := parse_etag(s)
	return valid
}

@(private = "file")
add_condition :: proc(hdrs: ^[dynamic]sigv4.Header, name: string, v: Maybe(string)) -> Error {
	if s, ok := v.?; ok {
		if !condition_ok(s) { return .Invalid_Header }
		if _, ae := append(hdrs, sigv4.Header{name, s}); ae != nil { return .Allocation }
	}
	return .None
}

head_object :: proc(
	c: ^Client,
	bucket, key: string,
	if_none_match: Maybe(string) = nil,
	fail: ^Failure = nil,
) -> (m: Object_Meta, err: Error) {
	if e := authorize(c, .Head_Object, fail); e != .None { return {}, e }
	t, te := build_target(c.parts, c.addressing, bucket, key, nil, c.allocator)
	if te != .None { return {}, set_fail(c, fail, .Head_Object, te, 0, "", "", 0) }
	defer target_destroy(&t, c.allocator)
	extra, xerr := make([dynamic]sigv4.Header, 0, 2, c.allocator)
	if xerr != nil { return {}, set_fail(c, fail, .Head_Object, .Allocation, 0, "", "", 0) }
	defer delete(extra)
	if e := add_condition(&extra, "if-none-match", if_none_match); e != .None {
		return {}, set_fail(c, fail, .Head_Object, e, 0, "", "", 0)
	}
	g := Gate{op = .Head_Object, max_memory = ERROR_BODY_CAP}
	s := Request_Spec{op = .Head_Object, method = .HEAD, target = t, extra = extra[:], digest = EMPTY_SHA256_HEX, gate = &g, replayable = true}
	info: Run_Info
	r, e := run(c, &s, fail, &info)
	if e != .None { return {}, e }
	defer http.response_destroy(&r)
	if r.head.status != 200 { return {}, set_fail(c, fail, .Head_Object, .Invalid_Response, r.head.status, "", "", info.attempts, info.retries) }
	meta, me := parse_object_meta(r.head.status, as_pairs(r.head.fields), year_at(info.now), c.allocator)
	if me != .None { return {}, set_fail(c, fail, .Head_Object, me, r.head.status, "", "", info.attempts, info.retries) }
	return meta, .None
}

// ---------------------------------------------------------------- PUT

Put_Result :: struct {
	size:     u64,
	sha256:   [64]u8, // lowercase hex of exactly the bytes sent
	has_etag: bool,
	etag:     string, // owned opaque tag, "" when absent
	weak:     bool,
}

put_result_destroy :: proc(r: ^Put_Result, allocator: mem.Allocator) {
	free_str(r.etag, allocator)
	r^ = {}
}

@(private = "file")
put_finish :: proc(c: ^Client, r: ^http.Response, size: u64, digest: [64]u8) -> (p: Put_Result, err: Error) {
	p.size = size
	p.sha256 = digest
	// Tolerant PUT rule: first parseable ETag, otherwise absent.
	if e, ok := put_etag(as_pairs(r.head.fields)); ok {
		tag, te := dup(e.tag, c.allocator)
		if te != .None { return {}, te }
		p.has_etag = true
		p.etag = tag
		p.weak = e.weak
	}
	return p, .None
}

// Put_Conditions are optional conditional-write headers, wire-form ETags
// (`"abc"`, `W/"abc"`) or `*`. If-None-Match: * is the create-only write.
Put_Conditions :: struct {
	if_match:      Maybe(string),
	if_none_match: Maybe(string),
}

// put_headers validates and builds the PUT-specific headers in the order
// content-type, if-match, if-none-match. It runs before any file or network
// I/O and in both auth modes. Surrounding whitespace on the content type is
// trimmed (bukko-storage effective_content_type); blank selects octet-stream;
// controls, CR, LF, NUL and DEL are rejected. The returned values borrow from
// the inputs.
@(private = "file")
put_headers :: proc(
	content_type: string,
	cond: Put_Conditions,
	out: ^[5]sigv4.Header,
) -> (n: int, err: Error) {
	ct := trim_ows(content_type)
	if len(ct) == 0 { ct = DEFAULT_OCTET_STREAM }
	if !sigv4.valid_field_value(ct) { return 0, .Invalid_Header }
	out[n] = sigv4.Header{"content-type", ct}
	n += 1
	if v, ok := cond.if_match.?; ok {
		if !condition_ok(v) { return 0, .Invalid_Header }
		out[n] = sigv4.Header{"if-match", v}
		n += 1
	}
	if v, ok := cond.if_none_match.?; ok {
		if !condition_ok(v) { return 0, .Invalid_Header }
		out[n] = sigv4.Header{"if-none-match", v}
		n += 1
	}
	return n, .None
}

put_object_bytes :: proc(
	c: ^Client,
	bucket, key: string,
	data: []u8,
	content_type: string = "",
	fail: ^Failure = nil,
	cond: Put_Conditions = {},
) -> (p: Put_Result, err: Error) {
	if e := authorize(c, .Put_Object, fail); e != .None { return {}, e }
	if u64(len(data)) > c.max_upload { return {}, set_fail(c, fail, .Put_Object, .Limit, 0, "", "", 0) }
	hdrs: [5]sigv4.Header
	nh, he := put_headers(content_type, cond, &hdrs)
	if he != .None { return {}, set_fail(c, fail, .Put_Object, he, 0, "", "", 0) }
	t, te := build_target(c.parts, c.addressing, bucket, key, nil, c.allocator)
	if te != .None { return {}, set_fail(c, fail, .Put_Object, te, 0, "", "", 0) }
	defer target_destroy(&t, c.allocator)

	hex := sigv4.digest_hex(sigv4.sha256(data))
	g := Gate{op = .Put_Object, max_memory = ERROR_BODY_CAP}
	s := Request_Spec{
		op = .Put_Object, method = .PUT, target = t, extra = hdrs[:nh], source = data,
		digest = string(hex[:]), gate = &g, replayable = true,
	}
	info: Run_Info
	r, e := run(c, &s, fail, &info)
	if e != .None { return {}, e }
	defer http.response_destroy(&r)
	res, pe := put_finish(c, &r, u64(len(data)), hex)
	if pe != .None { return {}, fail_after_write(c, fail, .Put_Object, pe, r.head.status, &info) }
	return res, .None
}

// put_object_file uploads a regular file through a private snapshot so the
// reported digest always matches the bytes sent. A source that changes while it is
// copied is refused with File_Io and Failure.source_changed; later changes do no harm.
// Every header and the target are validated before the source is opened.
put_object_file :: proc(
	c: ^Client,
	bucket, key, path: string,
	content_type: string = "",
	fail: ^Failure = nil,
	cond: Put_Conditions = {},
) -> (p: Put_Result, err: Error) {
	if e := authorize(c, .Put_Object, fail); e != .None { return {}, e }
	hdrs: [5]sigv4.Header
	nh, he := put_headers(content_type, cond, &hdrs)
	if he != .None { return {}, set_fail(c, fail, .Put_Object, he, 0, "", "", 0) }
	t, te := build_target(c.parts, c.addressing, bucket, key, nil, c.allocator)
	if te != .None { return {}, set_fail(c, fail, .Put_Object, te, 0, "", "", 0) }
	defer target_destroy(&t, c.allocator)

	snap, se := snapshot_file(path, c.max_upload, c.scratch_dir, c.allocator, c.snapshot_fault)
	if se != .None {
		set_fail(c, fail, .Put_Object, se, 0, "", "", 0)
		if fail != nil { fail.source_changed = snap.source_changed }
		return {}, se
	}
	defer snapshot_close(&snap)

	g := Gate{op = .Put_Object, max_memory = ERROR_BODY_CAP}
	s := Request_Spec{
		op = .Put_Object, method = .PUT, target = t, extra = hdrs[:nh],
		source = http.File_Region{fd = i32(snap.fd), offset = 0, length = snap.length},
		digest = string(snap.digest[:]), gate = &g, replayable = true,
	}
	info: Run_Info
	r, e := run(c, &s, fail, &info)
	if e != .None { return {}, e }
	defer http.response_destroy(&r)
	res, pe := put_finish(c, &r, snap.length, snap.digest)
	if pe != .None { return {}, fail_after_write(c, fail, .Put_Object, pe, r.head.status, &info) }
	return res, .None
}

// ---------------------------------------------------------------- DELETE

// delete_object reports Not_Found_Object for a missing key; the Bukko adapter
// treats that as success.
delete_object :: proc(c: ^Client, bucket, key: string, fail: ^Failure = nil) -> Error {
	if e := authorize(c, .Delete_Object, fail); e != .None { return e }
	t, te := build_target(c.parts, c.addressing, bucket, key, nil, c.allocator)
	if te != .None { return set_fail(c, fail, .Delete_Object, te, 0, "", "", 0) }
	defer target_destroy(&t, c.allocator)
	g := Gate{op = .Delete_Object, max_memory = ERROR_BODY_CAP}
	s := Request_Spec{op = .Delete_Object, method = .DELETE, target = t, digest = EMPTY_SHA256_HEX, gate = &g, replayable = true}
	info: Run_Info
	r, e := run(c, &s, fail, &info)
	if e != .None { return e }
	http.response_destroy(&r)
	return .None
}

// ---------------------------------------------------------------- GET bytes

Get_Options :: struct {
	range:         Maybe(Range_Spec),
	if_match:      Maybe(string), // wire-form ETag; also pins a strong tag
	if_none_match: Maybe(string),
	pin_total:     Maybe(u64),
	max_bytes:     u64, // zero selects the client response cap
}

Get_Result :: struct {
	meta: Object_Meta,
	data: []u8, // owned by the client allocator
}

get_result_destroy :: proc(r: ^Get_Result, allocator: mem.Allocator) {
	object_meta_destroy(&r.meta, allocator)
	if r.data != nil { delete(r.data, allocator) }
	r^ = {}
}

// strong_tag extracts the opaque tag when the wire value is a strong ETag.
@(private = "file")
strong_tag :: proc(v: Maybe(string)) -> (tag: string, has: bool, err: Error) {
	s, ok := v.?
	if !ok || s == "*" { return "", false, .None } // wildcard pins nothing
	e, valid := parse_etag(s)
	if !valid || e.weak { return "", false, .Invalid_Header }
	return e.tag, true, .None
}

get_object_bytes :: proc(
	c: ^Client,
	bucket, key: string,
	opts: Get_Options = {},
	fail: ^Failure = nil,
) -> (res: Get_Result, err: Error) {
	if e := authorize(c, .Get_Object, fail); e != .None { return {}, e }
	t, te := build_target(c.parts, c.addressing, bucket, key, nil, c.allocator)
	if te != .None { return {}, set_fail(c, fail, .Get_Object, te, 0, "", "", 0) }
	defer target_destroy(&t, c.allocator)

	extra, xerr := make([dynamic]sigv4.Header, 0, 4, c.allocator)
	if xerr != nil { return {}, set_fail(c, fail, .Get_Object, .Allocation, 0, "", "", 0) }
	defer delete(extra)
	range_buf: sigv4.Buf
	sigv4.buf_init(&range_buf, c.allocator)
	defer sigv4.buf_destroy(&range_buf)

	g := Gate{op = .Get_Object, max_memory = opts.max_bytes > 0 ? min(opts.max_bytes, c.max_resp) : c.max_resp}
	if spec, ok := opts.range.?; ok {
		if e := validate_range_spec(spec); e != .None { return {}, set_fail(c, fail, .Get_Object, e, 0, "", "", 0) }
		// A pinned total makes satisfiability known locally: resolve it before
		// anything is sent.
		if total, pinned := opts.pin_total.?; pinned {
			if _, re := resolve_range(spec, total); re != .None { return {}, set_fail(c, fail, .Get_Object, re, 0, "", "", 0) }
		}
		format_range_header(&range_buf, spec)
		if range_buf.err != .None { return {}, set_fail(c, fail, .Get_Object, .Allocation, 0, "", "", 0) }
		if _, ae := append(&extra, sigv4.Header{"range", string(range_buf.data[:])}); ae != nil {
			return {}, set_fail(c, fail, .Get_Object, .Allocation, 0, "", "", 0)
		}
		g.want_range = true
		g.spec = spec
		g.pin_total = opts.pin_total
	}
	if e := add_condition(&extra, "if-match", opts.if_match); e != .None { return {}, set_fail(c, fail, .Get_Object, e, 0, "", "", 0) }
	if e := add_condition(&extra, "if-none-match", opts.if_none_match); e != .None { return {}, set_fail(c, fail, .Get_Object, e, 0, "", "", 0) }
	tag, has_tag, terr := strong_tag(opts.if_match)
	if terr != .None { return {}, set_fail(c, fail, .Get_Object, terr, 0, "", "", 0) }
	if has_tag { g.pin_etag = tag }

	s := Request_Spec{op = .Get_Object, method = .GET, target = t, extra = extra[:], digest = EMPTY_SHA256_HEX, gate = &g, replayable = true}
	info: Run_Info
	r, e := run(c, &s, fail, &info)
	if e != .None { return {}, e }
	defer http.response_destroy(&r)
	if r.head.status != 200 && r.head.status != 206 { return {}, set_fail(c, fail, .Get_Object, .Invalid_Response, r.head.status, "", "", info.attempts, info.retries) }
	meta, me := parse_object_meta(r.head.status, as_pairs(r.head.fields), year_at(info.now), c.allocator)
	if me != .None { return {}, set_fail(c, fail, .Get_Object, me, r.head.status, "", "", info.attempts, info.retries) }
	if r.count != u64(len(r.body)) {
		object_meta_destroy(&meta, c.allocator)
		return {}, set_fail(c, fail, .Get_Object, .Invalid_Response, r.head.status, "", "", info.attempts, info.retries)
	}
	res.meta = meta
	res.data = r.body // ownership moves to the caller
	r.body = nil
	return res, .None
}

// ---------------------------------------------------------------- GET file

Download_Options :: struct {
	range:         Maybe(Range_Spec),
	if_none_match: Maybe(string),
	max_bytes:     u64, // zero applies no extra cap beyond the object length
	durable:       bool,
}

Download_Result :: struct {
	meta:       Object_Meta, // from the HEAD, owned
	downloaded: u64,
	durable: bool,
}

download_result_destroy :: proc(r: ^Download_Result, allocator: mem.Allocator) {
	object_meta_destroy(&r.meta, allocator)
	r^ = {}
}

@(private = "file")
Sink :: struct {
	c:    ^Client,
	dest: string,
	st:   Stage,
	gate: ^Gate,
	have: bool,
	check: ^Parallel_Options, // lifetime: borrowed from download_single for all attempts
	cancelled: bool,
	durable: bool,
}

// prepare_sink makes a fresh stage for every attempt. A failed earlier stage
// is discarded first; the first attempt reuses the already created one.
@(private = "file")
prepare_sink :: proc(user: rawptr, attempt: int) -> Error {
	k := (^Sink)(user)
	if download_cancelled(k.check) {
		k.cancelled = true
		return .Invalid_Input
	}
	if attempt > 0 {
		if k.have {
			e := stage_discard(&k.st)
			k.have = false
			if e != .None { return .Cleanup_Failed }
		}
		st, se := stage_create(k.dest, k.c.allocator, k.durable, k.c.stage_fault)
		if se != .None { return se }
		k.st = st
		k.have = true
	}
	k.gate.region = http.File_Region{fd = i32(k.st.fd), offset = 0}
	return .None
}

download_file :: proc(
	c: ^Client,
	bucket, key, dest: string,
	opts: Download_Options = {},
	fail: ^Failure = nil,
) -> (res: Download_Result, err: Error) {
	if e := authorize(c, .Get_Object, fail); e != .None { return {}, e }
	// Local validation first: a bad range, destination or condition never
	// reaches the network and creates no stage.
	if spec, ok := opts.range.?; ok {
		if e := validate_range_spec(spec); e != .None { return {}, set_fail(c, fail, .Get_Object, e, 0, "", "", 0) }
	}
	if !valid_dest(dest) { return {}, set_fail(c, fail, .Get_Object, .Invalid_Input, 0, "", "", 0) }
	if v, ok := opts.if_none_match.?; ok && !condition_ok(v) {
		return {}, set_fail(c, fail, .Get_Object, .Invalid_Header, 0, "", "", 0)
	}
	// 1. HEAD with the optional condition. A 304 leaves no stage.
	meta, he := head_object(c, bucket, key, opts.if_none_match, fail)
	if he != .None { return {}, he }
	committed := false
	defer if !committed { object_meta_destroy(&meta, c.allocator) }
	if !meta.has_length || !meta.has_etag || meta.etag_weak {
		return {}, set_fail(c, fail, .Get_Object, .Invalid_Response, meta.status, "", "", 1)
	}
	// 2. Resolve the range before staging.
	first, length := u64(0), meta.length
	want_range := false
	if spec, ok := opts.range.?; ok {
		rr, re := resolve_range(spec, meta.length)
		if re != .None { return {}, set_fail(c, fail, .Get_Object, re, 0, "", "", 0) }
		first, length = rr.first, rr.length
		want_range = true
	}
	if opts.max_bytes > 0 && length > opts.max_bytes { return {}, set_fail(c, fail, .Get_Object, .Limit, 0, "", "", 0) }
	if length > u64(max(i64)) { return {}, set_fail(c, fail, .Get_Object, .Limit, 0, "", "", 0) }

	durable := false
	e := download_single(c, bucket, key, dest, &meta, first, length, want_range, nil, opts.durable, &durable, fail)
	if e != .None { return {}, e }
	committed = true
	return Download_Result{meta = meta, downloaded = length, durable = durable}, .None
}

@(private)
download_single :: proc(
	c: ^Client,
	bucket, key, dest: string,
	meta: ^Object_Meta,
	first, length: u64,
	want_range: bool,
	check: ^Parallel_Options,
	durable: bool,
	flushed: ^bool,
	fail: ^Failure,
) -> Error {
	t, te := build_target(c.parts, c.addressing, bucket, key, nil, c.allocator)
	if te != .None { return set_fail(c, fail, .Get_Object, te, 0, "", "", 0) }
	defer target_destroy(&t, c.allocator)

	// 3. Stage, then GET with If-Match and the resolved closed range.
	st, se := stage_create(dest, c.allocator, durable, c.stage_fault)
	if se != .None { return set_fail(c, fail, .Get_Object, se, 0, "", "", 0) }
	g := Gate{op = .Get_Object, max_memory = c.max_resp, file = true}
	// lifetime: this call owns the stage and gate through the synchronous GET.
	sink := Sink{c = c, dest = dest, st = st, gate = &g, have = true, check = check, durable = durable}
	promoted := false
	defer if !promoted {
		if sink.have {
			if ce := stage_discard(&sink.st); ce != .None && fail != nil { fail.cleanup_failed = true }
		}
	}

	etag_hdr, eerr := strings.concatenate({"\"", meta.etag, "\""}, c.allocator)
	if eerr != nil { return set_fail(c, fail, .Get_Object, .Allocation, 0, "", "", 0) }
	defer delete(etag_hdr, c.allocator)
	extra, xerr := make([dynamic]sigv4.Header, 0, 3, c.allocator)
	if xerr != nil { return set_fail(c, fail, .Get_Object, .Allocation, 0, "", "", 0) }
	defer delete(extra)
	if _, ae := append(&extra, sigv4.Header{"if-match", etag_hdr}); ae != nil {
		return set_fail(c, fail, .Get_Object, .Allocation, 0, "", "", 0)
	}
	rbuf: sigv4.Buf
	sigv4.buf_init(&rbuf, c.allocator)
	defer sigv4.buf_destroy(&rbuf)
	if want_range {
		last := first + length - 1
		format_range_header(&rbuf, Range_Spec{kind = .Closed, first = first, last = last})
		if rbuf.err != .None { return set_fail(c, fail, .Get_Object, .Allocation, 0, "", "", 0) }
		if _, ae := append(&extra, sigv4.Header{"range", string(rbuf.data[:])}); ae != nil {
			return set_fail(c, fail, .Get_Object, .Allocation, 0, "", "", 0)
		}
		g.want_range = true
		g.spec = Range_Spec{kind = .Closed, first = first, last = last}
		g.pin_total = meta.length
	}
	g.pin_etag = meta.etag
	g.expect_len = length

	s := Request_Spec{
		op = .Get_Object, method = .GET, target = t, extra = extra[:], digest = EMPTY_SHA256_HEX,
		gate = &g, replayable = true, on_attempt = prepare_sink, sink = &sink,
	}
	info: Run_Info
	r, e := run(c, &s, fail, &info)
	if e != .None {
		if sink.cancelled && fail != nil { fail.cancelled = true }
		return e
	}
	defer http.response_destroy(&r)
	if r.count != length { return set_fail(c, fail, .Get_Object, .Invalid_Response, r.head.status, "", "", info.attempts, info.retries) }

	if check != nil {
		if verify_error := verify_download_stage(&sink.st, length, check, c, fail, r.head.status, info.attempts, info.retries); verify_error != .None {
			return verify_error
		}
	}
	// 4. Promote only after complete, validated, flushed close.
	if pe := promote_download(c, &sink.st, fail, r.head.status, info.attempts, info.retries, flushed); pe != .None { return pe }
	sink.have = false
	promoted = true
	return .None
}

@(private)
promote_download :: proc(c: ^Client, s: ^Stage, fail: ^Failure, status, attempts, retries: int, flushed: ^bool) -> Error {
	if e := stage_promote(s); e != .None {
		set_fail(c, fail, .Get_Object, e, status, "", "", attempts, retries)
		if fail != nil { fail.published = s.pub.outcome == .Published }
		return e
	}
	flushed^ = s.pub.outcome == .Durable
	return .None
}

// ---------------------------------------------------------------- list

// list_page returns one decoded page unchanged. Destroy it with
// s3xml.destroy_list_objects_v2 and the client allocator.
list_page :: proc(
	c: ^Client,
	bucket: string,
	q: Page_Query,
	response_cap: u64 = 0,
	fail: ^Failure = nil,
) -> (page: s3xml.List_Objects_V2_Result, err: Error) {
	if e := authorize(c, .List_Objects, fail); e != .None { return {}, e }
	t, te := build_target(c.parts, c.addressing, bucket, nil, q, c.allocator)
	if te != .None { return {}, set_fail(c, fail, .List_Objects, te, 0, "", "", 0) }
	defer target_destroy(&t, c.allocator)
	cap := response_cap > 0 ? min(response_cap, c.max_resp) : c.max_resp
	g := Gate{op = .List_Objects, max_memory = cap}
	s := Request_Spec{op = .List_Objects, method = .GET, target = t, digest = EMPTY_SHA256_HEX, gate = &g, replayable = true}
	info: Run_Info
	r, e := run(c, &s, fail, &info)
	if e != .None { return {}, e }
	defer http.response_destroy(&r)

	res, out := s3xml.parse_list_objects_v2(u16(r.head.status), string(r.body), c.allocator)
	switch out.kind {
	case .Success:
		return res, .None
	case .Service_Error:
		// A root Error on a 200 is never a valid list result. Keep a validated
		// request id from the header, else from the document.
		code := out.error.code
		mapped := retryable_code(code) ? Error.Unavailable : Error.Http_Error
		rid := ""
		if h, ok := header_first(as_pairs(r.head.fields), "x-amz-request-id"); ok && safe_token(trim_ows(h)) {
			rid = trim_ows(h)
		} else if x, has := out.error.request_id.?; has && safe_token(x) {
			rid = x
		}
		set_fail(c, fail, .List_Objects, mapped, r.head.status, safe_token(code) ? code : "", rid, info.attempts, info.retries)
		s3xml.destroy_outcome(&out, c.allocator)
		return {}, mapped
	case .Local_Failure:
		e2 := Error.Invalid_Response
		#partial switch out.failure {
		case .Limit, .Overflow: e2 = .Limit
		case .Allocation: e2 = .Allocation
		}
		return {}, set_fail(c, fail, .List_Objects, e2, r.head.status, "", "", info.attempts, info.retries)
	}
	return {}, .Invalid_Response
}

Listed_Object :: struct {
	key:           string,
	last_modified: string,
	etag:          string,
	size:          u64,
}

// Listing owns every string. Destroy with listing_destroy.
Listing :: struct {
	objects:  []Listed_Object,
	prefixes: []string,
	pages:    int,
}

listing_destroy :: proc(l: ^Listing, allocator: mem.Allocator) {
	for o in l.objects {
		free_str(o.key, allocator)
		free_str(o.last_modified, allocator)
		free_str(o.etag, allocator)
	}
	for p in l.prefixes { free_str(p, allocator) }
	if l.objects != nil { delete(l.objects, allocator) }
	if l.prefixes != nil { delete(l.prefixes, allocator) }
	l^ = {}
}

List_Options :: struct {
	prefix:      string, // empty is omitted from the request
	delimiter:   Maybe(string),
	start_after: Maybe(string),
	max_keys:    u32, // zero selects 1000
}

// list_all walks all pages under the configured budgets. It either returns a
// complete listing or an error with nothing retained.
list_all :: proc(c: ^Client, bucket: string, o: List_Options = {}, fail: ^Failure = nil) -> (out: Listing, err: Error) {
	if e := authorize(c, .List_Objects, fail); e != .None { return {}, e }
	w: Walk
	if e := walk_init(&w, c.walk_limits, nil, c.allocator); e != .None { return {}, set_fail(c, fail, .List_Objects, e, 0, "", "", 0) }
	defer walk_destroy(&w)

	objs, oerr := make([dynamic]Listed_Object, 0, 16, c.allocator)
	if oerr != nil { return {}, set_fail(c, fail, .List_Objects, .Allocation, 0, "", "", 0) }
	pfx, perr := make([dynamic]string, 0, 4, c.allocator)
	if perr != nil {
		delete(objs)
		return {}, set_fail(c, fail, .List_Objects, .Allocation, 0, "", "", 0)
	}
	ok := false
	defer if !ok {
		// Release every accumulated string and both dynamic arrays (with their
		// true capacity): nothing partial escapes on error.
		for item in objs {
			free_str(item.key, c.allocator)
			free_str(item.last_modified, c.allocator)
			free_str(item.etag, c.allocator)
		}
		for p in pfx { free_str(p, c.allocator) }
		delete(objs)
		delete(pfx)
	}
	mk := o.max_keys > 0 ? o.max_keys : DEFAULT_MAX_KEYS
	cursor: Maybe(string)
	for {
		if !walk_can_request(&w) { return {}, set_fail(c, fail, .List_Objects, .Page_Budget, 0, "", "", 0) }
		cap := walk_response_cap(&w)
		if cap == 0 { return {}, set_fail(c, fail, .List_Objects, .Page_Budget, 0, "", "", 0) }
		q := Page_Query{
			delimiter = o.delimiter, continuation_token = cursor, start_after = o.start_after, max_keys = mk,
		}
		if len(o.prefix) > 0 { q.prefix = o.prefix }
		page, pe := list_page(c, bucket, q, cap, fail)
		if pe != .None { walk_fail_request(&w, pe); return {}, pe }
		entries := len(page.contents) + len(page.common_prefixes)
		step, we := walk_accept(&w, entries, u64(len(page.backing)), page.is_truncated, page.next_continuation_token)
		if we != .None {
			s3xml.destroy_list_objects_v2(&page, c.allocator)
			return {}, set_fail(c, fail, .List_Objects, we, 0, "", "", 0)
		}
		cerr := Error.None
		for it in page.contents {
			k, e1 := dup(it.key, c.allocator)
			lm, e2 := dup(it.last_modified, c.allocator)
			et, e3 := dup(it.etag, c.allocator)
			if e1 != .None || e2 != .None || e3 != .None {
				free_str(k, c.allocator); free_str(lm, c.allocator); free_str(et, c.allocator)
				cerr = .Allocation
				break
			}
			if _, ae := append(&objs, Listed_Object{k, lm, et, it.size}); ae != nil {
				free_str(k, c.allocator); free_str(lm, c.allocator); free_str(et, c.allocator)
				cerr = .Allocation
				break
			}
		}
		if cerr == .None {
			for p in page.common_prefixes {
				cp, e := dup(p, c.allocator)
				if e != .None { cerr = e; break }
				if _, ae := append(&pfx, cp); ae != nil {
					free_str(cp, c.allocator)
					cerr = .Allocation
					break
				}
			}
		}
		s3xml.destroy_list_objects_v2(&page, c.allocator)
		if cerr != .None { return {}, set_fail(c, fail, .List_Objects, cerr, 0, "", "", 0) }
		out.pages += 1
		if step.done { break }
		cursor = step.token
	}
	// Hand out exact-size slices so listing_destroy frees them with the size
	// they were allocated with; empty results are nil. The dynamic arrays are
	// released by the deferred cleanup only when a copy fails.
	if len(objs) > 0 {
		os, e1 := make([]Listed_Object, len(objs), c.allocator)
		if e1 != nil { return {}, set_fail(c, fail, .List_Objects, .Allocation, 0, "", "", 0) }
		copy(os, objs[:])
		out.objects = os
	}
	if len(pfx) > 0 {
		ps, e2 := make([]string, len(pfx), c.allocator)
		if e2 != nil {
			if out.objects != nil { delete(out.objects, c.allocator); out.objects = nil }
			return {}, set_fail(c, fail, .List_Objects, .Allocation, 0, "", "", 0)
		}
		copy(ps, pfx[:])
		out.prefixes = ps
	}
	// Strings now belong to out; free only the dynamic buffers.
	delete(objs)
	delete(pfx)
	objs = nil
	pfx = nil
	ok = true
	return out, .None
}
