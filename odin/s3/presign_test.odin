#+test
package s3

import "core:strings"
import "core:testing"
import "../sigv4"

PRESIGN_CLOCK :: i64(1767225600) // 20260101T000000Z

// before_query is the part of a URL that names the object.
@(private = "file")
before_query :: proc(url: string) -> string {
	at := strings.index_byte(url, '?')
	return url[:at] if at >= 0 else url
}

// U2: path and object are those of the client's own request.
@(test)
test_presign_names_the_object_of_the_client :: proc(t: ^testing.T) {
	Case :: struct {
		endpoint: string,
		virtual:  bool,
	}
	for cs in ([]Case {
		{"http://127.0.0.1:9", false},
		{"https://s3.example.com", true},
		{"https://s3.example.com:8443/base/", true},
		{"https://[::1]:9000/a%2Fb", false},
	}) {
		for addressing in Addressing {
			if addressing == .Virtual_Host && !cs.virtual { continue }
			cfg := test_config()
			cfg.endpoint = cs.endpoint
			cfg.addressing = addressing
			s: Script
			c := new_client(t, &s, cfg)
			defer client_destroy(&c)
			for bucket in ([]string{"example-bucket", "a.b"}) {
				for key in ([]string{"k", "a b/猫?x=1&y#z", "a//b/", "%41+~"}) {
					for method in Presign_Method {
						url, e := presign_object(&c, method, bucket, key, 60)
						defer delete(url, c.allocator)
						target, te := build_target(c.parts, c.addressing, bucket, key, nil, c.allocator)
						defer target_destroy(&target, c.allocator)
						testing.expect(t, e == .None && te == .None)
						testing.expectf(t, before_query(url) == target.uri, "%s, want %s", before_query(url), target.uri)
					}
				}
			}
			testing.expect_value(t, len(s.captured), 0)
		}
	}
}

// Other programs send the host in lower case and leave out the default port.
@(test)
test_presign_spells_the_host_as_others_send_it :: proc(t: ^testing.T) {
	Case :: struct {
		endpoint:   string,
		addressing: Addressing,
		want:       string,
	}
	for cs in ([]Case {
		{"https://S3.Example.COM:443/Base", .Path_Style, "https://s3.example.com/Base/example-bucket/Key"},
		{"HTTPS://S3.Example.COM:443/Base//", .Virtual_Host, "https://example-bucket.s3.example.com/Base/Key"},
		{"http://127.0.0.1:80", .Path_Style, "http://127.0.0.1/example-bucket/Key"},
		{"https://s3.example.com:80", .Path_Style, "https://s3.example.com:80/example-bucket/Key"},
		{"http://127.0.0.1:443", .Path_Style, "http://127.0.0.1:443/example-bucket/Key"},
		{"https://s3.example.com:65535", .Path_Style, "https://s3.example.com:65535/example-bucket/Key"},
		{"https://[2001:DB8::A]:443", .Path_Style, "https://[2001:db8::a]/example-bucket/Key"},
	}) {
		cfg := test_config()
		cfg.endpoint = cs.endpoint
		cfg.addressing = cs.addressing
		s: Script
		c := new_client(t, &s, cfg)
		defer client_destroy(&c)
		url, e := presign_object(&c, .Get, "example-bucket", "Key", 60)
		defer delete(url, c.allocator)
		testing.expect_value(t, e, Error.None)
		testing.expect_value(t, before_query(url), cs.want)
		testing.expect_value(t, c.endpoint, cs.endpoint) // the client's own requests keep it
	}
}

@(test)
test_presign_query :: proc(t: ^testing.T) {
	for with_token in ([]bool{false, true}) {
		cfg := test_config()
		if !with_token { cfg.credentials.session_token = nil }
		s: Script
		c := new_client(t, &s, cfg)
		defer client_destroy(&c)
		url, e := presign_object(&c, .Get, "example-bucket", "k", 3600)
		defer delete(url, c.allocator)
		testing.expect_value(t, e, Error.None)
		names, values: [dynamic]string
		names.allocator, values.allocator = context.temp_allocator, context.temp_allocator
		rest := url[len(before_query(url)) + 1:]
		for pair in strings.split_iterator(&rest, "&") {
			name, _, value := strings.partition(pair, "=")
			append(&names, name)
			append(&values, value)
		}
		want := []string{"X-Amz-Algorithm", "X-Amz-Credential", "X-Amz-Date", "X-Amz-Expires", "X-Amz-SignedHeaders", "X-Amz-Security-Token", "X-Amz-Signature"}
		if !with_token { want = []string{"X-Amz-Algorithm", "X-Amz-Credential", "X-Amz-Date", "X-Amz-Expires", "X-Amz-SignedHeaders", "X-Amz-Signature"} }
		if !testing.expect_value(t, len(names), len(want)) { continue }
		for name, i in want { testing.expect_value(t, names[i], name) }
		testing.expect_value(t, values[0], "AWS4-HMAC-SHA256")
		testing.expect_value(t, values[1], "EXAMPLE%2F20260101%2Fap-northeast-1%2Fs3%2Faws4_request")
		testing.expect_value(t, values[2], "20260101T000000Z")
		testing.expect_value(t, values[3], "3600")
		testing.expect_value(t, values[4], "host")
		if with_token { testing.expect_value(t, values[5], "opaque%2F%2B%3D%3D") }
		testing.expect_value(t, len(values[len(want) - 1]), 64)
		testing.expect(t, !strings.contains(url, "fixture-only"))
	}
}

@(test)
test_presign_lifetime :: proc(t: ^testing.T) {
	testing.expect_value(t, MAX_PRESIGN_SECONDS, 604800)
	s: Script
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)
	Case :: struct {
		seconds: u64,
		text:    string, // "" when refused
	}
	for cs in ([]Case{{0, ""}, {1, "&X-Amz-Expires=1&"}, {604800, "&X-Amz-Expires=604800&"}, {604801, ""}, {max(u64), ""}}) {
		f := Failure{effect = .Committed}
		defer failure_destroy(&f)
		url, e := presign_object(&c, .Put, "example-bucket", "k", cs.seconds, &f)
		defer delete(url, c.allocator)
		testing.expect_value(t, e, Error.None if cs.text != "" else Error.Invalid_Input)
		if cs.text != "" {
			testing.expect(t, strings.contains(url, cs.text))
		} else {
			testing.expect(t, url == "" && f.err == e && f.operation == .Put_Object && f.attempts == 0 && f.effect == .None)
		}
	}
}

// U1: a URL needs the capability of the operation, for every set.
@(test)
test_presign_needs_the_capability :: proc(t: ^testing.T) {
	needs := [Presign_Method]Capability{.Get = .Read, .Head = .Read, .Put = .Write, .Delete = .Delete}
	operations := [Presign_Method]Operation{.Get = .Get_Object, .Head = .Head_Object, .Put = .Put_Object, .Delete = .Delete_Object}
	verbs := [Presign_Method]string{.Get = "GET", .Head = "HEAD", .Put = "PUT", .Delete = "DELETE"}
	for bits in 0 ..< 32 {
		caps: Capabilities
		for cap in Capability { if bits & (1 << uint(cap)) != 0 { caps += {cap} } }
		cfg := test_config()
		cfg.capabilities = caps
		s: Script
		c := new_client(t, &s, cfg)
		defer client_destroy(&c)
		for method in Presign_Method {
			f := Failure{effect = .Committed}
			defer failure_destroy(&f)
			url, e := presign_object(&c, method, "example-bucket", "k", 60, &f)
			defer delete(url, c.allocator)
			if needs[method] in caps {
				place := sigv4.Endpoint{"http://127.0.0.1:9", "ap-northeast-1", .Path_Style}
				want, _ := sigv4.presign_url(place, {"EXAMPLE", "fixture-only", TEST_TOKEN}, verbs[method], "example-bucket", "k", 60, PRESIGN_CLOCK)
				defer sigv4.presigned_url_destroy(want)
				testing.expectf(t, e == .None && url == want, "%v with %v: %v", method, caps, e)
			} else {
				testing.expectf(t, e == .Policy_Denied && url == "", "%v with %v: %v", method, caps, e)
				testing.expect(t, f.err == e && f.operation == operations[method] && f.attempts == 0 && f.effect == .None)
			}
		}
		testing.expect_value(t, len(s.captured), 0)
	}
}

// Every check fails at first. They are repaired one after the other, in the order of the design.
@(test)
test_presign_order_of_the_checks :: proc(t: ^testing.T) {
	label := strings.repeat("h", 57, context.temp_allocator)
	host := strings.concatenate({label, ".", label, ".", label, ".", label, ".example"}, context.temp_allocator)
	testing.expect_value(t, len("example-bucket.") + len(host), 254)
	wants := [?]Error{.Policy_Denied, .Invalid_Credentials, .Invalid_Input, .Invalid_Bucket, .Invalid_Key, .Clock, .Clock, .Invalid_Endpoint, .None}
	for want, repaired in wants {
		cfg := test_config()
		cfg.endpoint = strings.concatenate({"https://", host if repaired < 8 else host[1:]}, context.temp_allocator)
		cfg.addressing = .Virtual_Host
		cfg.capabilities = Capabilities{.Write} if repaired < 1 else Capabilities{.Read}
		if repaired < 2 {
			cfg.auth = .Anonymous
			cfg.credentials = {}
		}
		s := Script{clocks = []i64{253402300800 if repaired < 7 else 253402300799}, clock_fail_at = 1 if repaired < 6 else 0}
		c := new_client(t, &s, cfg)
		defer client_destroy(&c)
		f := Failure{effect = .Committed}
		defer failure_destroy(&f)
		url, e := presign_object(
			&c, .Get,
			"B" if repaired < 4 else "example-bucket",
			"" if repaired < 5 else "k",
			0 if repaired < 3 else 60,
			&f,
		)
		defer delete(url, c.allocator)
		testing.expectf(t, e == want, "%d repaired: %v, want %v", repaired, e, want)
		testing.expect_value(t, len(s.captured), 0)
		testing.expect(t, s.clock_calls == 0 || repaired >= 5)
		if want == .None { continue }
		testing.expect(t, url == "" && f.err == want && f.operation == .Get_Object && f.attempts == 0 && f.effect == .None)
		testing.expect(t, f.code == "" && f.request_id == "" && f.status == 0)
	}
	s: Script
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)
	long := strings.repeat("k", 1025, context.temp_allocator)
	_, e := presign_object(&c, .Get, "example-bucket", long, 60)
	testing.expect_value(t, e, Error.Invalid_Key)
	url, e2 := presign_object(&c, .Get, "example-bucket", long[:1024], 60)
	testing.expect_value(t, e2, Error.None)
	delete(url, c.allocator)
}

@(test)
test_presign_allocation_sweep :: proc(t: ^testing.T) {
	s: Script
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)
	plain := c.allocator
	for k in 1 ..= 400 {
		fault := Fault{fail_at = k, inner = plain}
		c.allocator = fault_allocator(&fault)
		f: Failure
		url, e := presign_object(&c, .Get, "example-bucket", "a b/猫", 60, &f)
		failure_destroy(&f)
		c.allocator = plain
		if fault.count < k {
			testing.expectf(t, e == .None && url != "" && k > 10, "%v after %d allocations", e, k)
			delete(url, plain)
			return
		}
		testing.expectf(t, e == .Allocation && url == "", "fault %d gave %v", k, e)
	}
	testing.expect(t, false, "the sweep did not end")
}
