package main

// Replay of real Quint traces of odin/sigv4/model/sigv4.qnt against the
// compiled odin/sigv4 package.
//
// The trace supplies only the decoded input action (`last`): the abstract
// Validate inputs and the control actions. Every observable is then recomputed
// from the real package and compared with the expected state of the trace.
// Nothing is copied from the expected state into the harness.
//
//   Validate      builds a concrete request (or presign inputs) from the
//                 abstract inputs and runs the real call once, with a counting
//                 allocator and a trace. A validation error maps to "rejected".
//   Canonicalize  reveals the real canonical request: the token participates
//   StripAuth     only if the canonical bytes mention x-amz-security-token; a
//                 prior Authorization is stripped when the canonical bytes no
//                 longer mention authorization or x-amz-signature.
//   Sign          recomputes the signature without the token, so the digest
//                 depends on the token only if the real signatures differ.
//   Finish        reveals the real result (header list or URL) and whether it
//                 carries the token.
//   ComputeFail   re-runs the call with an allocator that fails one allocation
//                 chosen by the abstract phase (see fault_limit) and requires
//                 .Allocation, no output and no live allocation.
//   Reset         releases all per-call state.
//
// The real call is atomic, so it runs once at Validate and later steps reveal
// its stages. That is the abstraction boundary of the model. The prior
// Authorization before StripAuth is read from the real caller head.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import sigv4 ".."

T_UNIX :: i64(1_369_353_600)
ACCESS :: "AKIAIOSFODNN7EXAMPLE"
TOKEN :: "STS/token+value="
REGION :: "us-east-1"
OBJECT_KEY :: "dir/\xc3\xa9.txt"
PAYLOAD_DIGEST :: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
// The secret is long enough that key derivation is the only allocation of at
// least this size; it marks the boundary between canonicalization and signing.
SECRET_LEN :: 1000
MARKER_MIN :: SECRET_LEN + 4
MAX_CALLS :: i64(3)
MAX_HEADERS :: 6

Phase :: enum {
	Init,
	Validated,
	Canonical,
	Signed,
	Returned,
	Rejected,
}

Op :: enum {
	Unset,
	Sign_Headers,
	Presign,
}

// Count_Allocator forwards to backing, counts allocations and fails every one
// after `limit` (limit < 0 means never).
Count_Allocator :: struct {
	backing:     mem.Allocator,
	limit:       int,
	count:       int,
	failed:      bool,
	marker:      int, // 1-based index of the first allocation >= MARKER_MIN
	marker_hits: int,
}

count_proc :: proc(
	allocator_data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	ca := (^Count_Allocator)(allocator_data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if ca.limit >= 0 && ca.count >= ca.limit {
			ca.failed = true
			return nil, .Out_Of_Memory
		}
		ca.count += 1
		if size >= MARKER_MIN {
			ca.marker_hits += 1
			if ca.marker == 0 {
				ca.marker = ca.count
			}
		}
	}
	return ca.backing.procedure(ca.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

Harness :: struct {
	phase:     Phase,
	op:        Op,
	in_valid:  bool,
	in_token:  bool,
	in_prior:  bool,
	in_host:   string,
	in_expiry: string,
	in_payload: string,
	orig_head: i64,
	stripped:  bool,
	digest:    i64,
	calls:     i64,
	prev_tok:  bool,

	// Concrete inputs built from the abstract ones.
	hbuf:      [MAX_HEADERS]sigv4.Header,
	hn:        int,
	snap:      [MAX_HEADERS]sigv4.Header,
	req:       sigv4.Request,
	pay:       sigv4.Payload,
	ep:        sigv4.Endpoint,
	bucket:    string,
	expires:   u64,
	creds:     sigv4.Credentials,
	secret:    []byte,

	// The real call.
	ca:        Count_Allocator,
	alloc:     mem.Allocator,
	head:      sigv4.Signed_Head,
	url:       string,
	trace:     sigv4.Trace,
	n_alloc:   int,
}

reject :: proc(msg: string) -> bool {
	fmt.eprintfln("sigv4 replay: %s", msg)
	return false
}

// release frees everything the real call and the fixture own.
release :: proc(h: ^Harness) {
	if h.head.headers != nil {
		sigv4.signed_head_destroy(&h.head)
	}
	if len(h.url) > 0 {
		sigv4.presigned_url_destroy(h.url, h.alloc)
	}
	if h.trace.allocator.procedure != nil {
		sigv4.trace_destroy(&h.trace)
	}
	if h.secret != nil {
		delete(h.secret)
	}
	h.head = {}
	h.url = ""
	h.trace = {}
	h.secret = nil
}

reset_state :: proc(h: ^Harness, calls: i64, prev_tok: bool) {
	release(h)
	h^ = {}
	h.phase = .Init
	h.in_host = "none"
	h.in_expiry = "valid"
	h.in_payload = "unsigned"
	h.calls = calls
	h.prev_tok = prev_tok
}

phase_text :: proc(p: Phase) -> string {
	switch p {
	case .Init:      return "init"
	case .Validated: return "validated"
	case .Canonical: return "canonical"
	case .Signed:    return "signed"
	case .Returned:  return "returned"
	case .Rejected:  return "rejected"
	}
	return "?"
}

op_text :: proc(o: Op) -> string {
	switch o {
	case .Unset:        return "init"
	case .Sign_Headers: return "sign_headers"
	case .Presign:      return "presign"
	}
	return "?"
}

// intern returns the static option equal to s, so nothing borrows the decode
// arena after the step.
intern :: proc(s: string, options: []string) -> (string, bool) {
	for o in options {
		if o == s {
			return o, true
		}
	}
	return "", false
}

add_header :: proc(h: ^Harness, name, value: string) {
	h.hbuf[h.hn] = sigv4.Header{name, value}
	h.hn += 1
}

// build_inputs turns the abstract Validate inputs into a concrete call.
build_inputs :: proc(h: ^Harness, v: Action_Validate) -> bool {
	op_s, ok1 := intern(v.o, {"sign_headers", "presign"})
	host_s, ok2 := intern(v.host, {"supplied", "derived", "none"})
	exp_s, ok3 := intern(v.exp, {"valid", "zero", "too_large"})
	pay_s, ok4 := intern(v.pay, {"body", "digest", "unsigned", "streaming"})
	if !(ok1 && ok2 && ok3 && ok4) {
		return reject("unknown abstract input value")
	}
	if op_s == "sign_headers" {
		h.op = Op.Sign_Headers
	} else {
		h.op = Op.Presign
	}
	h.in_valid = v.valid
	h.in_token = v.tok
	h.in_prior = v.prior
	h.in_host = host_s
	h.in_expiry = exp_s
	h.in_payload = pay_s
	h.orig_head = v.hid

	h.secret = make([]byte, SECRET_LEN)
	for i in 0 ..< len(h.secret) {
		h.secret[i] = 's'
	}
	h.creds = sigv4.Credentials {
		access_key_id     = ACCESS,
		secret_access_key = string(h.secret),
	}
	if v.tok {
		h.creds.session_token = TOKEN
	}

	switch h.op {
	case .Sign_Headers:
		add_header(h, "Range", "bytes=0-9")
		add_header(h, "X-Amz-Meta-A", " a  b ")
		if v.prior {
			add_header(
				h,
				"Authorization",
				"AWS4-HMAC-SHA256 Credential=OLD/20000101/us-east-1/s3/aws4_request, SignedHeaders=host, Signature=00",
			)
		}
		if host_s == "supplied" {
			add_header(h, "Host", "supplied.example:9000")
		}
		if !v.valid {
			add_header(h, "X-Bad", "v\r\nX-Evil: 1")
		}
		uri := "/dir/%7Ea/b?z=1&a=2&a=1"
		if host_s == "derived" {
			uri = "https://examplebucket.s3.amazonaws.com/dir/%7Ea/b?z=1&a=2&a=1"
		}
		h.req = sigv4.Request {
			method  = "PUT",
			uri     = uri,
			headers = h.hbuf[:h.hn],
		}
		switch pay_s {
		case "body":
			h.pay = sigv4.payload_body(transmute([]byte)string("payload"))
		case "digest":
			h.pay = sigv4.payload_exact_digest(PAYLOAD_DIGEST)
		case "unsigned":
			h.pay = sigv4.payload_unsigned()
		case "streaming":
			h.pay = sigv4.payload_streaming(7)
		}
	case .Presign:
		h.ep = sigv4.Endpoint{"https://s3.example.com:9000/base/", REGION, .Virtual_Host}
		h.bucket = "examplebucket" if v.valid else "Bad_Bucket"
		switch exp_s {
		case "valid":     h.expires = 900
		case "zero":      h.expires = 0
		case "too_large": h.expires = sigv4.MAX_PRESIGN_EXPIRES + 1
		}
	case .Unset:
		return reject("operation not set")
	}
	h.snap = h.hbuf
	return true
}

// run_call performs the real call with the given credentials and allocator.
run_call :: proc(
	h: ^Harness,
	creds: sigv4.Credentials,
	a: mem.Allocator,
	trace: ^sigv4.Trace,
) -> (
	head: sigv4.Signed_Head,
	url: string,
	err: sigv4.Error,
) {
	switch h.op {
	case .Sign_Headers:
		head, err = sigv4.sign_impl(h.req, creds, REGION, h.pay, T_UNIX, a, trace)
	case .Presign:
		url, err = sigv4.presign_impl(h.ep, creds, "GET", h.bucket, OBJECT_KEY, h.expires, T_UNIX, a, trace)
	case .Unset:
		err = .Invalid_Method
	}
	return
}

contains_fold :: proc(hay, needle: string) -> bool {
	lower, _ := strings.to_lower(hay, context.temp_allocator)
	return strings.contains(lower, needle)
}

head_has_auth :: proc(h: ^Harness) -> bool {
	return h.op == .Sign_Headers && sigv4.find_header(h.hbuf[:h.hn], "authorization")
}

trace_has_sig :: proc(h: ^Harness) -> bool {
	c := h.trace.canonical_request
	return contains_fold(c, "authorization") || contains_fold(c, "x-amz-signature")
}

in_canonical_or_later :: proc(h: ^Harness) -> bool {
	return h.phase == .Canonical || h.phase == .Signed || h.phase == .Returned
}

// canon_sig reports whether the candidate canonical bytes carry a signature:
// the caller's Authorization until it is stripped, and anything the real
// canonical request still mentions afterwards.
canon_sig :: proc(h: ^Harness) -> bool {
	if !in_canonical_or_later(h) {
		return false
	}
	return (head_has_auth(h) && !h.stripped) || trace_has_sig(h)
}

canon_token :: proc(h: ^Harness) -> bool {
	return in_canonical_or_later(h) && contains_fold(h.trace.canonical_request, "x-amz-security-token")
}

output_has_token :: proc(h: ^Harness) -> bool {
	for hd in h.head.headers {
		if sigv4.eq_fold(hd.name, "x-amz-security-token") {
			return true
		}
	}
	return len(h.url) > 0 && strings.contains(h.url, "X-Amz-Security-Token=")
}

result_text :: proc(h: ^Harness) -> string {
	if h.phase != .Returned {
		return "none"
	}
	if h.head.headers != nil {
		return "head"
	}
	if len(h.url) > 0 {
		return "url"
	}
	return "none"
}

head_unchanged :: proc(h: ^Harness) -> bool {
	return h.snap == h.hbuf
}

// digest_class is 0 on failure, 1 for a signature that does not depend on a
// token and 2 for one that does: the signature must change when the token is
// removed from an otherwise identical call.
digest_class :: proc(h: ^Harness) -> i64 {
	if len(h.trace.signature) != 64 {
		return 0
	}
	if !h.in_token {
		return 1
	}
	creds := h.creds
	creds.session_token = nil
	t2: sigv4.Trace
	head2, url2, err := run_call(h, creds, context.allocator, &t2)
	if err != .None {
		return 0
	}
	same := t2.signature == h.trace.signature
	sigv4.trace_destroy(&t2)
	if head2.headers != nil {
		sigv4.signed_head_destroy(&head2)
	}
	if len(url2) > 0 {
		sigv4.presigned_url_destroy(url2)
	}
	return 1 if same else 2
}

// fault_limit chooses which allocation fails for an abstract phase. The
// allocation that derives the signing key is the boundary: it is the only one
// of at least MARKER_MIN bytes, and the signature follows it.
//   validated  the very first allocation, before anything is canonicalized
//   canonical  the last allocation before key derivation (canonical request,
//              scope and string to sign already built)
//   signed     the first allocation after the signature (Authorization buffer
//              or URL assembly), then the result and trace clones follow
fault_limit :: proc(h: ^Harness) -> (limit: int, ok: bool) {
	k := h.ca.marker
	if h.n_alloc <= k || k < 3 {
		return 0, false
	}
	#partial switch h.phase {
	case .Validated: return 0, true
	case .Canonical: return k - 2, true
	case .Signed:    return k, true
	}
	return 0, false
}

// run_fault re-runs the call with the chosen allocation failing.
run_fault :: proc(h: ^Harness, limit: int) -> bool {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	ca := Count_Allocator {
		backing = mem.tracking_allocator(&track),
		limit   = limit,
	}
	a := mem.Allocator {
		procedure = count_proc,
		data      = &ca,
	}
	t: sigv4.Trace
	head, url, err := run_call(h, h.creds, a, &t)
	clean := err == .Allocation && ca.failed && head.headers == nil && url == "" &&
		t.canonical_request == "" && t.string_to_sign == "" && t.signature == ""
	if err == .None {
		if head.headers != nil {
			sigv4.signed_head_destroy(&head)
		}
		if len(url) > 0 {
			sigv4.presigned_url_destroy(url, a)
		}
		sigv4.trace_destroy(&t)
		return reject("call succeeded although an allocation failed")
	}
	if !clean {
		return reject("failed allocation did not give .Allocation with empty output")
	}
	if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 {
		return reject("failed allocation left live allocations or bad frees")
	}
	return true
}

do_validate :: proc(h: ^Harness, v: Action_Validate) -> bool {
	if h.phase != .Init {
		return reject("Validate outside init")
	}
	if !build_inputs(h, v) {
		return false
	}
	h.ca = Count_Allocator {
		backing = context.allocator,
		limit   = -1,
	}
	h.alloc = mem.Allocator {
		procedure = count_proc,
		data      = &h.ca,
	}
	head, url, err := run_call(h, h.creds, h.alloc, &h.trace)
	if err == .Allocation || err == .Overflow {
		return reject("unexpected allocation error without a limit")
	}
	h.head, h.url = head, url
	if err != .None {
		h.phase = .Rejected
		return true
	}
	if h.ca.marker == 0 || h.ca.marker_hits != 1 {
		return reject("key derivation allocation not found exactly once")
	}
	h.n_alloc = h.ca.count
	h.phase = .Validated
	return true
}

apply_init :: proc(h: ^Harness, a: Action) -> bool {
	if _, ok := a.(Action_Init); !ok {
		return false
	}
	reset_state(h, 0, false)
	return true
}

apply_step :: proc(h: ^Harness, a: Action) -> bool {
	switch act in a {
	case Action_Init:
		return false
	case Action_Validate:
		return do_validate(h, act)
	case Action_Canonicalize:
		if h.phase != .Validated {
			return reject("Canonicalize outside validated")
		}
		h.phase = .Canonical
	case Action_Strip_Auth:
		if h.phase != .Canonical || !head_has_auth(h) || h.stripped {
			return reject("StripAuth without a prior Authorization")
		}
		h.stripped = true
	case Action_Sign:
		if h.phase != .Canonical || canon_sig(h) {
			return reject("Sign outside canonical or with a signature in the canonical bytes")
		}
		h.digest = digest_class(h)
		if h.digest == 0 {
			return reject("no usable signature")
		}
		h.phase = .Signed
	case Action_Finish:
		if h.phase != .Signed {
			return reject("Finish outside signed")
		}
		h.phase = .Returned
		if result_text(h) == "none" {
			return reject("call produced neither head nor URL")
		}
	case Action_Compute_Fail:
		limit, ok := fault_limit(h)
		if !ok {
			return reject("ComputeFail outside validated, canonical or signed")
		}
		if !run_fault(h, limit) {
			return false
		}
		// The failed call produces nothing; drop the earlier successful run.
		if h.head.headers != nil {
			sigv4.signed_head_destroy(&h.head)
		}
		if len(h.url) > 0 {
			sigv4.presigned_url_destroy(h.url, h.alloc)
		}
		sigv4.trace_destroy(&h.trace)
		h.head, h.url, h.trace = {}, "", {}
		h.digest = 0
		h.stripped = false
		h.phase = .Rejected
	case Action_Reset:
		if h.phase != .Returned && h.phase != .Rejected {
			return reject("Reset outside returned or rejected")
		}
		tok := h.prev_tok
		if h.phase == .Returned {
			tok = output_has_token(h)
		}
		calls := h.calls
		if calls < MAX_CALLS {
			calls += 1
		}
		reset_state(h, calls, tok)
	case:
		return false
	}
	return true
}

compare :: proc(h: ^Harness, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	head_id := i64(0)
	if h.phase != .Init {
		head_id = h.orig_head if head_unchanged(h) else -1
	}
	orig := h.orig_head
	digest := h.digest if (h.phase == .Signed || h.phase == .Returned) else 0
	ok := q.check_field(diffs, "phase", e.phase, phase_text(h.phase))
	ok = q.check_field(diffs, "op", e.op, op_text(h.op)) && ok
	ok = q.check_field(diffs, "in_valid", e.in_valid, h.in_valid) && ok
	ok = q.check_field(diffs, "in_token", e.in_token, h.in_token) && ok
	ok = q.check_field(diffs, "in_host", e.in_host, h.in_host) && ok
	ok = q.check_field(diffs, "in_expiry", e.in_expiry, h.in_expiry) && ok
	ok = q.check_field(diffs, "in_prior_auth", e.in_prior_auth, h.in_prior) && ok
	ok = q.check_field(diffs, "in_payload", e.in_payload, h.in_payload) && ok
	ok = q.check_field(diffs, "head_id", e.head_id, head_id) && ok
	ok = q.check_field(diffs, "orig_head", e.orig_head, orig) && ok
	ok = q.check_field(diffs, "canon_token", e.canon_token, canon_token(h)) && ok
	ok = q.check_field(diffs, "canon_has_signature", e.canon_has_signature, canon_sig(h)) && ok
	ok = q.check_field(diffs, "digest", e.digest, digest) && ok
	ok = q.check_field(diffs, "result", e.result, result_text(h)) && ok
	ok = q.check_field(diffs, "out_token", e.out_token, h.phase == .Returned && output_has_token(h)) && ok
	ok = q.check_field(diffs, "calls", e.calls, h.calls) && ok
	ok = q.check_field(diffs, "prev_returned_token", e.prev_returned_token, h.prev_tok) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	switch _ in a {
	case Action_Init:         return "Init"
	case Action_Validate:     return "Validate"
	case Action_Canonicalize: return "Canonicalize"
	case Action_Strip_Auth:   return "StripAuth"
	case Action_Compute_Fail: return "ComputeFail"
	case Action_Sign:         return "Sign"
	case Action_Finish:       return "Finish"
	case Action_Reset:        return "Reset"
	}
	return "?"
}

cleanup :: proc(h: ^Harness) {
	release(h)
}

main :: proc() {
	driver := q.Driver(Harness, Expected, Action) {
		name            = "sigv4",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
	os.exit(q.run_cli(driver))
}
