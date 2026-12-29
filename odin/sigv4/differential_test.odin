package sigv4

// Independent differential, boundary, allocation and integration tests.
//
// The reference code below is deliberately written in a different style from
// the package (string builders, split/join, insertion sort, ascii_fields,
// core:time for dates, core:encoding/hex, a hand-built HMAC). It shares only
// the SHA-256 primitive, which is pinned by FIPS/RFC vectors elsewhere. All
// randomness is a fixed-seed generator, so every run is identical.

import "core:crypto/sha2"
import "core:encoding/hex"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"

// ---------------------------------------------------------------------------
// Deterministic generator

@(private = "file")
Rng :: struct {
	s: u64,
}

@(private = "file")
rng_n :: proc(r: ^Rng, n: int) -> int {
	r.s = r.s * 6364136223846793005 + 1442695040888963407
	return int((r.s >> 33) % u64(n))
}

@(private = "file")
rng_pick :: proc(r: ^Rng, xs: []string) -> string {
	return xs[rng_n(r, len(xs))]
}

// ---------------------------------------------------------------------------
// Reference implementation

UNRESERVED_SET :: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"

@(private = "file")
ref_encode :: proc(src: string, keep_slash: bool) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for i in 0 ..< len(src) {
		c := src[i]
		if strings.index_byte(UNRESERVED_SET, c) >= 0 || (keep_slash && c == '/') {
			strings.write_byte(&sb, c)
		} else {
			fmt.sbprintf(&sb, "%%%02X", c)
		}
	}
	return strings.to_string(sb)
}

@(private = "file")
ref_hex_val :: proc(c: byte) -> int {
	idx := strings.index_byte("0123456789abcdef", c)
	if idx >= 0 {
		return idx
	}
	idx = strings.index_byte("ABCDEF", c)
	if idx >= 0 {
		return idx + 10
	}
	return -1
}

@(private = "file")
ref_decode :: proc(s: string) -> (string, bool) {
	out := make([dynamic]byte, 0, len(s), context.temp_allocator)
	i := 0
	for i < len(s) {
		if s[i] != '%' {
			append(&out, s[i])
			i += 1
			continue
		}
		if i + 2 >= len(s) {
			return "", false
		}
		hi, lo := ref_hex_val(s[i + 1]), ref_hex_val(s[i + 2])
		if hi < 0 || lo < 0 {
			return "", false
		}
		append(&out, byte(hi * 16 + lo))
		i += 3
	}
	return string(out[:]), true
}

@(private = "file")
ref_path :: proc(p: string) -> (string, bool) {
	path := p
	if path == "" {
		path = "/"
	}
	segs := strings.split(path, "/", context.temp_allocator)
	for &s in segs {
		d, ok := ref_decode(s)
		if !ok {
			return "", false
		}
		s = ref_encode(d, false)
	}
	return strings.join(segs, "/", context.temp_allocator), true
}

@(private = "file")
ref_query :: proc(q: string, omit_signature: bool) -> (string, bool) {
	pairs := make([dynamic][2]string, 0, 8, context.temp_allocator)
	for f in strings.split(q, "&", context.temp_allocator) {
		if f == "" {
			continue
		}
		k, v := f, ""
		if i := strings.index_byte(f, '='); i >= 0 {
			k = f[:i]
			v = f[i + 1:]
		}
		dk, ok1 := ref_decode(k)
		dv, ok2 := ref_decode(v)
		if !ok1 || !ok2 {
			return "", false
		}
		ek, ev := ref_encode(dk, false), ref_encode(dv, false)
		if omit_signature && ek == "X-Amz-Signature" {
			continue
		}
		append(&pairs, [2]string{ek, ev})
	}
	// Insertion sort by name, then value.
	for i in 1 ..< len(pairs) {
		j := i
		for j > 0 {
			a, b := pairs[j - 1], pairs[j]
			c := strings.compare(a[0], b[0])
			if c == 0 {
				c = strings.compare(a[1], b[1])
			}
			if c <= 0 {
				break
			}
			pairs[j - 1], pairs[j] = b, a
			j -= 1
		}
	}
	parts := make([]string, len(pairs), context.temp_allocator)
	for p, i in pairs {
		parts[i] = strings.concatenate({p[0], "=", p[1]}, context.temp_allocator)
	}
	return strings.join(parts, "&", context.temp_allocator), true
}

@(private = "file")
ref_hex :: proc(d: []byte) -> string {
	return string(hex.encode(d, context.temp_allocator))
}

// ref_sha256 hashes in two updates at an arbitrary cut to exercise buffering.
@(private = "file")
ref_sha256 :: proc(data: []byte, cut: int) -> Digest {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	c := min(cut, len(data))
	sha2.update(&ctx, data[:c])
	sha2.update(&ctx, data[c:])
	out: Digest
	sha2.final(&ctx, out[:])
	return out
}

// ref_hmac is HMAC-SHA256 built from the hash definition (RFC 2104).
@(private = "file")
ref_hmac :: proc(key, msg: []byte) -> Digest {
	k: [64]byte
	if len(key) > 64 {
		d := ref_sha256(key, 0)
		copy(k[:], d[:])
	} else {
		copy(k[:], key)
	}
	inner := make([]byte, 64 + len(msg), context.temp_allocator)
	for i in 0 ..< 64 {
		inner[i] = k[i] ~ 0x36
	}
	copy(inner[64:], msg)
	ih := ref_sha256(inner, 17)
	outer := make([]byte, 96, context.temp_allocator)
	for i in 0 ..< 64 {
		outer[i] = k[i] ~ 0x5c
	}
	copy(outer[64:], ih[:])
	return ref_sha256(outer, 33)
}

@(private = "file")
ref_timestamp :: proc(secs: i64) -> string {
	dt, ok := time.time_to_datetime(time.unix(secs, 0))
	if !ok {
		return ""
	}
	return fmt.aprintf(
		"%04d%02d%02dT%02d%02d%02dZ",
		dt.year,
		dt.month,
		dt.day,
		dt.hour,
		dt.minute,
		dt.second,
		allocator = context.temp_allocator,
	)
}

@(private = "file")
ref_signature :: proc(secret, ts, region, sts: string) -> string {
	k := ref_hmac(transmute([]byte)strings.concatenate({"AWS4", secret}, context.temp_allocator), transmute([]byte)ts[:8])
	k = ref_hmac(k[:], transmute([]byte)region)
	k = ref_hmac(k[:], transmute([]byte)string("s3"))
	k = ref_hmac(k[:], transmute([]byte)string("aws4_request"))
	s := ref_hmac(k[:], transmute([]byte)sts)
	return ref_hex(s[:])
}

Ref_Result :: struct {
	canonical:     string,
	string_to_sign: string,
	signature:     string,
	authorization: string,
}

// ascii_fields splits on runs of ASCII SP and HTAB only, like Rust
// split_ascii_whitespace. Unicode spaces such as U+00A0 stay inside a field.
@(private = "file")
ascii_fields :: proc(s: string) -> []string {
	out := make([dynamic]string, 0, 4, context.temp_allocator)
	start := -1
	for i in 0 ..< len(s) {
		c := s[i]
		if c == ' ' || c == '\t' {
			if start >= 0 {
				append(&out, s[start:i])
				start = -1
			}
		} else if start < 0 {
			start = i
		}
	}
	if start >= 0 {
		append(&out, s[start:])
	}
	return out[:]
}

// ref_expected computes the whole signing result for a header-signed request.
@(private = "file")
ref_expected :: proc(
	method, authority, path, query: string,
	in_hdrs: []Header,
	creds: Credentials,
	region, payload_value, ts: string,
	decoded_len: Maybe(string),
) -> (
	res: Ref_Result,
	ok: bool,
) {
	tok, has_tok := creds.session_token.?
	dl, has_dl := decoded_len.?
	final := make([dynamic]Header, 0, 16, context.temp_allocator)
	for h in in_hdrs {
		l := strings.to_lower(h.name, context.temp_allocator)
		drop := l == "x-amz-date" || l == "x-amz-content-sha256" || l == "authorization"
		drop = drop || (has_tok && l == "x-amz-security-token")
		drop = drop || (has_dl && l == "x-amz-decoded-content-length")
		if !drop {
			append(&final, Header{l, h.value})
		}
	}
	append(&final, Header{"x-amz-date", ts})
	append(&final, Header{"x-amz-content-sha256", payload_value})
	if has_tok {
		append(&final, Header{"x-amz-security-token", tok})
	}
	if has_dl {
		append(&final, Header{"x-amz-decoded-content-length", dl})
	}
	have_host := false
	for h in final {
		if h.name == "host" {
			have_host = true
		}
	}
	if !have_host {
		append(&final, Header{"host", authority})
	}

	names := make([dynamic]string, 0, len(final), context.temp_allocator)
	for h in final {
		seen := false
		for n in names {
			if n == h.name {
				seen = true
			}
		}
		if !seen {
			append(&names, h.name)
		}
	}
	for i in 1 ..< len(names) {
		j := i
		for j > 0 && strings.compare(names[j - 1], names[j]) > 0 {
			names[j - 1], names[j] = names[j], names[j - 1]
			j -= 1
		}
	}

	cpath, ok1 := ref_path(path)
	cquery, ok2 := ref_query(query, false)
	if !ok1 || !ok2 {
		return {}, false
	}
	block := strings.builder_make(context.temp_allocator)
	for n in names {
		vals := make([dynamic]string, 0, 2, context.temp_allocator)
		for h in final {
			if h.name == n {
				append(&vals, strings.join(ascii_fields(h.value), " ", context.temp_allocator))
			}
		}
		fmt.sbprintf(&block, "%s:%s\n", n, strings.join(vals[:], ",", context.temp_allocator))
	}
	signed := strings.join(names[:], ";", context.temp_allocator)
	res.canonical = fmt.aprintf(
		"%s\n%s\n%s\n%s\n%s\n%s",
		method,
		cpath,
		cquery,
		strings.to_string(block),
		signed,
		payload_value,
		allocator = context.temp_allocator,
	)
	ch := ref_sha256(transmute([]byte)res.canonical, 5)
	scope := fmt.aprintf("%s/%s/s3/aws4_request", ts[:8], region, allocator = context.temp_allocator)
	res.string_to_sign = fmt.aprintf(
		"AWS4-HMAC-SHA256\n%s\n%s\n%s",
		ts,
		scope,
		ref_hex(ch[:]),
		allocator = context.temp_allocator,
	)
	res.signature = ref_signature(creds.secret_access_key, ts, region, res.string_to_sign)
	res.authorization = fmt.aprintf(
		"AWS4-HMAC-SHA256 Credential=%s/%s, SignedHeaders=%s, Signature=%s",
		creds.access_key_id,
		scope,
		signed,
		res.signature,
		allocator = context.temp_allocator,
	)
	return res, true
}

// ---------------------------------------------------------------------------
// Primitive differentials

@(test)
test_diff_sha256_block_boundaries :: proc(t: ^testing.T) {
	data: [300]byte
	for i in 0 ..< len(data) {
		data[i] = byte(i * 7 + 3)
	}
	for n in 0 ..= 260 {
		want := ref_sha256(data[:n], n / 2)
		got := sha256(data[:n])
		testing.expect(t, want == got, "sha256 mismatch across update split")
		other := ref_sha256(data[:n], 0)
		testing.expect(t, other == got, "sha256 depends on split point")
	}
}

@(test)
test_diff_hmac_key_and_message_lengths :: proc(t: ^testing.T) {
	key: [200]byte
	msg: [200]byte
	for i in 0 ..< 200 {
		key[i] = byte(i * 13 + 1)
		msg[i] = byte(i * 5 + 9)
	}
	for kl in ([?]int{0, 1, 31, 32, 63, 64, 65, 100, 131, 200}) {
		for ml in ([?]int{0, 1, 55, 56, 63, 64, 65, 128, 200}) {
			want := ref_hmac(key[:kl], msg[:ml])
			got := hmac_sha256(key[:kl], msg[:ml])
			testing.expectf(t, want == got, "hmac mismatch key=%d msg=%d", kl, ml)
		}
	}
}

@(test)
test_diff_timestamp_against_core_time :: proc(t: ^testing.T) {
	r := Rng{s = 42}
	check :: proc(t: ^testing.T, secs: i64) {
		ts, err := format_timestamp(secs)
		testing.expect_value(t, err, Error.None)
		testing.expect_value(t, string(ts[:]), ref_timestamp(secs))
	}
	for _ in 0 ..< 3000 {
		secs := i64(rng_n(&r, 1 << 30)) * 8 + i64(rng_n(&r, 8)) - 2_000_000_000
		check(t, secs)
	}
	// Every second around leap days and year ends.
	for base in ([?]i64{951_782_400, 1_078_012_800, 1_709_164_800, 1_704_067_200}) {
		for d in -2 ..= 2 {
			for s in ([?]i64{-1, 0, 1, 43_199, 86_399}) {
				check(t, base + i64(d) * 86_400 + s)
			}
		}
	}
	free_all(context.temp_allocator)
}

// Exhaustive over every string of up to four symbols from an alphabet that
// covers escapes, slashes, separators, plus and a lone UTF-8 lead byte.
@(test)
test_diff_exhaustive_short_paths_and_queries :: proc(t: ^testing.T) {
	alphabet := [?]string{"%", "2", "f", "g", "/", "=", "&", "+", "\xc3"}
	count := 0
	buf: [4]int
	for length in 0 ..= 4 {
		total := 1
		for _ in 0 ..< length {
			total *= len(alphabet)
		}
		for code in 0 ..< total {
			c := code
			sb := strings.builder_make(context.temp_allocator)
			for i in 0 ..< length {
				buf[i] = c % len(alphabet)
				c /= len(alphabet)
				strings.write_string(&sb, alphabet[buf[i]])
			}
			s := strings.to_string(sb)

			want_p, ok_p := ref_path(s)
			got_p, err_p := canonical_path_string(s)
			testing.expectf(t, ok_p == (err_p == .None), "path validity differs for %q", s)
			if ok_p && err_p == .None {
				testing.expectf(t, want_p == got_p, "path %q: want %q got %q", s, want_p, got_p)
			} else if err_p != .None {
				testing.expect_value(t, err_p, Error.Invalid_Escape)
			}

			for omit in ([?]bool{false, true}) {
				want_q, ok_q := ref_query(s, omit)
				got_q, err_q := canonical_query_string(s, omit)
				testing.expectf(t, ok_q == (err_q == .None), "query validity differs for %q", s)
				if ok_q && err_q == .None {
					testing.expectf(t, want_q == got_q, "query %q: want %q got %q", s, want_q, got_q)
				}
			}
			count += 1
		}
		free_all(context.temp_allocator)
	}
	testing.expect_value(t, count, 1 + 9 + 81 + 729 + 6561)
}

@(test)
test_diff_encode_whole_byte_range :: proc(t: ^testing.T) {
	all: [256]byte
	for i in 0 ..< 256 {
		all[i] = byte(i)
	}
	for slash in ([?]bool{false, true}) {
		got, err := encode_bytes(all[:], slash, context.allocator)
		testing.expect_value(t, err, Error.None)
		defer delete(got)
		testing.expect_value(t, string(got), ref_encode(string(all[:]), slash))
		n, lerr := encoded_len(all[:], slash)
		testing.expect_value(t, lerr, Error.None)
		testing.expect_value(t, n, len(got))
	}
	free_all(context.temp_allocator)
}

// ---------------------------------------------------------------------------
// Header signing differential

@(test)
test_diff_sign_request_random_heads :: proc(t: ^testing.T) {
	r := Rng{s = 20130524}
	names := []string {
		"X-Custom", "x-custom", "Content-Type", "RANGE", "x-amz-meta-a", "X-Amz-Meta-B", "X-Amz-Date",
		"x-amz-content-sha256", "Authorization", "AUTHORIZATION", "X-Amz-Security-Token", "Content-MD5",
		"If-Match", "Host", "x-amz-decoded-content-length",
	}
	words := []string{"a", "b c", "text/plain", "bytes=0-9", "\"etag\"", "x", "a,b", "0"}
	segs := []string{"a", "b%20c", "%7E", "..", ".", "%C3%A9", "", "x%2Fy", "%2f", "k+l"}
	fields := []string{"a=1", "b", "a=2", "x=%2B", "y=a=b", "", "=z", "k=%7e", "X-Amz-Signature=abc", "z=/", "q=a+b"}
	hosts := []string{"examplebucket.s3.amazonaws.com", "localhost:9000", "127.0.0.1:9000", "s3.example.org"}
	regions := []string{"us-east-1", "eu-west-2", "local", "ap-northeast-1"}
	methods := []string{"GET", "PUT", "HEAD", "DELETE", "POST"}
	pad :: proc(r: ^Rng) -> string {
		pads := []string{"", " ", "\t", "  ", " \t "}
		return pads[rng_n(r, 5)]
	}

	for iter in 0 ..< 400 {
		// Build the head.
		nh := rng_n(&r, 7)
		hs := make([]Header, nh, context.temp_allocator)
		for i in 0 ..< nh {
			v := strings.concatenate(
				{pad(&r), rng_pick(&r, words), pad(&r), rng_pick(&r, words), pad(&r)},
				context.temp_allocator,
			)
			hs[i] = Header{rng_pick(&r, names), v}
		}
		// Streaming owns decoded-content-length; for other modes it is an
		// ordinary caller header, so keep it only when it is signed as given.
		nseg := rng_n(&r, 5)
		sb := strings.builder_make(context.temp_allocator)
		for _ in 0 ..< nseg {
			strings.write_byte(&sb, '/')
			strings.write_string(&sb, rng_pick(&r, segs))
		}
		if nseg > 0 && rng_n(&r, 3) == 0 {
			strings.write_byte(&sb, '/')
		}
		path := strings.to_string(sb)
		nf := rng_n(&r, 6)
		fs := make([]string, nf, context.temp_allocator)
		for i in 0 ..< nf {
			fs[i] = rng_pick(&r, fields)
		}
		query := strings.join(fs, "&", context.temp_allocator)
		authority := rng_pick(&r, hosts)
		scheme := "https" if rng_n(&r, 2) == 0 else "http"
		uri := strings.concatenate({scheme, "://", authority, path}, context.temp_allocator)
		if query != "" || rng_n(&r, 4) == 0 {
			uri = strings.concatenate({uri, "?", query}, context.temp_allocator)
		}
		method := rng_pick(&r, methods)
		region := rng_pick(&r, regions)
		secs := i64(rng_n(&r, 1 << 30)) * 8 + i64(rng_n(&r, 8))
		token: Maybe(string)
		if rng_n(&r, 2) == 0 {
			token = "tok+/=Z"
		}
		creds := test_creds(token)

		// Payload.
		body := make([]byte, rng_n(&r, 150), context.temp_allocator)
		for i in 0 ..< len(body) {
			body[i] = byte(rng_n(&r, 256))
		}
		payload: Payload
		payload_value: string
		decoded: Maybe(string)
		switch rng_n(&r, 4) {
		case 0:
			payload = payload_body(body)
			d := ref_sha256(body, rng_n(&r, len(body) + 1))
			payload_value = ref_hex(d[:])
		case 1:
			payload = payload_unsigned()
			payload_value = "UNSIGNED-PAYLOAD"
		case 2:
			n := u64(rng_n(&r, 1 << 20))
			payload = payload_streaming(n)
			payload_value = "STREAMING-AWS4-HMAC-SHA256-PAYLOAD"
			decoded = fmt.aprintf("%d", n, allocator = context.temp_allocator)
		case 3:
			d := ref_sha256(body, 0)
			h := strings.to_upper(ref_hex(d[:]), context.temp_allocator)
			if rng_n(&r, 2) == 0 {
				h = strings.to_lower(h, context.temp_allocator)
			}
			payload = payload_exact_digest(h)
			payload_value = h
		}

		ts := ref_timestamp(secs)
		want, ok := ref_expected(method, authority, path, query, hs, creds, region, payload_value, ts, decoded)
		testing.expectf(t, ok, "iteration %d: reference rejected generated input %q", iter, uri)
		if !ok {
			free_all(context.temp_allocator)
			continue
		}

		trace: Trace
		head, err := sign_impl(Request{method, uri, hs}, creds, region, payload, secs, context.allocator, &trace)
		testing.expectf(t, err == .None, "iteration %d: %v for %q", iter, err, uri)
		if err == .None {
			testing.expectf(t, trace.canonical_request == want.canonical, "iteration %d canonical\nwant %q\n got %q", iter, want.canonical, trace.canonical_request)
			testing.expectf(t, trace.string_to_sign == want.string_to_sign, "iteration %d string to sign", iter)
			testing.expectf(t, trace.signature == want.signature, "iteration %d signature", iter)
			auths := header_values(head, "authorization")
			testing.expect_value(t, len(auths), 1)
			if len(auths) == 1 {
				testing.expectf(t, auths[0] == want.authorization, "iteration %d authorization", iter)
			}
			for n in ([]string{"x-amz-date", "x-amz-content-sha256", "host"}) {
				testing.expect_value(t, len(header_values(head, n)) >= 1, true)
			}
			testing.expect_value(t, len(header_values(head, "x-amz-date")), 1)
			testing.expect_value(t, len(header_values(head, "x-amz-content-sha256")), 1)
			signed_head_destroy(&head)
			trace_destroy(&trace)
		}
		free_all(context.temp_allocator)
	}
}

// ---------------------------------------------------------------------------
// Presign differential

@(test)
test_diff_presign_random :: proc(t: ^testing.T) {
	r := Rng{s = 86400}
	pieces := []string{"a", "b c", "\xc3\xa9", "\xe9\x9b\xaa", "a%2Fb", "+", "~", "..", ".", "x/y", "//", "%41", "100%"}
	hosts := []string{"s3.example.org", "localhost", "s3.example.org:9000", "localhost:8080"}
	bases := []string{"", "/", "/api///", "/a/b", "/p%20q/"}
	buckets := []string{"bucket-one", "my.bucket.name", "abc", "a1b2c3"}
	methods := []string{"GET", "HEAD", "PUT", "DELETE"}
	regions := []string{"us-east-1", "eu-central-1", "local"}

	for iter in 0 ..< 400 {
		np := 1 + rng_n(&r, 4)
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, "k")
		for _ in 0 ..< np {
			strings.write_string(&sb, rng_pick(&r, pieces))
		}
		key := strings.to_string(sb)
		bucket := rng_pick(&r, buckets)
		host := rng_pick(&r, hosts)
		base := rng_pick(&r, bases)
		scheme := "https" if rng_n(&r, 2) == 0 else "http"
		virtual := rng_n(&r, 2) == 0
		region := rng_pick(&r, regions)
		method := rng_pick(&r, methods)
		expires := u64(1 + rng_n(&r, 604_800))
		secs := i64(rng_n(&r, 1 << 30)) * 8 + i64(rng_n(&r, 8))
		token: Maybe(string)
		if rng_n(&r, 2) == 0 {
			token = "a+/=Q"
		}
		creds := test_creds(token)
		ep := Endpoint {
			url        = strings.concatenate({scheme, "://", host, base}, context.temp_allocator),
			region     = region,
			addressing = .Virtual_Host if virtual else .Path_Style,
		}

		// Reference.
		ts := ref_timestamp(secs)
		scope := fmt.aprintf("%s/%s/s3/aws4_request", ts[:8], region, allocator = context.temp_allocator)
		trimmed := strings.trim_right(base, "/")
		auth_host := strings.concatenate({bucket, ".", host}, context.temp_allocator) if virtual else host
		raw_path := strings.concatenate(
			{trimmed, "/", "" if virtual else strings.concatenate({bucket, "/"}, context.temp_allocator), ref_encode(key, true)},
			context.temp_allocator,
		)
		q := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(
			&q,
			"X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=%s&X-Amz-Date=%s&X-Amz-Expires=%d&X-Amz-SignedHeaders=host",
			ref_encode(strings.concatenate({ACCESS_ID, "/", scope}, context.temp_allocator), false),
			ts,
			expires,
		)
		if tk, has := token.?; has {
			fmt.sbprintf(&q, "&X-Amz-Security-Token=%s", ref_encode(tk, false))
		}
		url_query := strings.to_string(q)
		cpath, okp := ref_path(raw_path)
		cquery, okq := ref_query(url_query, true)
		testing.expect(t, okp && okq)
		canonical := fmt.aprintf(
			"%s\n%s\n%s\nhost:%s\n\nhost\nUNSIGNED-PAYLOAD",
			method,
			cpath,
			cquery,
			auth_host,
			allocator = context.temp_allocator,
		)
		ch := ref_sha256(transmute([]byte)canonical, 11)
		sts := fmt.aprintf(
			"AWS4-HMAC-SHA256\n%s\n%s\n%s",
			ts,
			scope,
			ref_hex(ch[:]),
			allocator = context.temp_allocator,
		)
		sig := ref_signature(SECRET, ts, region, sts)
		want_url := fmt.aprintf(
			"%s://%s%s?%s&X-Amz-Signature=%s",
			scheme,
			auth_host,
			raw_path,
			url_query,
			sig,
			allocator = context.temp_allocator,
		)

		trace: Trace
		url, err := presign_impl(ep, creds, method, bucket, key, expires, secs, context.allocator, &trace)
		testing.expectf(t, err == .None, "iteration %d: %v", iter, err)
		if err == .None {
			testing.expectf(t, trace.canonical_request == canonical, "iteration %d canonical\nwant %q\n got %q", iter, canonical, trace.canonical_request)
			testing.expectf(t, url == want_url, "iteration %d url\nwant %q\n got %q", iter, want_url, url)
			presigned_url_destroy(url)
			trace_destroy(&trace)
		}
		free_all(context.temp_allocator)
	}
}

// ---------------------------------------------------------------------------
// Integration: sign, then verify the wire output with a test-only verifier

// verify_signed_head recomputes the signature from only the wire output (the
// signed headers, request target and secret), as a server would. It lives in
// tests only; the package has no verifier.
@(private = "file")
verify_signed_head :: proc(h: Signed_Head, method, authority, path, query: string, creds: Credentials, region: string) -> bool {
	auths := header_values(h, "authorization")
	if len(auths) != 1 {
		return false
	}
	a := auths[0]
	prefix := "AWS4-HMAC-SHA256 Credential="
	if !strings.has_prefix(a, prefix) {
		return false
	}
	parts := strings.split(a[len(prefix):], ", ", context.temp_allocator)
	if len(parts) != 3 || !strings.has_prefix(parts[1], "SignedHeaders=") || !strings.has_prefix(parts[2], "Signature=") {
		return false
	}
	signed := parts[1][len("SignedHeaders="):]
	given := parts[2][len("Signature="):]

	names := strings.split(signed, ";", context.temp_allocator)
	// Names must be lowercase, unique, strictly ascending, and include the
	// mandatory fields. Authorization is never signed.
	for n, i in names {
		if n != strings.to_lower(n, context.temp_allocator) || n == "authorization" {
			return false
		}
		if i > 0 && strings.compare(names[i - 1], n) >= 0 {
			return false
		}
	}
	for must in ([]string{"host", "x-amz-date", "x-amz-content-sha256"}) {
		found := false
		for n in names {
			found ||= n == must
		}
		if !found {
			return false
		}
	}
	// Every header on the wire other than Authorization must be signed.
	for hd in h.headers {
		l := strings.to_lower(hd.name, context.temp_allocator)
		if l == "authorization" {
			continue
		}
		found := false
		for n in names {
			found ||= n == l
		}
		if !found {
			return false
		}
	}
	// Conversely, every signed name must be a header that is on the wire.
	for n in names {
		found := false
		for hd in h.headers {
			found ||= strings.to_lower(hd.name, context.temp_allocator) == n
		}
		if !found {
			return false
		}
	}
	dates := header_values(h, "x-amz-date")
	hashes := header_values(h, "x-amz-content-sha256")
	if len(dates) != 1 || len(hashes) != 1 {
		return false
	}
	if len(dates[0]) != 16 {
		return false
	}
	wanted_cred := fmt.aprintf(
		"%s/%s/%s/s3/aws4_request",
		creds.access_key_id,
		dates[0][:8],
		region,
		allocator = context.temp_allocator,
	)
	if parts[0] != wanted_cred {
		return false
	}
	// ref_expected normally installs the token from the credential. Verify
	// what actually crossed the wire instead of replacing a modified value.
	tokens := header_values(h, "x-amz-security-token")
	if token, present := creds.session_token.?; present {
		if len(tokens) != 1 || tokens[0] != token {return false}
	} else if len(tokens) != 0 {
		return false
	}
	wire_creds := creds
	wire_creds.session_token = nil
	want, ok := ref_expected(method, authority, path, query, h.headers, wire_creds, region, hashes[0], dates[0], nil)
	return ok && want.signature == given
}

@(test)
test_integration_sign_then_verify_and_tamper :: proc(t: ^testing.T) {
	for token in ([]Maybe(string){nil, "sess+/=ion"}) {
		creds := test_creds(token)
		hs := [?]Header{{"Range", "bytes=0-9"}, {"X-Amz-Meta-Note", "  a   b\t"}, {"Content-Type", "text/plain"}}
		uri := "https://examplebucket.s3.amazonaws.com/a//b/%7E/..?z=1&a=%2F&a=2"
		req := Request{"PUT", uri, hs[:]}
		body := transmute([]byte)string("hello\x00world")
		head, err := sign_request(req, creds, "us-east-1", payload_body(body), T_2013_05_24)
		testing.expect_value(t, err, Error.None)
		defer signed_head_destroy(&head)

		auth := "examplebucket.s3.amazonaws.com"
		testing.expect(t, verify_signed_head(head, "PUT", auth, "/a//b/%7E/..", "z=1&a=%2F&a=2", creds, "us-east-1"))

		// A different secret, region, method, path, query or header must fail.
		bad := creds
		bad.secret_access_key = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEz"
		testing.expect(t, !verify_signed_head(head, "PUT", auth, "/a//b/%7E/..", "z=1&a=%2F&a=2", bad, "us-east-1"))
		testing.expect(t, !verify_signed_head(head, "PUT", auth, "/a//b/%7E/..", "z=1&a=%2F&a=2", creds, "us-east-2"))
		testing.expect(t, !verify_signed_head(head, "GET", auth, "/a//b/%7E/..", "z=1&a=%2F&a=2", creds, "us-east-1"))
		testing.expect(t, !verify_signed_head(head, "PUT", auth, "/a/b/%7E/..", "z=1&a=%2F&a=2", creds, "us-east-1"))
		testing.expect(t, !verify_signed_head(head, "PUT", auth, "/a//b/%7E/..", "z=1&a=%2F&a=3", creds, "us-east-1"))

		// Mutating any signed header value on a copy must be detected.
		for i in 0 ..< len(head.headers) {
			if eq_fold(head.headers[i].name, "authorization") {
				continue
			}
			copy_hs := make([]Header, len(head.headers), context.temp_allocator)
			copy(copy_hs, head.headers)
			copy_hs[i].value = strings.concatenate({copy_hs[i].value, "x"}, context.temp_allocator)
			tampered := Signed_Head{headers = copy_hs}
			testing.expectf(
				t,
				!verify_signed_head(tampered, "PUT", auth, "/a//b/%7E/..", "z=1&a=%2F&a=2", creds, "us-east-1"),
				"tampering with %q went undetected",
				head.headers[i].name,
			)
		}

		// Tamper with the Authorization field itself, and drop or add the token.
		auth_value := header_values(head, "authorization")[0]
		auth_tampers := [?][2]string {
			{ACCESS_ID, "AKIAXXXXXXXXXXXXXXXX"},
			{"/20130524/", "/20130523/"},
			{"/us-east-1/", "/us-east-2/"},
			{"/s3/aws4_request", "/s4/aws4_request"},
			{"SignedHeaders=", "SignedHeaders=a;"},
			{"Signature=", "Signature=0"},
		}
		for tp in auth_tampers {
			mutated, _ := strings.replace(auth_value, tp[0], tp[1], 1, context.temp_allocator)
			testing.expectf(t, mutated != auth_value, "tamper %q not applied", tp[0])
			copy_hs := make([]Header, len(head.headers), context.temp_allocator)
			copy(copy_hs, head.headers)
			for &h in copy_hs {
				if eq_fold(h.name, "authorization") {
					h.value = mutated
				}
			}
			testing.expectf(
				t,
				!verify_signed_head(Signed_Head{headers = copy_hs}, "PUT", auth, "/a//b/%7E/..", "z=1&a=%2F&a=2", creds, "us-east-1"),
				"authorization tamper %q went undetected",
				tp[0],
			)
		}
		kept := make([dynamic]Header, 0, len(head.headers), context.temp_allocator)
		for h in head.headers {
			if !eq_fold(h.name, "x-amz-security-token") {
				append(&kept, h)
			}
		}
		if len(kept) != len(head.headers) {
			testing.expect(t, !verify_signed_head(Signed_Head{headers = kept[:]}, "PUT", auth, "/a//b/%7E/..", "z=1&a=%2F&a=2", creds, "us-east-1"))
		} else {
			// No token was signed: a token the credentials lack must be refused.
			with_token := creds
			with_token.session_token = "unexpected"
			testing.expect(t, !verify_signed_head(head, "PUT", auth, "/a//b/%7E/..", "z=1&a=%2F&a=2", with_token, "us-east-1"))
		}
		free_all(context.temp_allocator)
	}
}

// Parse a presigned URL as a verifier would and recompute its signature.
@(private = "file")
verify_presigned :: proc(url: string, method: string, creds: Credentials, region: string) -> bool {
	scheme_end := strings.index(url, "://")
	if scheme_end < 0 {
		return false
	}
	rest := url[scheme_end + 3:]
	slash := strings.index_byte(rest, '/')
	qm := strings.index_byte(rest, '?')
	if slash < 0 || qm < 0 || qm < slash {
		return false
	}
	host, path, query := rest[:slash], rest[slash:qm], rest[qm + 1:]
	sigpos := strings.last_index(query, "&X-Amz-Signature=")
	if sigpos < 0 {
		return false
	}
	given := query[sigpos + len("&X-Amz-Signature="):]
	unsigned := query[:sigpos]
	if len(given) != 64 || strings.contains(unsigned, "X-Amz-Signature") {
		return false
	}
	cq, ok := ref_query(unsigned, true)
	cp, okp := ref_path(path)
	if !ok || !okp {
		return false
	}
	ts := ""
	for f in strings.split(unsigned, "&", context.temp_allocator) {
		if strings.has_prefix(f, "X-Amz-Date=") {
			ts = f[len("X-Amz-Date="):]
		}
	}
	if len(ts) != 16 {
		return false
	}
	// Every fixed parameter must be present exactly once with the value the
	// credentials and region imply, in wire (percent-encoded) form.
	cred_raw := fmt.aprintf("%s/%s/%s/s3/aws4_request", creds.access_key_id, ts[:8], region, allocator = context.temp_allocator)
	want_params := make([dynamic][2]string, 0, 6, context.temp_allocator)
	append(&want_params, [2]string{"X-Amz-Algorithm", "AWS4-HMAC-SHA256"})
	append(&want_params, [2]string{"X-Amz-Credential", ref_encode(cred_raw, false)})
	append(&want_params, [2]string{"X-Amz-SignedHeaders", "host"})
	if token, has := creds.session_token.?; has {
		append(&want_params, [2]string{"X-Amz-Security-Token", ref_encode(token, false)})
	}
	nparams := 0
	for f in strings.split(unsigned, "&", context.temp_allocator) {
		nparams += 1
		eq := strings.index_byte(f, '=')
		if eq < 0 {
			return false
		}
		for w in want_params {
			if f[:eq] == w[0] && f[eq + 1:] != w[1] {
				return false
			}
		}
		if f[:eq] == "X-Amz-Security-Token" && creds.session_token == nil {
			return false
		}
	}
	for w in want_params {
		count := 0
		for f in strings.split(unsigned, "&", context.temp_allocator) {
			if strings.has_prefix(f, strings.concatenate({w[0], "="}, context.temp_allocator)) {
				count += 1
			}
		}
		if count != 1 {
			return false
		}
	}
	// Algorithm, Credential, Date, Expires, SignedHeaders (+ Security-Token).
	if nparams != len(want_params) + 2 {
		return false
	}
	canonical := fmt.aprintf(
		"%s\n%s\n%s\nhost:%s\n\nhost\nUNSIGNED-PAYLOAD",
		method,
		cp,
		cq,
		host,
		allocator = context.temp_allocator,
	)
	ch := ref_sha256(transmute([]byte)canonical, 0)
	scope := fmt.aprintf("%s/%s/s3/aws4_request", ts[:8], region, allocator = context.temp_allocator)
	sts := fmt.aprintf("AWS4-HMAC-SHA256\n%s\n%s\n%s", ts, scope, ref_hex(ch[:]), allocator = context.temp_allocator)
	return ref_signature(creds.secret_access_key, ts, region, sts) == given
}

@(test)
test_integration_presign_then_verify_and_tamper :: proc(t: ^testing.T) {
	for token in ([]Maybe(string){nil, "a+/="}) {
		creds := test_creds(token)
		for addressing in ([]Addressing{.Path_Style, .Virtual_Host}) {
			ep := Endpoint{"http://localhost:9000/api///", "us-east-1", addressing}
			url, err := presign_url(ep, creds, "GET", "examplebucket", "dir/é 雪/a%2Fb+c.txt", 3600, T_2013_05_24)
			testing.expect_value(t, err, Error.None)
			defer presigned_url_destroy(url)

			testing.expect(t, verify_presigned(url, "GET", creds, "us-east-1"))
			testing.expect(t, !verify_presigned(url, "PUT", creds, "us-east-1"))
			testing.expect(t, !verify_presigned(url, "GET", creds, "us-west-1"))

			tampered, _ := strings.replace(url, "X-Amz-Expires=3600", "X-Amz-Expires=3601", 1, context.temp_allocator)
			testing.expect(t, !verify_presigned(tampered, "GET", creds, "us-east-1"))
			tampered, _ = strings.replace(tampered, "X-Amz-Expires=3601", "X-Amz-Expires=3600", 1, context.temp_allocator)
			tampered, _ = strings.replace(tampered, "dir/", "dim/", 1, context.temp_allocator)
			testing.expect(t, !verify_presigned(tampered, "GET", creds, "us-east-1"))

			// Each security-relevant parameter, the host and the signature.
			Tamper :: struct {
				from, to: string,
			}
			tampers := [?]Tamper {
				{"X-Amz-Algorithm=AWS4-HMAC-SHA256", "X-Amz-Algorithm=AWS4-HMAC-SHA257"},
				{"%2Fus-east-1%2F", "%2Fus-east-2%2F"},
				{ACCESS_ID, "AKIAXXXXXXXXXXXXXXXX"},
				{"X-Amz-Date=20130524", "X-Amz-Date=20130523"},
				{"X-Amz-SignedHeaders=host", "X-Amz-SignedHeaders=hosu"},
				{"X-Amz-Security-Token=a%2B%2F%3D", "X-Amz-Security-Token=a%2B%2F%3E"},
				{"X-Amz-Security-Token=", "X-Amz-Unrelated="},
				{"localhost", "localhosu"},
				{"&X-Amz-Signature=", "&X-Amz-Signature=0"},
			}
			for tp in tampers {
				if !strings.contains(url, tp.from) {
					// Token tampers only apply to the token-bearing iteration.
					testing.expectf(t, creds.session_token == nil && strings.contains(tp.from, "Token"), "tamper %q missing from %q", tp.from, url)
					continue
				}
				mutated, _ := strings.replace(url, tp.from, tp.to, 1, context.temp_allocator)
				testing.expectf(t, !verify_presigned(mutated, "GET", creds, "us-east-1"), "tamper %q went undetected", tp.from)
			}
			// A token injected into a token-less URL must also be refused.
			if creds.session_token == nil {
				with_token, _ := strings.replace(url, "&X-Amz-Signature=", "&X-Amz-Security-Token=x&X-Amz-Signature=", 1, context.temp_allocator)
				testing.expect(t, !verify_presigned(with_token, "GET", creds, "us-east-1"))
			}
			free_all(context.temp_allocator)
		}
	}
}

// ---------------------------------------------------------------------------
// Lifetime: results must own their bytes. Inputs are zeroed and freed BEFORE
// the results are inspected, so any aliasing shows up as corrupted output (or
// a tracking-allocator fault).

@(private = "file")
scrub :: proc(s: string) {
	if len(s) > 0 {
		mem.zero_explicit(raw_data(s), len(s))
	}
	delete(s)
}

@(test)
test_sign_result_survives_input_release :: proc(t: ^testing.T) {
	for token in ([]Maybe(string){nil, "sess+/=ion"}) {
		hs := make([]Header, 2)
		hs[0] = Header{strings.clone("Range"), strings.clone("bytes=0-9")}
		hs[1] = Header{strings.clone("X-Amz-Meta-Note"), strings.clone("  a   b\t")}
		method := strings.clone("PUT")
		uri := strings.clone("https://examplebucket.s3.amazonaws.com/a//b/%7E/..?z=1&a=%2F&a=2")
		region := strings.clone("us-east-1")
		key_id := strings.clone(ACCESS_ID)
		secret := strings.clone(SECRET)
		tok_copy: Maybe(string)
		if tk, has := token.?; has {
			tok_copy = strings.clone(tk)
		}
		body := make([]byte, 11)
		copy(body, "hello\x00world")

		creds := Credentials{access_key_id = key_id, secret_access_key = secret, session_token = tok_copy}
		head, err := sign_request(Request{method, uri, hs}, creds, region, payload_body(body), T_2013_05_24)
		testing.expect_value(t, err, Error.None)

		// Release and scrub every input and scratch before inspecting.
		for h in hs {
			scrub(h.name)
			scrub(h.value)
		}
		delete(hs)
		scrub(method)
		scrub(uri)
		scrub(region)
		scrub(key_id)
		scrub(secret)
		if tk, has := tok_copy.?; has {
			scrub(tk)
		}
		mem.zero_explicit(raw_data(body), len(body))
		delete(body)

		testing.expect(
			t,
			verify_signed_head(head, "PUT", "examplebucket.s3.amazonaws.com", "/a//b/%7E/..", "z=1&a=%2F&a=2", test_creds(token), "us-east-1"),
		)
		signed_head_destroy(&head)
		free_all(context.temp_allocator)
	}
}

@(test)
test_presign_result_survives_input_release :: proc(t: ^testing.T) {
	for token in ([]Maybe(string){nil, "a+/="}) {
		ep_url := strings.clone("http://localhost:9000/api///")
		region := strings.clone("us-east-1")
		bucket := strings.clone("examplebucket")
		key := strings.clone("dir/é 雪/a%2Fb+c.txt")
		method := strings.clone("GET")
		key_id := strings.clone(ACCESS_ID)
		secret := strings.clone(SECRET)
		tok_copy: Maybe(string)
		if tk, has := token.?; has {
			tok_copy = strings.clone(tk)
		}
		creds := Credentials{access_key_id = key_id, secret_access_key = secret, session_token = tok_copy}
		url, err := presign_url(Endpoint{ep_url, region, .Path_Style}, creds, method, bucket, key, 3600, T_2013_05_24)
		testing.expect_value(t, err, Error.None)

		scrub(ep_url)
		scrub(region)
		scrub(bucket)
		scrub(key)
		scrub(method)
		scrub(key_id)
		scrub(secret)
		if tk, has := tok_copy.?; has {
			scrub(tk)
		}

		testing.expect(t, verify_presigned(url, "GET", test_creds(token), "us-east-1"))
		presigned_url_destroy(url)
		free_all(context.temp_allocator)
	}
}

// ---------------------------------------------------------------------------
// Edge cases: endpoints, whitespace

@(test)
test_presign_endpoint_edge_cases :: proc(t: ^testing.T) {
	creds := test_creds()
	for bad in ([]string{"https://s3.example.com/api/%GG", "https://s3.example.com/?", "https://s3.example.com/?a=b", "ftp://s3.example.com"}) {
		url, err := presign_url(Endpoint{bad, "us-east-1", .Path_Style}, creds, "GET", "examplebucket", "k", 60, T_2013_05_24)
		testing.expectf(t, err != Error.None, "endpoint %q must be rejected", bad)
		testing.expect_value(t, url, "")
	}
	url, err := presign_url(Endpoint{"HTTPS://s3.amazonaws.com", "us-east-1", .Path_Style}, creds, "GET", "examplebucket", "k", 60, T_2013_05_24)
	testing.expect_value(t, err, Error.None)
	testing.expect(t, strings.has_prefix(url, "https://s3.amazonaws.com/examplebucket/k?"))
	testing.expect(t, verify_presigned(url, "GET", creds, "us-east-1"))
	presigned_url_destroy(url)
	free_all(context.temp_allocator)
}

@(test)
test_sign_collapses_only_ascii_whitespace :: proc(t: ^testing.T) {
	creds := test_creds()
	// U+00A0 is two bytes; only SP and HTAB are collapsed, so it must survive.
	hs := [?]Header{{"X-Amz-Meta-Note", "\t a   \t b  "}}
	head, err := sign_request(
		Request{"GET", "https://examplebucket.s3.amazonaws.com/k", hs[:]},
		creds,
		"us-east-1",
		payload_unsigned(),
		T_2013_05_24,
	)
	testing.expect_value(t, err, Error.None)
	testing.expect(t, verify_signed_head(head, "GET", "examplebucket.s3.amazonaws.com", "/k", "", creds, "us-east-1"))
	signed_head_destroy(&head)
	free_all(context.temp_allocator)
}

// ---------------------------------------------------------------------------
// Metamorphic and determinism checks

@(test)
test_header_order_does_not_change_signature :: proc(t: ^testing.T) {
	base := [?]Header{{"A-One", "1"}, {"b-two", "2"}, {"C-Three", "3"}, {"x-four", "4"}}
	req := Request{"GET", "https://example.com/p?x=1&y=2", nil}
	var_sig: string
	for rot in 0 ..< len(base) {
		rotated: [4]Header
		for i in 0 ..< 4 {
			rotated[i] = base[(i + rot) % 4]
		}
		req.headers = rotated[:]
		trace: Trace
		h, err := sign_impl(req, test_creds(), "us-east-1", payload_unsigned(), T_2013_05_24, context.allocator, &trace)
		testing.expect_value(t, err, Error.None)
		if rot == 0 {
			var_sig = strings.clone(trace.signature, context.temp_allocator)
		} else {
			testing.expect_value(t, trace.signature, var_sig)
		}
		signed_head_destroy(&h)
		trace_destroy(&trace)
	}
}

@(test)
test_sign_is_deterministic_and_leaves_inputs_intact :: proc(t: ^testing.T) {
	hs := make([]Header, 3)
	defer delete(hs)
	hs[0] = Header{strings.clone("Range"), strings.clone("bytes=0-9")}
	hs[1] = Header{strings.clone("X-Amz-Date"), strings.clone("stale")}
	hs[2] = Header{strings.clone("Authorization"), strings.clone("old")}
	defer for h in hs {
		delete(h.name)
		delete(h.value)
	}
	uri := strings.clone("https://examplebucket.s3.amazonaws.com/test.txt?b=2&a=1")
	defer delete(uri)

	req := Request{"GET", uri, hs}
	first, e1 := sign_request(req, test_creds(), "us-east-1", payload_unsigned(), T_2013_05_24)
	second, e2 := sign_request(req, test_creds(), "us-east-1", payload_unsigned(), T_2013_05_24)
	// A different allocator must give identical bytes.
	third, e3 := sign_request(req, test_creds(), "us-east-1", payload_unsigned(), T_2013_05_24, context.temp_allocator)
	testing.expect_value(t, e1, Error.None)
	testing.expect_value(t, e2, Error.None)
	testing.expect_value(t, e3, Error.None)
	defer signed_head_destroy(&first)
	defer signed_head_destroy(&second)

	testing.expect_value(t, len(first.headers), len(second.headers))
	testing.expect_value(t, len(first.headers), len(third.headers))
	for i in 0 ..< len(first.headers) {
		testing.expect_value(t, first.headers[i], second.headers[i])
		testing.expect_value(t, first.headers[i], third.headers[i])
		// Results own their strings: no aliasing of the caller's storage.
		testing.expect(t, raw_data(first.headers[i].value) != raw_data(second.headers[i].value))
	}
	testing.expect_value(t, hs[1].value, "stale")
	testing.expect_value(t, hs[2].value, "old")
	testing.expect_value(t, hs[0].name, "Range")
	testing.expect_value(t, uri, "https://examplebucket.s3.amazonaws.com/test.txt?b=2&a=1")
	free_all(context.temp_allocator)
}

// ---------------------------------------------------------------------------
// Boundaries

@(test)
test_boundary_bucket_and_key_limits :: proc(t: ^testing.T) {
	creds := test_creds()
	ep := Endpoint{"https://s3.example.org", "us-east-1", .Path_Style}
	ok_bucket :: proc(t: ^testing.T, ep: Endpoint, creds: Credentials, bucket, key: string, want: Error) {
		url, err := presign_url(ep, creds, "GET", bucket, key, 60, 0)
		testing.expectf(t, err == want, "bucket len %d key len %d: got %v want %v", len(bucket), len(key), err, want)
		if err == .None {
			presigned_url_destroy(url)
		}
	}
	b63 := strings.repeat("b", 63, context.temp_allocator)
	b64 := strings.repeat("b", 64, context.temp_allocator)
	ok_bucket(t, ep, creds, "abc", "k", .None)
	ok_bucket(t, ep, creds, "ab", "k", .Invalid_Bucket)
	ok_bucket(t, ep, creds, b63, "k", .None)
	ok_bucket(t, ep, creds, b64, "k", .Invalid_Bucket)
	ok_bucket(t, ep, creds, "Abc", "k", .Invalid_Bucket)
	ok_bucket(t, ep, creds, "a..b", "k", .Invalid_Bucket)
	ok_bucket(t, ep, creds, "-ab", "k", .Invalid_Bucket)
	ok_bucket(t, ep, creds, "192.168.0.1", "k", .Invalid_Bucket)

	k1024 := strings.repeat("k", 1024, context.temp_allocator)
	k1025 := strings.repeat("k", 1025, context.temp_allocator)
	two_byte := strings.repeat("\xc3\xa9", 512, context.temp_allocator)
	two_byte_over := strings.concatenate({two_byte, "k"}, context.temp_allocator)
	ok_bucket(t, ep, creds, "abc", k1024, .None)
	ok_bucket(t, ep, creds, "abc", k1025, .Invalid_Key)
	ok_bucket(t, ep, creds, "abc", two_byte, .None)
	ok_bucket(t, ep, creds, "abc", two_byte_over, .Invalid_Key)
	ok_bucket(t, ep, creds, "abc", "", .Invalid_Key)
	ok_bucket(t, ep, creds, "abc", "a\x00b", .Invalid_Key)
	ok_bucket(t, ep, creds, "abc", "a\xffb", .Invalid_Key) // not UTF-8
	ok_bucket(t, ep, creds, "abc", "a\xc0\x80b", .Invalid_Key) // overlong NUL

	// Worst-case threefold expansion: 1024 bytes that all need escaping.
	plus := strings.repeat("+", 1024, context.temp_allocator)
	url, err := presign_url(ep, creds, "GET", "abc", plus, 60, 0)
	testing.expect_value(t, err, Error.None)
	defer presigned_url_destroy(url)
	testing.expect(t, strings.contains(url, strings.concatenate({"/abc/", strings.repeat("%2B", 1024, context.temp_allocator), "?"}, context.temp_allocator)))
	free_all(context.temp_allocator)
}

@(test)
test_boundary_large_inputs :: proc(t: ^testing.T) {
	// 1 MiB body, 600 headers (duplicates), 64 KiB header value, long path.
	body := make([]byte, 1 << 20)
	defer delete(body)
	for i in 0 ..< len(body) {
		body[i] = byte(i * 31 + 7)
	}
	hs := make([]Header, 600)
	defer delete(hs)
	for i in 0 ..< len(hs) {
		hs[i] = Header{"X-Dup" if i % 2 == 0 else "x-dup", "v"}
	}
	long := strings.repeat("a ", 32 * 1024, context.temp_allocator)
	hs[0].value = long
	path := strings.repeat("/seg", 20_000, context.temp_allocator)
	uri := strings.concatenate({"https://example.com", path}, context.temp_allocator)

	trace: Trace
	head, err := sign_impl(Request{"PUT", uri, hs}, test_creds(), "us-east-1", payload_body(body), 0, context.allocator, &trace)
	testing.expect_value(t, err, Error.None)
	if err == .None {
		d := ref_sha256(body, 4097)
		testing.expect(t, strings.has_suffix(trace.canonical_request, ref_hex(d[:])))
		// 600 duplicates fold into one line of 600 comma-joined values, with the
		// first value collapsed to "a a a ... a".
		testing.expect(t, strings.contains(trace.canonical_request, "x-dup:a a a"))
		testing.expect_value(t, len(header_values(head, "x-dup")), 600)
		signed_head_destroy(&head)
		trace_destroy(&trace)
	}
	free_all(context.temp_allocator)
}

@(test)
test_boundary_expiry_and_time_extremes :: proc(t: ^testing.T) {
	ep := Endpoint{"https://s3.example.org", "us-east-1", .Virtual_Host}
	for e in ([]u64{1, 2, 604_799, 604_800}) {
		url, err := presign_url(ep, test_creds(), "GET", "abc", "k", e, 0)
		testing.expect_value(t, err, Error.None)
		presigned_url_destroy(url)
	}
	for e in ([]u64{0, 604_801, 1 << 32, max(u64)}) {
		url, err := presign_url(ep, test_creds(), "GET", "abc", "k", e, 0)
		testing.expect_value(t, err, Error.Invalid_Expiry)
		testing.expect_value(t, url, "")
	}
	for s in ([]i64{MIN_UNIX_SECONDS, MAX_UNIX_SECONDS}) {
		url, err := presign_url(ep, test_creds(), "GET", "abc", "k", 60, s)
		testing.expect_value(t, err, Error.None)
		presigned_url_destroy(url)
	}
	for s in ([]i64{MIN_UNIX_SECONDS - 1, MAX_UNIX_SECONDS + 1, min(i64), max(i64)}) {
		url, err := presign_url(ep, test_creds(), "GET", "abc", "k", 60, s)
		testing.expect_value(t, err, Error.Invalid_Time)
		testing.expect_value(t, url, "")
	}
}

@(test)
test_boundary_error_strings_do_not_echo_inputs :: proc(t: ^testing.T) {
	secret_marker := "S3CR3T-MARKER"
	creds := Credentials{ACCESS_ID, secret_marker, "tok\r\nSECRET-TOKEN"}
	_, err := sign_request(Request{"GET", "https://h.example/", nil}, creds, "us-east-1", payload_unsigned(), 0)
	testing.expect_value(t, err, Error.Invalid_Token)
	msg := error_string(err)
	testing.expect(t, !strings.contains(msg, "SECRET"))
	testing.expect(t, !strings.contains(msg, "S3CR3T"))
	for e in Error {
		s := error_string(e)
		testing.expect(t, len(s) > 0 && s != "unknown error")
	}
}

// ---------------------------------------------------------------------------
// Allocation failure injection

@(private)
Fail_Allocator :: struct {
	backing:   mem.Allocator,
	remaining: int,
	failed:    bool,
}

fail_allocator_proc :: proc(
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
	fa := (^Fail_Allocator)(allocator_data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if fa.remaining <= 0 {
			fa.failed = true
			return nil, .Out_Of_Memory
		}
		fa.remaining -= 1
	}
	return fa.backing.procedure(fa.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Fail the Nth allocation for every N until the call succeeds. Each failure
// must return .Allocation, no output, and leave zero live allocations.
@(test)
test_allocation_failure_sign_request :: proc(t: ^testing.T) {
	hs := [?]Header{{"Range", "bytes=0-9"}, {"X-Amz-Meta-A", " a  b "}, {"Authorization", "old"}}
	req := Request{"GET", "https://examplebucket.s3.amazonaws.com/a/%7E/b?z=1&a=2&a=1", hs[:]}
	body := transmute([]byte)string("payload")

	// Baseline from the ordinary allocator.
	want, werr := sign_request(req, test_creds("tok"), "us-east-1", payload_body(body), T_2013_05_24)
	testing.expect_value(t, werr, Error.None)
	defer signed_head_destroy(&want)

	succeeded := false
	for n in 0 ..< 2000 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		fa := Fail_Allocator {
			backing   = mem.tracking_allocator(&track),
			remaining = n,
		}
		a := mem.Allocator {
			procedure = fail_allocator_proc,
			data      = &fa,
		}
		head, err := sign_request(req, test_creds("tok"), "us-east-1", payload_body(body), T_2013_05_24, a)
		if err == .None {
			testing.expect_value(t, len(head.headers), len(want.headers))
			for i in 0 ..< len(head.headers) {
				testing.expect_value(t, head.headers[i], want.headers[i])
			}
			signed_head_destroy(&head)
			succeeded = true
		} else {
			testing.expect_value(t, err, Error.Allocation)
			testing.expect(t, head.headers == nil)
			testing.expect(t, fa.failed)
		}
		testing.expectf(t, len(track.allocation_map) == 0, "n=%d: %d live allocations after return", n, len(track.allocation_map))
		testing.expect_value(t, len(track.bad_free_array), 0)
		mem.tracking_allocator_destroy(&track)
		if succeeded {
			break
		}
	}
	testing.expect(t, succeeded, "never succeeded within 2000 allocations")
	// Inputs untouched.
	testing.expect_value(t, hs[2].value, "old")
}

@(test)
test_allocation_failure_presign_url :: proc(t: ^testing.T) {
	ep := Endpoint{"http://localhost:9000/api///", "us-east-1", .Virtual_Host}
	want, werr := presign_url(ep, test_creds("a+/="), "PUT", "examplebucket", "dir/é.txt", 900, T_2013_05_24)
	testing.expect_value(t, werr, Error.None)
	defer presigned_url_destroy(want)

	succeeded := false
	for n in 0 ..< 2000 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		fa := Fail_Allocator {
			backing   = mem.tracking_allocator(&track),
			remaining = n,
		}
		a := mem.Allocator {
			procedure = fail_allocator_proc,
			data      = &fa,
		}
		url, err := presign_url(ep, test_creds("a+/="), "PUT", "examplebucket", "dir/é.txt", 900, T_2013_05_24, a)
		if err == .None {
			testing.expect_value(t, url, want)
			presigned_url_destroy(url, a)
			succeeded = true
		} else {
			testing.expect_value(t, err, Error.Allocation)
			testing.expect_value(t, url, "")
		}
		testing.expectf(t, len(track.allocation_map) == 0, "n=%d: %d live allocations after return", n, len(track.allocation_map))
		testing.expect_value(t, len(track.bad_free_array), 0)
		mem.tracking_allocator_destroy(&track)
		if succeeded {
			break
		}
	}
	testing.expect(t, succeeded, "never succeeded within 2000 allocations")
}

// Rejected inputs must not allocate anything that survives.
@(test)
test_rejections_leave_no_live_allocations :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)

	bad_hs := [?]Header{{"X-Ok", "v\r\nX-Evil: 1"}}
	_, e1 := sign_request(Request{"GET", "https://h.example/", bad_hs[:]}, test_creds(), "us-east-1", payload_unsigned(), 0, a)
	_, e2 := sign_request(Request{"GET", "https://h.example/%zz", nil}, test_creds(), "us-east-1", payload_unsigned(), 0, a)
	_, e3 := sign_request(Request{"GET", "/no-host", nil}, test_creds(), "us-east-1", payload_unsigned(), 0, a)
	_, e4 := sign_request(Request{"GET", "https://h.example/", nil}, test_creds(), "us-east-1", payload_exact_digest("xyz"), 0, a)
	_, e5 := presign_url(Endpoint{"ftp://h.example", "us-east-1", .Path_Style}, test_creds(), "GET", "abc", "k", 60, 0, a)
	testing.expect_value(t, e1, Error.Invalid_Header_Value)
	testing.expect_value(t, e2, Error.Invalid_Escape)
	testing.expect_value(t, e3, Error.Missing_Host)
	testing.expect_value(t, e4, Error.Invalid_Payload_Digest)
	testing.expect_value(t, e5, Error.Invalid_Endpoint)
	testing.expect_value(t, len(track.allocation_map), 0)
}

// The conversion as it stood here before odin/calendar.
@(private = "file")
former_civil :: proc(days: i64) -> (year, month, day: i64) {
	z := days + 719_468
	era := z / 146_097
	if z < 0 { era = (z - 146_096) / 146_097 }
	doe := z - era * 146_097
	yoe := (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
	year = yoe + era * 400
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	day = doy - (153 * mp + 2) / 5 + 1
	month = mp + 3 if mp < 10 else mp - 9
	if month <= 2 { year += 1 }
	return
}

@(test)
test_diff_civil_from_days_as_before :: proc(t: ^testing.T) {
	r := Rng{s = 12345}
	for i in 0 ..< 10_000 {
		days := (i64(rng_n(&r, 1 << 30)) << 30 | i64(rng_n(&r, 1 << 30))) >> uint(i % 60)
		if i % 2 == 1 { days = -days }
		y, m, d := civil_from_days(days)
		wy, wm, wd := former_civil(days)
		if !testing.expectf(t, y == wy && m == wm && d == wd, "day %d: %d-%d-%d", days, y, m, d) { return }
	}
	y, m, d := civil_from_days(-719_528)
	testing.expect(t, y == 0 && m == 1 && d == 1)
	y, m, d = civil_from_days(2_932_896)
	testing.expect(t, y == 9999 && m == 12 && d == 31)
}
