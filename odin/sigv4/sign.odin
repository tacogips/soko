package sigv4

import "core:mem"
import "core:strings"

eq_fold :: proc(a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		x, y := a[i], b[i]
		if x >= 'A' && x <= 'Z' {
			x += 32
		}
		if y >= 'A' && y <= 'Z' {
			y += 32
		}
		if x != y {
			return false
		}
	}
	return true
}

find_header :: proc(headers: []Header, name: string) -> bool {
	for h in headers {
		if eq_fold(h.name, name) {
			return true
		}
	}
	return false
}

remove_header :: proc(headers: ^[dynamic]Header, name: string) {
	i := 0
	for i < len(headers^) {
		if eq_fold(headers^[i].name, name) {
			ordered_remove(headers, i)
		} else {
			i += 1
		}
	}
}

// set_header removes every case variant of name, then appends one field.
set_header :: proc(headers: ^[dynamic]Header, name, value: string) -> bool {
	remove_header(headers, name)
	_, e := append(headers, Header{name = name, value = value})
	return e == nil
}

// put_collapsed appends v with leading and trailing SP/HTAB removed and each
// interior run of SP/HTAB replaced by one space.
put_collapsed :: proc(b: ^Buf, v: string) {
	pending := false
	started := false
	for i in 0 ..< len(v) {
		c := v[i]
		if c == ' ' || c == '\t' {
			if started {
				pending = true
			}
			continue
		}
		if pending {
			buf_put_byte(b, ' ')
			pending = false
		}
		buf_put_byte(b, c)
		started = true
	}
}

string_less :: proc(a, b: string) -> bool {
	return a < b
}

// canonical_request_into writes the canonical request. `names` must be unique,
// lowercase and sorted. Layout: method, path, query, header block (each line
// ends in LF), semicolon-joined names and payload, joined by LF with no final
// LF.
canonical_request_into :: proc(
	out: ^Buf,
	method: string,
	path: string,
	query: string,
	omit_signature: bool,
	headers: []Header,
	names: []string,
	payload: string,
	allocator: mem.Allocator,
) -> Error {
	buf_put_string(out, method)
	buf_put_byte(out, '\n')
	if e := canonical_path_into(out, path, allocator); e != .None {
		return e
	}
	buf_put_byte(out, '\n')
	if e := canonical_query_into(out, query, omit_signature, allocator); e != .None {
		return e
	}
	buf_put_byte(out, '\n')
	for name in names {
		buf_put_string(out, name)
		buf_put_byte(out, ':')
		first := true
		for h in headers {
			if eq_fold(h.name, name) {
				if !first {
					buf_put_byte(out, ',')
				}
				first = false
				put_collapsed(out, h.value)
			}
		}
		buf_put_byte(out, '\n')
	}
	buf_put_byte(out, '\n')
	for name, i in names {
		if i > 0 {
			buf_put_byte(out, ';')
		}
		buf_put_string(out, name)
	}
	buf_put_byte(out, '\n')
	buf_put_string(out, payload)
	return out.err
}

// string_to_sign_into writes the four-line string to sign.
string_to_sign_into :: proc(out: ^Buf, timestamp, scope: string, canonical: []byte) {
	d := sha256(canonical)
	hex := digest_hex(d)
	buf_put_string(out, ALGORITHM)
	buf_put_byte(out, '\n')
	buf_put_string(out, timestamp)
	buf_put_byte(out, '\n')
	buf_put_string(out, scope)
	buf_put_byte(out, '\n')
	buf_put(out, hex[:])
}

trace_destroy :: proc(t: ^Trace) {
	delete(t.canonical_request, t.allocator)
	delete(t.string_to_sign, t.allocator)
	delete(t.signature, t.allocator)
	t^ = {}
}

fill_trace :: proc(t: ^Trace, canonical, sts, signature: string, allocator: mem.Allocator) -> Error {
	c, e1 := strings.clone(canonical, allocator)
	s, e2 := strings.clone(sts, allocator)
	g, e3 := strings.clone(signature, allocator)
	if e1 != nil || e2 != nil || e3 != nil {
		if e1 == nil {delete(c, allocator)}
		if e2 == nil {delete(s, allocator)}
		if e3 == nil {delete(g, allocator)}
		return .Allocation
	}
	t^ = Trace {
		canonical_request = c,
		string_to_sign    = s,
		signature         = g,
		allocator         = allocator,
	}
	return .None
}

// signed_head_destroy releases a head returned by sign_request.
signed_head_destroy :: proc(h: ^Signed_Head) {
	for hd in h.headers {
		delete(hd.name, h.allocator)
		delete(hd.value, h.allocator)
	}
	delete(h.headers, h.allocator)
	h^ = {}
}

clone_headers :: proc(src: []Header, allocator: mem.Allocator) -> (out: Signed_Head, err: Error) {
	hs, e := make([]Header, len(src), allocator)
	if e != nil {
		return {}, .Allocation
	}
	for h, i in src {
		n, e1 := strings.clone(h.name, allocator)
		v, e2 := strings.clone(h.value, allocator)
		if e1 != nil || e2 != nil {
			if e1 == nil {delete(n, allocator)}
			if e2 == nil {delete(v, allocator)}
			for j in 0 ..< i {
				delete(hs[j].name, allocator)
				delete(hs[j].value, allocator)
			}
			delete(hs, allocator)
			return {}, .Allocation
		}
		hs[i] = Header {
			name  = n,
			value = v,
		}
	}
	return Signed_Head{headers = hs, allocator = allocator}, .None
}

// sign_request signs a request head and returns the complete owned header list
// in wire order. The input is never modified. Build each attempt from a fresh
// unsigned head and a fresh injected clock value.
//
// Prior x-amz-date, x-amz-content-sha256, x-amz-security-token (when a token is
// supplied), x-amz-decoded-content-length (streaming) and every Authorization
// field are replaced. Host is taken from the headers or the URI authority.
sign_request :: proc(
	req: Request,
	creds: Credentials,
	region: string,
	payload: Payload,
	unix_seconds: i64,
	allocator := context.allocator,
) -> (
	head: Signed_Head,
	err: Error,
) {
	return sign_impl(req, creds, region, payload, unix_seconds, allocator, nil)
}

sign_impl :: proc(
	req: Request,
	creds: Credentials,
	region: string,
	payload: Payload,
	unix_seconds: i64,
	allocator: mem.Allocator,
	trace: ^Trace,
) -> (
	head: Signed_Head,
	err: Error,
) {
	// Validate every caller-controlled byte before anything is replaced.
	if !is_token(req.method) {
		return {}, .Invalid_Method
	}
	if e := validate_headers(req.headers); e != .None {
		return {}, e
	}
	if e := validate_credentials(creds); e != .None {
		return {}, e
	}
	if e := validate_region(region); e != .None {
		return {}, e
	}
	if payload.kind == .Exact_Digest && !valid_digest_hex(payload.digest) {
		return {}, .Invalid_Payload_Digest
	}

	ts, terr := format_timestamp(unix_seconds)
	if terr != .None {
		return {}, terr
	}
	timestamp := string(ts[:])
	day := timestamp[:8]

	parts, perr := parse_uri(req.uri)
	if perr != .None {
		return {}, perr
	}

	body_hex: [64]byte
	payload_value: string
	switch payload.kind {
	case .Body:
		d := sha256(payload.body)
		hex_lower(d[:], body_hex[:])
		payload_value = string(body_hex[:])
	case .Exact_Digest:
		payload_value = payload.digest
	case .Unsigned:
		payload_value = UNSIGNED_PAYLOAD
	case .Streaming:
		payload_value = STREAMING_PAYLOAD
	}

	// Working copy of the field list; strings stay borrowed until the final clone.
	work, werr := make([dynamic]Header, 0, len(req.headers) + 8, allocator)
	if werr != nil {
		return {}, .Allocation
	}
	defer delete(work)
	for h in req.headers {
		if _, e := append(&work, h); e != nil {
			return {}, .Allocation
		}
	}

	len_buf: [20]byte
	ok := set_header(&work, "x-amz-date", timestamp)
	ok = ok && set_header(&work, "x-amz-content-sha256", payload_value)
	if tok, has := creds.session_token.?; has {
		ok = ok && set_header(&work, "x-amz-security-token", tok)
	}
	if payload.kind == .Streaming {
		ok = ok && set_header(&work, "x-amz-decoded-content-length", u64_decimal(payload.content_len, &len_buf))
	}
	if !ok {
		return {}, .Allocation
	}
	if !find_header(work[:], "host") {
		if !parts.absolute {
			return {}, .Missing_Host
		}
		if !set_header(&work, "host", parts.authority) {
			return {}, .Allocation
		}
	}
	remove_header(&work, "authorization")

	// Signed names: all remaining names, lowercase, unique, ASCII sorted.
	lowered, lower_err := make([dynamic]string, 0, len(work), allocator)
	if lower_err != nil {return {}, .Allocation}
	defer {
		for s in lowered {
			delete(s, allocator)
		}
		delete(lowered)
	}
	for h in work {
		l, e := strings.to_lower(h.name, allocator)
		if e != nil {
			return {}, .Allocation
		}
		if _, e2 := append(&lowered, l); e2 != nil {
			delete(l, allocator)
			return {}, .Allocation
		}
	}
	if e := merge_sort(lowered[:], string_less, allocator); e != .None {
		return {}, e
	}
	names, names_err := make([dynamic]string, 0, len(lowered), allocator)
	if names_err != nil {return {}, .Allocation}
	defer delete(names)
	for s, i in lowered {
		if i > 0 && s == lowered[i - 1] {
			continue
		}
		if _, e := append(&names, s); e != nil {
			return {}, .Allocation
		}
	}

	canonical: Buf
	buf_init(&canonical, allocator)
	defer buf_destroy(&canonical)
	if canonical.err != .None {
		return {}, canonical.err
	}
	if e := canonical_request_into(
		&canonical,
		req.method,
		parts.path,
		parts.query,
		false,
		work[:],
		names[:],
		payload_value,
		allocator,
	); e != .None {
		return {}, e
	}

	scope: Buf
	buf_init(&scope, allocator)
	defer buf_destroy(&scope)
	if scope.err != .None {
		return {}, scope.err
	}
	buf_put_string(&scope, day)
	buf_put_byte(&scope, '/')
	buf_put_string(&scope, region)
	buf_put_string(&scope, "/" + SERVICE + "/aws4_request")
	if scope.err != .None {
		return {}, scope.err
	}

	sts: Buf
	buf_init(&sts, allocator)
	defer buf_destroy(&sts)
	if sts.err != .None {
		return {}, sts.err
	}
	string_to_sign_into(&sts, timestamp, buf_string(&scope), canonical.data[:])
	if sts.err != .None {
		return {}, sts.err
	}

	key, kerr := derive_signing_key(creds.secret_access_key, day, region, SERVICE, allocator)
	if kerr != .None {
		return {}, kerr
	}
	sig := hmac_sha256(key[:], sts.data[:])
	mem.zero_explicit(&key, size_of(key))
	sig_hex := digest_hex(sig)

	auth: Buf
	buf_init(&auth, allocator)
	defer buf_destroy(&auth)
	if auth.err != .None {
		return {}, auth.err
	}
	buf_put_string(&auth, ALGORITHM + " Credential=")
	buf_put_string(&auth, creds.access_key_id)
	buf_put_byte(&auth, '/')
	buf_put_string(&auth, buf_string(&scope))
	buf_put_string(&auth, ", SignedHeaders=")
	for n, i in names {
		if i > 0 {
			buf_put_byte(&auth, ';')
		}
		buf_put_string(&auth, n)
	}
	buf_put_string(&auth, ", Signature=")
	buf_put(&auth, sig_hex[:])
	if auth.err != .None {
		return {}, auth.err
	}
	if !set_header(&work, "authorization", buf_string(&auth)) {
		return {}, .Allocation
	}

	result, cerr := clone_headers(work[:], allocator)
	if cerr != .None {
		return {}, cerr
	}
	if trace != nil {
		if e := fill_trace(trace, buf_string(&canonical), buf_string(&sts), string(sig_hex[:]), allocator);
		   e != .None {
			signed_head_destroy(&result)
			return {}, e
		}
	}
	return result, .None
}
