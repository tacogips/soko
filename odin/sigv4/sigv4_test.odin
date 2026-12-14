package sigv4

import "core:testing"

// Public example credentials only. These are AWS documentation values.
ACCESS_ID :: "AKIAIOSFODNN7EXAMPLE"
SECRET :: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
T_2013_05_24 :: i64(1_369_353_600) // 20130524T000000Z
EMPTY_SHA :: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

test_creds :: proc(token: Maybe(string) = nil) -> Credentials {
	return Credentials{access_key_id = ACCESS_ID, secret_access_key = SECRET, session_token = token}
}

header_values :: proc(h: Signed_Head, name: string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 2, allocator)
	for x in h.headers {
		if eq_fold(x.name, name) {
			append(&out, x.value)
		}
	}
	return out[:]
}

one_header :: proc(t: ^testing.T, h: Signed_Head, name: string) -> string {
	vs := header_values(h, name)
	testing.expect_value(t, len(vs), 1)
	if len(vs) != 1 {
		return ""
	}
	return vs[0]
}

get_fixture_request :: proc(range_header: []Header) -> Request {
	return Request {
		method = "GET",
		uri = "https://examplebucket.s3.amazonaws.com/test.txt",
		headers = range_header,
	}
}

// ---------------------------------------------------------------------------
// Primitives

@(test)
test_sha256_vectors :: proc(t: ^testing.T) {
	h := digest_hex(sha256(nil))
	testing.expect_value(t, string(h[:]), EMPTY_SHA)
	h = digest_hex(sha256(bytes_of("abc")))
	testing.expect_value(t, string(h[:]), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
	zero := [1]byte{0}
	h = digest_hex(sha256(zero[:]))
	testing.expect_value(t, string(h[:]), "6e340b9cffb37a989ca544e6bb780a2c78901d3fb33738768511a30617afa01d")
}

@(test)
test_hmac_rfc4231 :: proc(t: ^testing.T) {
	h := digest_hex(hmac_sha256(bytes_of("Jefe"), bytes_of("what do ya want for nothing?")))
	testing.expect_value(t, string(h[:]), "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843")

	long_key: [131]byte
	for i in 0 ..< len(long_key) {
		long_key[i] = 0xaa
	}
	h = digest_hex(
		hmac_sha256(long_key[:], bytes_of("Test Using Larger Than Block-Size Key - Hash Key First")),
	)
	testing.expect_value(t, string(h[:]), "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54")
}

@(test)
test_timestamp :: proc(t: ^testing.T) {
	cases := [?]struct {
		secs: i64,
		want: string,
	} {
		{0, "19700101T000000Z"},
		{-1, "19691231T235959Z"},
		{T_2013_05_24, "20130524T000000Z"},
		{1_709_251_199, "20240229T235959Z"}, // leap day
		{1_709_251_200, "20240301T000000Z"}, // crosses UTC midnight
		{MIN_UNIX_SECONDS, "00000101T000000Z"},
		{MAX_UNIX_SECONDS, "99991231T235959Z"},
	}
	for c in cases {
		ts, err := format_timestamp(c.secs)
		testing.expect_value(t, err, Error.None)
		testing.expect_value(t, string(ts[:]), c.want)
	}
	for bad in ([?]i64{MAX_UNIX_SECONDS + 1, MIN_UNIX_SECONDS - 1, min(i64), max(i64)}) {
		_, err := format_timestamp(bad)
		testing.expect_value(t, err, Error.Invalid_Time)
	}
}

@(test)
test_u64_decimal :: proc(t: ^testing.T) {
	buf: [20]byte
	testing.expect_value(t, u64_decimal(0, &buf), "0")
	testing.expect_value(t, u64_decimal(max(u64), &buf), "18446744073709551615")
}

// ---------------------------------------------------------------------------
// Encoding

@(test)
test_encode_exhaustive_single_bytes :: proc(t: ^testing.T) {
	for slash in ([?]bool{false, true}) {
		for v in 0 ..< 256 {
			src := [1]byte{byte(v)}
			enc, err := encode_bytes(src[:], slash, context.allocator)
			testing.expect_value(t, err, Error.None)
			defer delete(enc)
			n, lerr := encoded_len(src[:], slash)
			testing.expect_value(t, lerr, Error.None)
			testing.expect_value(t, n, len(enc))
			testing.expect(t, len(enc) <= 3)

			dec: Buf
			buf_init(&dec, context.allocator)
			defer buf_destroy(&dec)
			testing.expect_value(t, decode_into(&dec, enc), Error.None)
			testing.expect_value(t, len(dec.data), 1)
			testing.expect_value(t, dec.data[0], byte(v))

			unreserved := (v >= 'a' && v <= 'z') || (v >= 'A' && v <= 'Z') || (v >= '0' && v <= '9') || v == '-' || v == '.' || v == '_' || v == '~'
			literal := unreserved || (slash && v == '/')
			testing.expect_value(t, len(enc) == 1, literal)
		}
	}
}

canonical_path_string :: proc(path: string) -> (string, Error) {
	b: Buf
	buf_init(&b, context.allocator)
	defer buf_destroy(&b)
	if e := canonical_path_into(&b, path, context.allocator); e != .None {
		return "", e
	}
	s := make([]byte, len(b.data), context.temp_allocator)
	copy(s, b.data[:])
	return string(s), .None
}

canonical_query_string :: proc(q: string, omit: bool) -> (string, Error) {
	b: Buf
	buf_init(&b, context.allocator)
	defer buf_destroy(&b)
	if e := canonical_query_into(&b, q, omit, context.allocator); e != .None {
		return "", e
	}
	s := make([]byte, len(b.data), context.temp_allocator)
	copy(s, b.data[:])
	return string(s), .None
}

@(test)
test_canonical_path :: proc(t: ^testing.T) {
	cases := [?]struct {
		in_, want: string,
	} {
		{"", "/"},
		{"/", "/"},
		{"//./../%2f/%7e//", "//./../%2F/~//"},
		{"/a%2fb", "/a%2Fb"},
		{"/a/b/", "/a/b/"},
		{"/%E1%88%B4", "/%E1%88%B4"},
		{"/a+b", "/a%2Bb"},
	}
	for c in cases {
		got, err := canonical_path_string(c.in_)
		testing.expect_value(t, err, Error.None)
		testing.expect_value(t, got, c.want)
	}
	for bad in ([?]string{"/%", "/%A", "/%GG", "/a%zz/b", "/%4"}) {
		_, err := canonical_path_string(bad)
		testing.expect_value(t, err, Error.Invalid_Escape)
	}
}

@(test)
test_raw_key_encoding :: proc(t: ^testing.T) {
	enc, err := encode_bytes(bytes_of("/é/雪/"), true, context.allocator)
	testing.expect_value(t, err, Error.None)
	defer delete(enc)
	testing.expect_value(t, string(enc), "/%C3%A9/%E9%9B%AA/")

	// A raw key is data, not an escaped path: the percent sign is encoded.
	enc2, _ := encode_bytes(bytes_of("a%2Fb"), true, context.allocator)
	defer delete(enc2)
	testing.expect_value(t, string(enc2), "a%252Fb")

	// Composed and decomposed forms stay distinct.
	composed, _ := encode_bytes(bytes_of("é"), true, context.allocator)
	defer delete(composed)
	decomposed, _ := encode_bytes(bytes_of("é"), true, context.allocator)
	defer delete(decomposed)
	testing.expect_value(t, string(composed), "%C3%A9")
	testing.expect_value(t, string(decomposed), "e%CC%81")
}

@(test)
test_canonical_query :: proc(t: ^testing.T) {
	got, err := canonical_query_string("b&x=+&a=2&&a=1&a=1&x=/&=z&y=a=b", false)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, got, "=z&a=1&a=1&a=2&b=&x=%2B&x=%2F&y=a%3Db")

	got, err = canonical_query_string("", false)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, got, "")

	// Only presigning drops the exact canonical signature name.
	q := "X-Amz-Signature=abc&b=1&%58-Amz-Signature=def&x-amz-signature=lower"
	got, err = canonical_query_string(q, true)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, got, "b=1&x-amz-signature=lower")
	got, err = canonical_query_string(q, false)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, got, "X-Amz-Signature=abc&X-Amz-Signature=def&b=1&x-amz-signature=lower")

	for bad in ([?]string{"a=%", "%A=1", "a=%GG", "k=%2"}) {
		_, e := canonical_query_string(bad, false)
		testing.expect_value(t, e, Error.Invalid_Escape)
		_, e = canonical_query_string(bad, true)
		testing.expect_value(t, e, Error.Invalid_Escape)
	}
}

// ---------------------------------------------------------------------------
// Golden AWS fixtures (independently computed offline; see design.md)

@(test)
test_golden_get_object :: proc(t: ^testing.T) {
	headers := [?]Header{{"Range", "bytes=0-9"}}
	req := get_fixture_request(headers[:])
	trace: Trace
	head, err := sign_impl(req, test_creds(), "us-east-1", payload_body(nil), T_2013_05_24, context.allocator, &trace)
	testing.expect_value(t, err, Error.None)
	defer signed_head_destroy(&head)
	defer trace_destroy(&trace)

	want_canonical :=
		"GET\n/test.txt\n\nhost:examplebucket.s3.amazonaws.com\nrange:bytes=0-9\n" +
		"x-amz-content-sha256:" + EMPTY_SHA + "\nx-amz-date:20130524T000000Z\n\n" +
		"host;range;x-amz-content-sha256;x-amz-date\n" + EMPTY_SHA
	testing.expect_value(t, trace.canonical_request, want_canonical)
	testing.expect_value(
		t,
		trace.string_to_sign,
		"AWS4-HMAC-SHA256\n20130524T000000Z\n20130524/us-east-1/s3/aws4_request\n" +
		"7344ae5b7ee6c3e7e6b0fe0640412a37625d1fbfff95c48bbb2dc43964946972",
	)
	want_sig :: "f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"
	testing.expect_value(t, trace.signature, want_sig)

	testing.expect_value(
		t,
		one_header(t, head, "authorization"),
		"AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, " +
		"SignedHeaders=host;range;x-amz-content-sha256;x-amz-date, Signature=" + want_sig,
	)
	testing.expect_value(t, one_header(t, head, "x-amz-date"), "20130524T000000Z")
	testing.expect_value(t, one_header(t, head, "x-amz-content-sha256"), EMPTY_SHA)
	testing.expect_value(t, one_header(t, head, "host"), "examplebucket.s3.amazonaws.com")

	// Wire order matches the Rust implementation: caller fields, then each
	// replaced field in the order it was set, then Authorization.
	order := [?]string{"Range", "x-amz-date", "x-amz-content-sha256", "host", "authorization"}
	testing.expect_value(t, len(head.headers), len(order))
	for name, i in order {
		if i < len(head.headers) {
			testing.expect_value(t, head.headers[i].name, name)
		}
	}
	// The input is never mutated.
	testing.expect_value(t, len(req.headers), 1)
	testing.expect_value(t, req.headers[0].value, "bytes=0-9")
}

presign_fixture_endpoint :: proc() -> Endpoint {
	return Endpoint{url = "https://s3.amazonaws.com", region = "us-east-1", addressing = .Virtual_Host}
}

@(test)
test_golden_presign :: proc(t: ^testing.T) {
	trace: Trace
	url, err := presign_impl(
		presign_fixture_endpoint(),
		test_creds(),
		"GET",
		"examplebucket",
		"test.txt",
		86400,
		T_2013_05_24,
		context.allocator,
		&trace,
	)
	testing.expect_value(t, err, Error.None)
	defer presigned_url_destroy(url)
	defer trace_destroy(&trace)

	sig :: "aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404"
	testing.expect_value(t, trace.signature, sig)
	h := digest_hex(sha256(bytes_of(trace.canonical_request)))
	testing.expect_value(t, string(h[:]), "3bfa292879f6447bbcda7001decf97f4a54dc650c8942174ae0a9121cf58ad04")
	testing.expect_value(
		t,
		trace.canonical_request,
		"GET\n/test.txt\n" +
		"X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=AKIAIOSFODNN7EXAMPLE%2F20130524%2Fus-east-1%2Fs3%2Faws4_request" +
		"&X-Amz-Date=20130524T000000Z&X-Amz-Expires=86400&X-Amz-SignedHeaders=host\n" +
		"host:examplebucket.s3.amazonaws.com\n\nhost\nUNSIGNED-PAYLOAD",
	)
	testing.expect_value(
		t,
		url,
		"https://examplebucket.s3.amazonaws.com/test.txt?X-Amz-Algorithm=AWS4-HMAC-SHA256" +
		"&X-Amz-Credential=AKIAIOSFODNN7EXAMPLE%2F20130524%2Fus-east-1%2Fs3%2Faws4_request" +
		"&X-Amz-Date=20130524T000000Z&X-Amz-Expires=86400&X-Amz-SignedHeaders=host&X-Amz-Signature=" + sig,
	)
}

@(test)
test_golden_presign_sts :: proc(t: ^testing.T) {
	trace: Trace
	url, err := presign_impl(
		presign_fixture_endpoint(),
		test_creds("a+/="),
		"GET",
		"examplebucket",
		"test.txt",
		86400,
		T_2013_05_24,
		context.allocator,
		&trace,
	)
	testing.expect_value(t, err, Error.None)
	defer presigned_url_destroy(url)
	defer trace_destroy(&trace)

	h := digest_hex(sha256(bytes_of(trace.canonical_request)))
	testing.expect_value(t, string(h[:]), "aa11a9265762777ad4a80ce1d1b9c83d0c26eda18c186938dd250ae11fc41575")
	sig :: "b74688aa12efa9297f2e76f1b472d8c2d139329134257c80a49a44aabbbea070"
	testing.expect_value(t, trace.signature, sig)
	// Token follows SignedHeaders in the URL but sorts before it in the hash.
	testing.expect_value(
		t,
		url,
		"https://examplebucket.s3.amazonaws.com/test.txt?X-Amz-Algorithm=AWS4-HMAC-SHA256" +
		"&X-Amz-Credential=AKIAIOSFODNN7EXAMPLE%2F20130524%2Fus-east-1%2Fs3%2Faws4_request" +
		"&X-Amz-Date=20130524T000000Z&X-Amz-Expires=86400&X-Amz-SignedHeaders=host" +
		"&X-Amz-Security-Token=a%2B%2F%3D&X-Amz-Signature=" + sig,
	)
}

// Helper-level aws-c-auth vectors (service "service", no content hash header).
@(test)
test_aws_c_auth_utf8_and_token_vectors :: proc(t: ^testing.T) {
	token := "6e86291e8372ff2a2260956d9b8aae1d763fbf315fa00fa31553b73ebf194267"
	secret := "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
	cases := [?]struct {
		path:  string,
		token: string,
		hash:  string,
		sig:   string,
	} {
		{
			"/%E1%88%B4",
			"",
			"2a0a97d02205e45ce2e994789806b19270cfbbb0921b278ccf58f5249ac42102",
			"8318018e0b0f223aa2bbf98705b62bb787dc9c0e678f255a891fd03141be5d85",
		},
		{
			"/",
			token,
			"067b36aa60031588cea4a4cde1f21215227a047690c72247f1d70b32fbbfad2b",
			"07ec1639c89043aa0e3e2de82b96708f198cceab042d4a97044c66dd9f74e7f8",
		},
	}
	for c in cases {
		headers: [dynamic]Header
		defer delete(headers)
		append(&headers, Header{"host", "example.amazonaws.com"})
		append(&headers, Header{"x-amz-date", "20150830T123600Z"})
		names: [dynamic]string
		defer delete(names)
		append(&names, "host")
		append(&names, "x-amz-date")
		if len(c.token) > 0 {
			append(&headers, Header{"x-amz-security-token", c.token})
			append(&names, "x-amz-security-token")
		}
		cr: Buf
		buf_init(&cr, context.allocator)
		defer buf_destroy(&cr)
		err := canonical_request_into(&cr, "GET", c.path, "", false, headers[:], names[:], EMPTY_SHA, context.allocator)
		testing.expect_value(t, err, Error.None)
		h := digest_hex(sha256(cr.data[:]))
		testing.expect_value(t, string(h[:]), c.hash)

		scope := "20150830/us-east-1/service/aws4_request"
		sts: Buf
		buf_init(&sts, context.allocator)
		defer buf_destroy(&sts)
		string_to_sign_into(&sts, "20150830T123600Z", scope, cr.data[:])
		key, kerr := derive_signing_key(secret, "20150830", "us-east-1", "service", context.allocator)
		testing.expect_value(t, kerr, Error.None)
		sig := digest_hex(hmac_sha256(key[:], sts.data[:]))
		testing.expect_value(t, string(sig[:]), c.sig)
	}
}

// ---------------------------------------------------------------------------
// Header signing behaviour

@(test)
test_sts_header_replaces_mixed_case_tokens :: proc(t: ^testing.T) {
	headers := [?]Header {
		{"X-Amz-Security-Token", "old-one"},
		{"x-AMZ-security-token", "old-two"},
		{"X-Amz-Date", "19990101T000000Z"},
		{"X-AMZ-CONTENT-SHA256", "stale"},
		{"Authorization", "AWS4-HMAC-SHA256 stale"},
		{"authorization", "again"},
	}
	req := get_fixture_request(headers[:])
	head, err := sign_request(req, test_creds("fresh+token="), "us-east-1", payload_unsigned(), T_2013_05_24)
	testing.expect_value(t, err, Error.None)
	defer signed_head_destroy(&head)

	testing.expect_value(t, one_header(t, head, "x-amz-security-token"), "fresh+token=")
	testing.expect_value(t, one_header(t, head, "x-amz-date"), "20130524T000000Z")
	testing.expect_value(t, one_header(t, head, "x-amz-content-sha256"), UNSIGNED_PAYLOAD)
	auth := one_header(t, head, "authorization")
	testing.expect_value(
		t,
		auth[:len("AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date;x-amz-security-token, Signature=")],
		"AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date;x-amz-security-token, Signature=",
	)
	// Inputs untouched.
	testing.expect_value(t, headers[0].value, "old-one")
	testing.expect_value(t, len(headers), 6)
}

@(test)
test_token_then_no_token_does_not_leak_state :: proc(t: ^testing.T) {
	req := get_fixture_request(nil)
	with_tok, e1 := sign_request(req, test_creds("tok"), "us-east-1", payload_body(nil), T_2013_05_24)
	testing.expect_value(t, e1, Error.None)
	defer signed_head_destroy(&with_tok)
	without, e2 := sign_request(req, test_creds(), "us-east-1", payload_body(nil), T_2013_05_24)
	testing.expect_value(t, e2, Error.None)
	defer signed_head_destroy(&without)
	fresh, e3 := sign_request(req, test_creds(), "us-east-1", payload_body(nil), T_2013_05_24)
	testing.expect_value(t, e3, Error.None)
	defer signed_head_destroy(&fresh)

	testing.expect_value(t, len(header_values(with_tok, "x-amz-security-token")), 1)
	testing.expect_value(t, len(header_values(without, "x-amz-security-token")), 0)
	testing.expect_value(t, len(without.headers), len(fresh.headers))
	for h, i in without.headers {
		testing.expect_value(t, h.name, fresh.headers[i].name)
		testing.expect_value(t, h.value, fresh.headers[i].value)
	}
	// Changing credentials changes the signature; repeating identical inputs does not.
	other := Credentials{access_key_id = "AKIDOTHER", secret_access_key = "different-secret"}
	changed, e4 := sign_request(req, other, "us-east-1", payload_body(nil), T_2013_05_24)
	testing.expect_value(t, e4, Error.None)
	defer signed_head_destroy(&changed)
	testing.expect(t, one_header(t, changed, "authorization") != one_header(t, fresh, "authorization"))
}

@(test)
test_header_folding_and_duplicates :: proc(t: ^testing.T) {
	headers := [?]Header {
		{"X-Custom", "  a \t b  "},
		{"x-custom", "c"},
		{"X-CUSTOM", "\t"},
		{"Host", "explicit.example.com:9000"},
	}
	req := Request {
		method  = "PUT",
		uri     = "http://ignored.example.com/k",
		headers = headers[:],
	}
	trace: Trace
	head, err := sign_impl(req, test_creds(), "r1", payload_unsigned(), T_2013_05_24, context.allocator, &trace)
	testing.expect_value(t, err, Error.None)
	defer signed_head_destroy(&head)
	defer trace_destroy(&trace)
	testing.expect_value(
		t,
		trace.canonical_request,
		"PUT\n/k\n\nhost:explicit.example.com:9000\nx-amz-content-sha256:UNSIGNED-PAYLOAD\n" +
		"x-amz-date:20130524T000000Z\nx-custom:a b,c,\n\n" +
		"host;x-amz-content-sha256;x-amz-date;x-custom\nUNSIGNED-PAYLOAD",
	)
	// Wire values stay as supplied; the explicit Host is kept exactly once.
	testing.expect_value(t, one_header(t, head, "host"), "explicit.example.com:9000")
	testing.expect_value(t, len(header_values(head, "x-custom")), 3)
}

@(test)
test_derived_host_keeps_port_and_missing_host_fails :: proc(t: ^testing.T) {
	req := Request {
		method = "GET",
		uri    = "http://127.0.0.1:9000/b/k?x=1",
	}
	head, err := sign_request(req, test_creds(), "us-east-1", payload_unsigned(), 0)
	testing.expect_value(t, err, Error.None)
	defer signed_head_destroy(&head)
	testing.expect_value(t, one_header(t, head, "host"), "127.0.0.1:9000")

	origin := Request {
		method = "GET",
		uri    = "/b/k",
	}
	h2, e2 := sign_request(origin, test_creds(), "us-east-1", payload_unsigned(), 0)
	testing.expect_value(t, e2, Error.Missing_Host)
	testing.expect(t, h2.headers == nil)

	hosted := [?]Header{{"host", "svc.local"}}
	origin.headers = hosted[:]
	h3, e3 := sign_request(origin, test_creds(), "us-east-1", payload_unsigned(), 0)
	testing.expect_value(t, e3, Error.None)
	defer signed_head_destroy(&h3)
}

// ---------------------------------------------------------------------------
// Payload modes

@(test)
test_payload_modes :: proc(t: ^testing.T) {
	req := get_fixture_request(nil)

	// Body hashing includes zero bytes.
	body := [?]byte{0, 1, 0}
	head, err := sign_request(req, test_creds(), "us-east-1", payload_body(body[:]), 0)
	testing.expect_value(t, err, Error.None)
	d := digest_hex(sha256(body[:]))
	testing.expect_value(t, one_header(t, head, "x-amz-content-sha256"), string(d[:]))
	signed_head_destroy(&head)

	// Supplied digests retain case.
	upper := "E3B0C44298FC1C149AFBF4C8996FB92427AE41E4649B934CA495991B7852B855"
	head, err = sign_request(req, test_creds(), "us-east-1", payload_exact_digest(upper), 0)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, one_header(t, head, "x-amz-content-sha256"), upper)
	signed_head_destroy(&head)

	// Streaming adds the decoded length, decimal u64.
	for n in ([?]u64{0, max(u64)}) {
		head, err = sign_request(req, test_creds(), "us-east-1", payload_streaming(n), 0)
		testing.expect_value(t, err, Error.None)
		testing.expect_value(t, one_header(t, head, "x-amz-content-sha256"), STREAMING_PAYLOAD)
		buf: [20]byte
		testing.expect_value(t, one_header(t, head, "x-amz-decoded-content-length"), u64_decimal(n, &buf))
		signed_head_destroy(&head)
	}

	// 63, 64 and 65 digits and non-hex.
	good :: EMPTY_SHA
	bad := [?]string{good[:63], good + "0", "g3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", ""}
	for b in bad {
		h, e := sign_request(req, test_creds(), "us-east-1", payload_exact_digest(b), 0)
		testing.expect_value(t, e, Error.Invalid_Payload_Digest)
		testing.expect(t, h.headers == nil)
	}
	h, e := sign_request(req, test_creds(), "us-east-1", payload_exact_digest(good), 0)
	testing.expect_value(t, e, Error.None)
	signed_head_destroy(&h)

	// Identical inputs sign identically.
	a, ea := sign_request(req, test_creds(), "us-east-1", payload_body(nil), T_2013_05_24)
	b2, eb := sign_request(req, test_creds(), "us-east-1", payload_body(nil), T_2013_05_24)
	testing.expect_value(t, ea, Error.None)
	testing.expect_value(t, eb, Error.None)
	testing.expect_value(t, one_header(t, a, "authorization"), one_header(t, b2, "authorization"))
	signed_head_destroy(&a)
	signed_head_destroy(&b2)

	// Extreme instants are rejected without output.
	for secs in ([?]i64{min(i64), max(i64)}) {
		hh, ee := sign_request(req, test_creds(), "us-east-1", payload_unsigned(), secs)
		testing.expect_value(t, ee, Error.Invalid_Time)
		testing.expect(t, hh.headers == nil)
	}
}

// ---------------------------------------------------------------------------
// Rejection

@(test)
test_rejects_header_injection :: proc(t: ^testing.T) {
	base := get_fixture_request(nil)
	creds := test_creds()

	bad_values := [?]string{"a\r\nX-Evil: 1", "a\rb", "a\nb", "a\x00b", "a\x7fb", "a\x01b", "a\x1fb"}
	for v in bad_values {
		for name in ([?]string{"X-Ok", "Authorization", "x-amz-date", "X-Amz-Security-Token", "Host"}) {
			hs := [?]Header{{name, v}}
			req := base
			req.headers = hs[:]
			h, e := sign_request(req, creds, "us-east-1", payload_unsigned(), 0)
			testing.expect_value(t, e, Error.Invalid_Header_Value)
			testing.expect(t, h.headers == nil)
			testing.expect_value(t, hs[0].value, v)
		}
	}

	for name in ([?]string{"", "a b", "a:b", "a\r\nb", "a\x00", "naïve", "x(y"}) {
		hs := [?]Header{{name, "v"}}
		req := base
		req.headers = hs[:]
		h, e := sign_request(req, creds, "us-east-1", payload_unsigned(), 0)
		testing.expect_value(t, e, Error.Invalid_Header_Name)
		testing.expect(t, h.headers == nil)
	}

	// Tab is permitted inside values.
	ok_hs := [?]Header{{"X-Ok", "a\tb"}}
	req := base
	req.headers = ok_hs[:]
	good, ge := sign_request(req, creds, "us-east-1", payload_unsigned(), 0)
	testing.expect_value(t, ge, Error.None)
	signed_head_destroy(&good)

	for m in ([?]string{"", "G ET", "GET\r\n", "GE\x00T", "GET /"}) {
		r := base
		r.method = m
		h, e := sign_request(r, creds, "us-east-1", payload_unsigned(), 0)
		testing.expect_value(t, e, Error.Invalid_Method)
		testing.expect(t, h.headers == nil)
	}

	for uri in ([?]string{
			"https://exa mple.com/",
			"https://example.com/\r\nX: y",
			"https://exa\x00mple.com/",
			"https://user@example.com/",
			"https://example.com:99999/",
			"https://example.com:/",
			"https://[::1/",
			"https://example.com/#frag",
			"https://example.com/é",
			"https:///path",
			"example.com/path",
			"",
		}) {
		r := base
		r.uri = uri
		h, e := sign_request(r, creds, "us-east-1", payload_unsigned(), 0)
		testing.expect(t, e == .Invalid_Uri || e == .Invalid_Authority)
		testing.expect(t, h.headers == nil)
	}

	for id in ([?]string{"", "A B", "A/B", "A,B", "A=B", "A\r\nB", "A\x00", "AKIé"}) {
		c := Credentials{access_key_id = id, secret_access_key = SECRET}
		h, e := sign_request(base, c, "us-east-1", payload_unsigned(), 0)
		testing.expect_value(t, e, Error.Invalid_Access_Key)
		testing.expect(t, h.headers == nil)
	}

	for region in ([?]string{"", "us east", "us/east", "us,east", "us\r\n", "us\x00", "a=b"}) {
		h, e := sign_request(base, creds, region, payload_unsigned(), 0)
		testing.expect_value(t, e, Error.Invalid_Region)
		testing.expect(t, h.headers == nil)
	}

	for tok in ([?]string{"", "a\r\nb", "a\nb", "a\rb", "a\x00b", "a\x7fb"}) {
		h, e := sign_request(base, test_creds(tok), "us-east-1", payload_unsigned(), 0)
		testing.expect_value(t, e, Error.Invalid_Token)
		testing.expect(t, h.headers == nil)
	}
}

// ---------------------------------------------------------------------------
// Presigned URLs

@(test)
test_presign_addressing_and_endpoint_paths :: proc(t: ^testing.T) {
	ep := Endpoint{url = "http://127.0.0.1:9000/api///", region = "us-east-1", addressing = .Path_Style}
	for m in ([?]string{"GET", "HEAD", "PUT", "DELETE"}) {
		url, err := presign_url(ep, test_creds(), m, "mybucket", "/lead/ing é", 1, 0)
		testing.expect_value(t, err, Error.None)
		prefix := "http://127.0.0.1:9000/api/mybucket//lead/ing%20%C3%A9?X-Amz-Algorithm=AWS4-HMAC-SHA256&"
		testing.expect(t, len(url) > len(prefix) && url[:len(prefix)] == prefix)
		testing.expect_value(t, url[len(url) - 64 - len("&X-Amz-Signature="):len(url) - 64], "&X-Amz-Signature=")
		presigned_url_destroy(url)
	}

	ep.addressing = .Virtual_Host
	url, err := presign_url(ep, test_creds(), "GET", "mybucket", "k", 604_800, 0)
	testing.expect_value(t, err, Error.None)
	defer presigned_url_destroy(url)
	prefix := "http://mybucket.127.0.0.1:9000/api/k?"
	testing.expect(t, len(url) > len(prefix) && url[:len(prefix)] == prefix)

	// The method participates in the signature.
	trace_get, trace_put: Trace
	u1, e1 := presign_impl(ep, test_creds(), "GET", "mybucket", "k", 60, 0, context.allocator, &trace_get)
	u2, e2 := presign_impl(ep, test_creds(), "PUT", "mybucket", "k", 60, 0, context.allocator, &trace_put)
	testing.expect_value(t, e1, Error.None)
	testing.expect_value(t, e2, Error.None)
	testing.expect(t, trace_get.signature != trace_put.signature)
	presigned_url_destroy(u1)
	presigned_url_destroy(u2)
	trace_destroy(&trace_get)
	trace_destroy(&trace_put)
}

@(test)
test_presign_rejections :: proc(t: ^testing.T) {
	ep := Endpoint{url = "https://s3.example.com", region = "us-east-1", addressing = .Path_Style}
	creds := test_creds()

	for exp in ([?]u64{0, 604_801, max(u64)}) {
		u, e := presign_url(ep, creds, "GET", "bucket", "k", exp, 0)
		testing.expect_value(t, e, Error.Invalid_Expiry)
		testing.expect_value(t, u, "")
	}
	for exp in ([?]u64{1, 604_800}) {
		u, e := presign_url(ep, creds, "GET", "bucket", "k", exp, 0)
		testing.expect_value(t, e, Error.None)
		presigned_url_destroy(u)
	}

	for b in ([?]string{"ab", "Bucket", "-bucket", "bucket-", "bu..cket", "bu.-cket", "bu-.cket", "192.168.0.1", "buc_ket", "buc ket", "buc\r\nket"}) {
		u, e := presign_url(ep, creds, "GET", b, "k", 60, 0)
		testing.expect_value(t, e, Error.Invalid_Bucket)
		testing.expect_value(t, u, "")
	}
	// Leading zeros are not an IPv4 literal in the Rust parser.
	u0, e0 := presign_url(ep, creds, "GET", "01.1.1.1", "k", 60, 0)
	testing.expect_value(t, e0, Error.None)
	presigned_url_destroy(u0)

	long_key := make([]byte, 1025, context.allocator)
	defer delete(long_key)
	for i in 0 ..< len(long_key) {
		long_key[i] = 'a'
	}
	for k in ([?]string{"", string(long_key), "bad\xffutf8", "ctl\x01", "nul\x00", "\xef\xbf\xbf"}) {
		u, e := presign_url(ep, creds, "GET", "bucket", k, 60, 0)
		testing.expect_value(t, e, Error.Invalid_Key)
		testing.expect_value(t, u, "")
	}
	boundary := string(long_key[:1024])
	ub, eb := presign_url(ep, creds, "GET", "bucket", boundary, 60, 0)
	testing.expect_value(t, eb, Error.None)
	presigned_url_destroy(ub)

	for url in ([?]string{
			"ftp://s3.example.com",
			"https://u:p@s3.example.com",
			"https://s3.example.com/?q=1",
			"https://s3.example.com#frag",
			"https://s3 .example.com",
			"https://s3.example.com:70000",
			"s3.example.com",
			"/relative",
			"",
		}) {
		bad := ep
		bad.url = url
		u, e := presign_url(bad, creds, "GET", "bucket", "k", 60, 0)
		testing.expect(t, e == .Invalid_Endpoint)
		testing.expect_value(t, u, "")
	}

	for m in ([?]string{"", "G ET", "GET\r\n"}) {
		u, e := presign_url(ep, creds, m, "bucket", "k", 60, 0)
		testing.expect_value(t, e, Error.Invalid_Method)
		testing.expect_value(t, u, "")
	}
	for region in ([?]string{"", "a b", "a/b"}) {
		bad := ep
		bad.region = region
		u, e := presign_url(bad, creds, "GET", "bucket", "k", 60, 0)
		testing.expect_value(t, e, Error.Invalid_Region)
		testing.expect_value(t, u, "")
	}
	u, e := presign_url(ep, creds, "GET", "bucket", "k", 60, max(i64))
	testing.expect_value(t, e, Error.Invalid_Time)
	testing.expect_value(t, u, "")
	u, e = presign_url(ep, test_creds("bad\ntoken"), "GET", "bucket", "k", 60, 0)
	testing.expect_value(t, e, Error.Invalid_Token)
	testing.expect_value(t, u, "")
}

@(test)
test_authority_validation :: proc(t: ^testing.T) {
	for ok in ([?]string{"localhost", "127.0.0.1:9000", "a.b-c.example.com:443", "[::1]", "[::1]:8080", "[2001:db8::1]:1", "[::ffff:192.0.2.1]", "[1:2:3:4:5:6:7:8]", "[1::]"}) {
		testing.expect(t, valid_authority(ok), ok)
	}
	for bad in ([?]string{"", ":80", "a..b", "-a.com", "a-.com", "a.com:", "a.com:65536", "a.com:8x", "[::1", "[::1]x", "[]", "[1:2:3:4:5:6:7]", "[1::2::3]", "[:::1]", "[1:2:3:4:5:6:7:8:9]", "[1:2:3:4:5:6:7::8]", "u@a.com", "a b", "a.com/"}) {
		testing.expect(t, !valid_authority(bad), bad)
	}
}

// ---------------------------------------------------------------------------
// Call lifecycle: mirrors the transitions of model/sigv4.qnt.

Call_Phase :: enum {
	Init,
	Validated,
	Canonical,
	Signed,
	Returned,
	Rejected,
}

@(test)
test_call_lifecycle_replay :: proc(t: ^testing.T) {
	// Abstract replay: each step is an independent call from a fresh head.
	// Observables: result kind, token presence in the output, and that a
	// rejection leaves the input head untouched.
	Step :: struct {
		token:    Maybe(string),
		bad_hdr:  bool,
		presign:  bool,
	}
	steps := [?]Step{
		{token = "t1"},
		{token = nil},
		{token = "t2", presign = true},
		{token = nil, bad_hdr = true},
		{token = nil, presign = true},
		{token = "t3", bad_hdr = true},
		{token = nil},
	}
	for s in steps {
		value := "v"
		if s.bad_hdr {
			value = "v\r\nX: y"
		}
		hs := [?]Header{{"x-note", value}}
		phase := Call_Phase.Init
		phase = .Validated
		if s.presign {
			ep := presign_fixture_endpoint()
			url, err := presign_url(ep, test_creds(s.token), "GET", "examplebucket", "k", 60, T_2013_05_24)
			testing.expect_value(t, err, Error.None)
			has_token := false
			needle := "X-Amz-Security-Token="
			for i in 0 ..< len(url) - len(needle) {
				if url[i:i + len(needle)] == needle {
					has_token = true
				}
			}
			_, wants := s.token.?
			testing.expect_value(t, has_token, wants)
			presigned_url_destroy(url)
			phase = .Returned
		} else {
			req := get_fixture_request(hs[:])
			head, err := sign_request(req, test_creds(s.token), "us-east-1", payload_unsigned(), T_2013_05_24)
			if s.bad_hdr {
				testing.expect_value(t, err, Error.Invalid_Header_Value)
				testing.expect(t, head.headers == nil)
				testing.expect_value(t, hs[0].value, value)
				phase = .Rejected
			} else {
				testing.expect_value(t, err, Error.None)
				_, wants := s.token.?
				testing.expect_value(t, len(header_values(head, "x-amz-security-token")) == 1, wants)
				signed_head_destroy(&head)
				phase = .Returned
			}
		}
		testing.expect(t, phase == .Returned || phase == .Rejected)
	}
}

@(test)
presign_validates_final_authority :: proc(t: ^testing.T) {
	LABEL :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	DOMAIN :: LABEL + "." + LABEL + "." + LABEL
	hosts := [2]string{"https://[::1]:9000", "https://" + DOMAIN}
	for host in hosts {
		ep := Endpoint{url = host, region = "us-east-1", addressing = .Virtual_Host}
		url, err := presign_url(ep, test_creds(), "GET", LABEL, "key", 60, T_2013_05_24)
		testing.expect_value(t, err, Error.Invalid_Authority)
		testing.expect_value(t, url, "")
		if err == .None {delete(url)}
		ep.addressing = .Path_Style
		path, pe := presign_url(ep, test_creds(), "GET", LABEL, "key", 60, T_2013_05_24)
		testing.expect_value(t, pe, Error.None)
		if pe == .None {delete(path)}
	}
}
