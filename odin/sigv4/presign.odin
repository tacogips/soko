package sigv4

import "core:mem"
import "core:strings"

// presign_url returns an owned presigned URL for method on bucket/key. Only
// the host header is signed, with UNSIGNED-PAYLOAD. Release it with
// presigned_url_destroy using the same allocator.
//
// The endpoint must be http(s) with a valid authority and no userinfo, query or
// fragment. Trailing slashes are trimmed from the endpoint path only. Path style
// appends /bucket/key; virtual hosting prefixes the authority with `bucket.`.
// expires_secs must be within 1..604800.
presign_url :: proc(
	endpoint: Endpoint,
	creds: Credentials,
	method: string,
	bucket: string,
	key: string,
	expires_secs: u64,
	unix_seconds: i64,
	allocator := context.allocator,
) -> (
	url: string,
	err: Error,
) {
	return presign_impl(endpoint, creds, method, bucket, key, expires_secs, unix_seconds, allocator, nil)
}

presigned_url_destroy :: proc(url: string, allocator := context.allocator) {
	delete(url, allocator)
}

first_error :: proc(bufs: ..^Buf) -> Error {
	for b in bufs {
		if b.err != .None {
			return b.err
		}
	}
	return .None
}

put_pair :: proc(b: ^Buf, first: ^bool, name, value: string) {
	if !first^ {
		buf_put_byte(b, '&')
	}
	first^ = false
	encode_into(b, bytes_of(name), false)
	buf_put_byte(b, '=')
	encode_into(b, bytes_of(value), false)
}

presign_impl :: proc(
	endpoint: Endpoint,
	creds: Credentials,
	method: string,
	bucket: string,
	key: string,
	expires_secs: u64,
	unix_seconds: i64,
	allocator: mem.Allocator,
	trace: ^Trace,
) -> (
	url: string,
	err: Error,
) {
	if !is_token(method) {
		return "", .Invalid_Method
	}
	if e := validate_credentials(creds); e != .None {
		return "", e
	}
	if e := validate_region(endpoint.region); e != .None {
		return "", e
	}
	parts, perr := parse_uri(endpoint.url)
	if perr != .None || !parts.absolute || parts.has_query {
		return "", .Invalid_Endpoint
	}
	is_http := eq_fold(parts.scheme, "http")
	if !is_http && !eq_fold(parts.scheme, "https") {
		return "", .Invalid_Endpoint
	}
	if !valid_bucket(bucket) {
		return "", .Invalid_Bucket
	}
	if !valid_object_key(key) {
		return "", .Invalid_Key
	}
	if expires_secs < 1 || expires_secs > MAX_PRESIGN_EXPIRES {
		return "", .Invalid_Expiry
	}
	ts, terr := format_timestamp(unix_seconds)
	if terr != .None {
		return "", terr
	}
	timestamp := string(ts[:])
	day := timestamp[:8]

	// Trim trailing slashes from the endpoint path only.
	base := parts.path
	for len(base) > 0 && base[len(base) - 1] == '/' {
		base = base[:len(base) - 1]
	}

	scheme_lower: string
	if is_http {
		scheme_lower = "http"
	} else {
		scheme_lower = "https"
	}

	host: Buf
	buf_init(&host, allocator)
	defer buf_destroy(&host)
	path: Buf
	buf_init(&path, allocator)
	defer buf_destroy(&path)
	query: Buf
	buf_init(&query, allocator)
	defer buf_destroy(&query)
	scope: Buf
	buf_init(&scope, allocator)
	defer buf_destroy(&scope)
	if e := first_error(&host, &path, &query, &scope); e != .None {
		return "", e
	}

	if endpoint.addressing == .Virtual_Host {
		buf_put_string(&host, bucket)
		buf_put_byte(&host, '.')
	}
	buf_put_string(&host, parts.authority)
	if host.err != .None {return "", host.err}
	// Prefixing a bucket can exceed DNS bounds or invalidate an IP literal.
	if !valid_authority(buf_string(&host)) {return "", .Invalid_Authority}

	buf_put_string(&path, base)
	buf_put_byte(&path, '/')
	if endpoint.addressing == .Path_Style {
		buf_put_string(&path, bucket)
		buf_put_byte(&path, '/')
	}
	encode_into(&path, bytes_of(key), true)

	buf_put_string(&scope, day)
	buf_put_byte(&scope, '/')
	buf_put_string(&scope, endpoint.region)
	buf_put_string(&scope, "/" + SERVICE + "/aws4_request")

	credential: Buf
	buf_init(&credential, allocator)
	defer buf_destroy(&credential)
	if credential.err != .None {
		return "", credential.err
	}
	buf_put_string(&credential, creds.access_key_id)
	buf_put_byte(&credential, '/')
	buf_put_string(&credential, buf_string(&scope))

	exp_buf: [20]byte
	first := true
	put_pair(&query, &first, "X-Amz-Algorithm", ALGORITHM)
	put_pair(&query, &first, "X-Amz-Credential", buf_string(&credential))
	put_pair(&query, &first, "X-Amz-Date", timestamp)
	put_pair(&query, &first, "X-Amz-Expires", u64_decimal(expires_secs, &exp_buf))
	put_pair(&query, &first, "X-Amz-SignedHeaders", "host")
	if tok, has := creds.session_token.?; has {
		put_pair(&query, &first, "X-Amz-Security-Token", tok)
	}
	if e := first_error(&host, &path, &query, &scope, &credential); e != .None {
		return "", e
	}

	headers := [1]Header{{name = "host", value = buf_string(&host)}}
	names := [1]string{"host"}
	canonical: Buf
	buf_init(&canonical, allocator)
	defer buf_destroy(&canonical)
	if canonical.err != .None {
		return "", canonical.err
	}
	if e := canonical_request_into(
		&canonical,
		method,
		buf_string(&path),
		buf_string(&query),
		true,
		headers[:],
		names[:],
		UNSIGNED_PAYLOAD,
		allocator,
	); e != .None {
		return "", e
	}

	sts: Buf
	buf_init(&sts, allocator)
	defer buf_destroy(&sts)
	if sts.err != .None {
		return "", sts.err
	}
	string_to_sign_into(&sts, timestamp, buf_string(&scope), canonical.data[:])
	if sts.err != .None {
		return "", sts.err
	}

	skey, kerr := derive_signing_key(creds.secret_access_key, day, endpoint.region, SERVICE, allocator)
	if kerr != .None {
		return "", kerr
	}
	sig := hmac_sha256(skey[:], sts.data[:])
	mem.zero_explicit(&skey, size_of(skey))
	sig_hex := digest_hex(sig)

	out: Buf
	buf_init(&out, allocator)
	defer buf_destroy(&out)
	if out.err != .None {
		return "", out.err
	}
	buf_put_string(&out, scheme_lower)
	buf_put_string(&out, "://")
	buf_put_string(&out, buf_string(&host))
	buf_put_string(&out, buf_string(&path))
	buf_put_byte(&out, '?')
	buf_put_string(&out, buf_string(&query))
	buf_put_string(&out, "&X-Amz-Signature=")
	buf_put(&out, sig_hex[:])
	if out.err != .None {
		return "", out.err
	}

	result, e := strings.clone(buf_string(&out), allocator)
	if e != nil {
		return "", .Allocation
	}
	if trace != nil {
		if te := fill_trace(trace, buf_string(&canonical), buf_string(&sts), string(sig_hex[:]), allocator);
		   te != .None {
			delete(result, allocator)
			return "", te
		}
	}
	return result, .None
}
