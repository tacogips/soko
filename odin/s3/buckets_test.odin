#+test
package s3

import "core:strings"
import "core:testing"
import "../../vendor/odin-http-client/odin/http"
import "../s3xml"

@(private = "file")
Bucket_Call :: enum {
	Create,
	Delete,
	List,
}

@(private = "file")
TWO_BUCKETS :: "<ListAllMyBucketsResult><Owner><ID>o</ID></Owner><Buckets><Bucket><Name>zeta</Name><CreationDate>2026-01-01T00:00:00.000Z</CreationDate></Bucket><Bucket><Name>alpha</Name><CreationDate>later</CreationDate></Bucket></Buckets></ListAllMyBucketsResult>"

@(private = "file")
admin_config :: proc() -> Config {
	cfg := test_config()
	cfg.capabilities = ALL_CAPABILITIES + {.Admin}
	return cfg
}

@(private = "file")
call_bucket :: proc(c: ^Client, call: Bucket_Call, bucket: string, f: ^Failure = nil) -> Error {
	switch call {
	case .Create:
		return create_bucket(c, bucket, f)
	case .Delete:
		return delete_bucket(c, bucket, f)
	case .List:
	}
	r, e := list_buckets(c, f)
	s3xml.destroy_list_buckets(&r, c.allocator)
	return e
}

@(test)
test_bucket_requests :: proc(t: ^testing.T) {
	Case :: struct {
		endpoint:   string,
		addressing: Addressing,
		bucket:     string, // the URI of PUT and DELETE
		service:    string, // the URI of the list
		host:       string, // of the list
	}
	for cs in ([]Case {
		{"http://127.0.0.1:9", .Path_Style, "http://127.0.0.1:9/example-bucket", "http://127.0.0.1:9/", "127.0.0.1:9"},
		{"https://s3.example.com", .Path_Style, "https://s3.example.com/example-bucket", "https://s3.example.com/", "s3.example.com"},
		{"https://s3.example.com/base/", .Path_Style, "https://s3.example.com/base/example-bucket", "https://s3.example.com/base", "s3.example.com"},
		{"https://s3.example.com", .Virtual_Host, "https://example-bucket.s3.example.com/", "https://s3.example.com/", "s3.example.com"},
		{"https://s3.example.com/base", .Virtual_Host, "https://example-bucket.s3.example.com/base", "https://s3.example.com/base", "s3.example.com"},
	}) {
		cfg := admin_config()
		cfg.endpoint = cs.endpoint
		cfg.addressing = cs.addressing
		s := Script{steps = []Step{ok_step(200), ok_step(200), ok_step(204), ok_step(200, nil, TWO_BUCKETS)}}
		c := new_client(t, &s, cfg)
		defer client_destroy(&c)
		testing.expect_value(t, head_bucket(&c, "example-bucket"), Error.None)
		for call in Bucket_Call { testing.expect_value(t, call_bucket(&c, call, "example-bucket"), Error.None) }
		if !testing.expect_value(t, len(s.captured), 4) { continue }
		methods := [?]http.Method{.HEAD, .PUT, .DELETE, .GET}
		for sent, i in s.captured {
			testing.expect_value(t, sent.method, methods[i])
			testing.expect_value(t, sent.uri, cs.bucket if i < 3 else cs.service)
			testing.expect_value(t, len(sent.body), 0)
			testing.expect_value(t, field_of(sent.fields, "x-amz-content-sha256"), EMPTY_SHA256_HEX)
			testing.expect(t, strings.has_prefix(signed_names(sent), "host;"))
		}
		testing.expect_value(t, field_of(s.captured[3].fields, "host"), cs.host)
	}
}

// U3, for every set of capabilities.
@(test)
test_bucket_capabilities :: proc(t: ^testing.T) {
	for bits in 0 ..< 32 {
		caps: Capabilities
		for cap in Capability { if bits & (1 << uint(cap)) != 0 { caps += {cap} } }
		cfg := test_config()
		cfg.capabilities = caps
		for call in Bucket_Call {
			s := Script{steps = []Step{ok_step(200, nil, TWO_BUCKETS)}}
			c := new_client(t, &s, cfg)
			defer client_destroy(&c)
			f := Failure{effect = .Committed}
			defer failure_destroy(&f)
			allowed := (.List if call == .List else Capability.Admin) in caps
			e := call_bucket(&c, call, "example-bucket", &f)
			testing.expectf(t, e == (.None if allowed else .Policy_Denied), "%v with %v: %v", call, caps, e)
			testing.expect_value(t, len(s.captured), 1 if allowed else 0)
			testing.expect(t, allowed || (f.err == e && f.effect == .None && f.attempts == 0))
		}
	}
	// Nothing gives Admin but the caller.
	testing.expect(t, .Admin not_in ALL_CAPABILITIES)
	nothing := test_config()
	nothing.capabilities = nil
	explicit := test_config()
	explicit.capabilities = ALL_CAPABILITIES
	for cfg in ([]Config{test_config(), nothing, explicit}) {
		s := Script{steps = []Step{ok_step(200)}}
		c := new_client(t, &s, cfg)
		defer client_destroy(&c)
		testing.expect(t, .Admin not_in c.caps)
		testing.expect_value(t, create_bucket(&c, "example-bucket"), Error.Policy_Denied)
		testing.expect_value(t, delete_bucket(&c, "example-bucket"), Error.Policy_Denied)
		testing.expect_value(t, len(s.captured), 0)
	}
}

@(test)
test_admin_taken_away_before_a_repeat :: proc(t: ^testing.T) {
	for call in ([]Bucket_Call{.Create, .Delete}) {
		take :: proc(s: ^Script, n: int) { s.client.caps -= {.Admin} }
		s := Script{steps = []Step{lost_step(.Truncated, .Head), ok_step(200)}, on_call = take}
		c := new_client(t, &s, admin_config())
		defer client_destroy(&c)
		s.client = &c
		f: Failure
		defer failure_destroy(&f)
		testing.expect_value(t, call_bucket(&c, call, "example-bucket", &f), Error.Policy_Denied)
		testing.expect_value(t, len(s.captured), 1)
		testing.expect_value(t, f.effect, Write_Effect.Unknown)
	}
}

@(test)
test_bucket_calls_refuse_bad_input :: proc(t: ^testing.T) {
	for bucket in ([]string{"", "ab", "B", "a/b", "example-bucket/key", "127.0.0.1", "a..b"}) {
		for call in ([]Bucket_Call{.Create, .Delete}) {
			s := Script{steps = []Step{ok_step(200)}}
			c := new_client(t, &s, admin_config())
			defer client_destroy(&c)
			f := Failure{effect = .Committed}
			defer failure_destroy(&f)
			testing.expect_value(t, call_bucket(&c, call, bucket, &f), Error.Invalid_Bucket)
			testing.expect(t, f.err == .Invalid_Bucket && f.effect == .None && len(s.captured) == 0)
		}
	}
	// An object call never becomes a bucket call: DELETE without a key would remove the bucket.
	s := Script{steps = []Step{ok_step(204)}}
	c := new_client(t, &s, admin_config())
	defer client_destroy(&c)
	testing.expect_value(t, delete_object(&c, "example-bucket", ""), Error.Invalid_Key)
	_, pe := put_object_bytes(&c, "example-bucket", "", {})
	testing.expect_value(t, pe, Error.Invalid_Key)
	testing.expect_value(t, len(s.captured), 0)

	// The name of the virtual host must fit into 253 bytes. The list does not use the bucket.
	label := strings.repeat("h", 57, context.temp_allocator)
	host := strings.concatenate({"https://", label, ".", label, ".", label, ".", label, ".example"}, context.temp_allocator)
	cfg := admin_config()
	cfg.endpoint = host
	cfg.addressing = .Virtual_Host
	for call in Bucket_Call {
		far := Script{steps = []Step{ok_step(200, nil, TWO_BUCKETS)}}
		v := new_client(t, &far, cfg)
		defer client_destroy(&v)
		testing.expect_value(t, call_bucket(&v, call, "example-bucket"), Error.None if call == .List else Error.Invalid_Endpoint)
		testing.expect_value(t, len(far.captured), 1 if call == .List else 0)
	}
}

@(test)
test_bucket_writes :: proc(t: ^testing.T) {
	Case :: struct {
		name:     string,
		call:     Bucket_Call,
		retries:  int,
		steps:    []Step,
		want:     Error,
		code:     string,
		effect:   Write_Effect,
		requests: int,
	}
	lost := lost_step(.Truncated, .Head)
	owned := ok_step(409, nil, embedded_error("BucketAlreadyOwnedByYou"))
	for cs in ([]Case {
		{"create", .Create, 2, {ok_step(200)}, .None, "", .None, 1},
		{"create our own", .Create, 2, {owned}, .Http_Error, "BucketAlreadyOwnedByYou", .None, 1},
		{"create a foreign one", .Create, 2, {ok_step(409, nil, embedded_error("BucketAlreadyExists"))}, .Http_Error, "BucketAlreadyExists", .None, 1},
		{"create lost, then ours", .Create, 2, {lost, owned}, .Http_Error, "BucketAlreadyOwnedByYou", .Unknown, 2},
		{"create without a connection, then ours", .Create, 2, {lost_step(.Connect, .Dial), owned}, .Http_Error, "BucketAlreadyOwnedByYou", .None, 2},
		{"create unavailable", .Create, 1, {ok_step(503)}, .Unavailable, "UnknownError", .Unknown, 2},
		{"create after a repeat", .Create, 1, {ok_step(503), ok_step(200)}, .None, "", .None, 2},
		{"delete", .Delete, 2, {ok_step(204)}, .None, "", .None, 1},
		{"delete a missing one", .Delete, 2, {ok_step(404)}, .Not_Found_Bucket, "NoSuchBucket", .None, 1},
		{"delete lost, then missing", .Delete, 2, {lost, ok_step(404)}, .Not_Found_Bucket, "NoSuchBucket", .Unknown, 2},
		{"delete a filled one", .Delete, 2, {ok_step(409, nil, embedded_error("BucketNotEmpty"))}, .Http_Error, "BucketNotEmpty", .None, 1},
		{"delete denied", .Delete, 2, {ok_step(403)}, .Access_Denied, "AccessDenied", .None, 1},
		{"delete cut", .Delete, 0, {lost_step(.Truncated, .Body, 200)}, .Unavailable, "", .Committed, 1},
	}) {
		cfg := admin_config()
		cfg.retries = cs.retries
		s := Script{steps = cs.steps}
		c := new_client(t, &s, cfg)
		defer client_destroy(&c)
		f: Failure
		defer failure_destroy(&f)
		e := call_bucket(&c, cs.call, "example-bucket", &f)
		testing.expectf(t, e == cs.want && f.err == e, "%s: %v, want %v", cs.name, e, cs.want)
		testing.expectf(t, f.effect == cs.effect && f.code == cs.code, "%s: %v %q", cs.name, f.effect, f.code)
		testing.expectf(t, len(s.captured) == cs.requests, "%s: %d requests", cs.name, len(s.captured))
		operation := Operation.Create_Bucket if cs.call == .Create else Operation.Delete_Bucket
		testing.expect(t, e == .None || (f.operation == operation && f.attempts == cs.requests))
	}
}

@(test)
test_bucket_list_result :: proc(t: ^testing.T) {
	s := Script{steps = []Step {
		ok_step(200, nil, TWO_BUCKETS),
		ok_step(200, nil, "<ListAllMyBucketsResult><Buckets/></ListAllMyBucketsResult>"),
		ok_step(200, nil, "<ListAllMyBucketsResult><Buckets><Bucket><Name>a&amp;猫</Name><CreationDate/></Bucket></Buckets></ListAllMyBucketsResult>"),
	}}
	c := new_client(t, &s, test_config()) // List is enough
	defer client_destroy(&c)
	r, e := list_buckets(&c)
	testing.expect(t, e == .None && len(r.buckets) == 2 && !r.more)
	if len(r.buckets) == 2 {
		testing.expect_value(t, r.buckets[0], s3xml.Bucket_Item{"zeta", "2026-01-01T00:00:00.000Z"})
		testing.expect_value(t, r.buckets[1], s3xml.Bucket_Item{"alpha", "later"})
	}
	s3xml.destroy_list_buckets(&r, c.allocator)
	r, e = list_buckets(&c)
	testing.expect(t, e == .None && len(r.buckets) == 0)
	s3xml.destroy_list_buckets(&r, c.allocator)
	r, e = list_buckets(&c)
	testing.expect(t, e == .None && len(r.buckets) == 1 && r.buckets[0].name == "a&猫")
	s3xml.destroy_list_buckets(&r, c.allocator)
}

// U5: a list is complete, or there is none.
@(test)
test_bucket_list_failures :: proc(t: ^testing.T) {
	page :: proc($extra: string) -> Step {
		return ok_step(200, nil, "<ListAllMyBucketsResult><Buckets/>" + extra + "</ListAllMyBucketsResult>")
	}
	Case :: struct {
		name:     string,
		step:     Step,
		limit:    u64,
		want:     Error,
		code:     string,
		requests: int,
	}
	for cs in ([]Case {
		{"truncated", page("<IsTruncated>true</IsTruncated>"), 0, .Page_Budget, "", 1},
		{"not truncated", page("<IsTruncated>false</IsTruncated>"), 0, .None, "", 1},
		{"perhaps truncated", page("<IsTruncated>maybe</IsTruncated>"), 0, .Invalid_Response, "", 1},
		{"token", page("<ContinuationToken>t</ContinuationToken>"), 0, .Page_Budget, "", 1},
		{"empty token", page("<ContinuationToken/>"), 0, .None, "", 1},
		{"two tokens", page("<ContinuationToken/><ContinuationToken/>"), 0, .Invalid_Response, "", 1},
		{"next token", page("<NextContinuationToken>t</NextContinuationToken>"), 0, .Page_Budget, "", 1},
		{"empty next token", page("<NextContinuationToken/>"), 0, .None, "", 1},
		{"two next tokens", page("<NextContinuationToken/><NextContinuationToken/>"), 0, .Invalid_Response, "", 1},
		{"404", ok_step(404), 0, .Http_Error, "UnknownError", 1},
		{"404 with a code", ok_step(404, nil, embedded_error("NoSuchBucket")), 0, .Not_Found_Bucket, "NoSuchBucket", 1},
		{"denied in a 200", ok_step(200, nil, "<Error><Code>AccessDenied</Code><RequestId>R1</RequestId></Error>"), 0, .Access_Denied, "AccessDenied", 1},
		{"failed in a 200", ok_step(200, nil, embedded_error("InternalError")), 0, .Unavailable, "InternalError", 1},
		{"empty body", ok_step(200), 0, .Invalid_Response, "", 1},
		{"other document", ok_step(200, nil, "<ListBucketResult/>"), 0, .Invalid_Response, "", 1},
		{"too large", ok_step(200, nil, TWO_BUCKETS), 16, .Limit, "", 1},
		{"cut", lost_step(.Truncated, .Body, 200), 0, .Unavailable, "", 2},
		{"unavailable", ok_step(503), 0, .Unavailable, "UnknownError", 2},
	}) {
		cfg := test_config()
		cfg.retries = 1
		cfg.max_response_bytes = cs.limit
		s := Script{steps = []Step{cs.step}}
		c := new_client(t, &s, cfg)
		defer client_destroy(&c)
		f := Failure{effect = .Committed}
		defer failure_destroy(&f)
		r, e := list_buckets(&c, &f)
		defer s3xml.destroy_list_buckets(&r, c.allocator)
		testing.expectf(t, e == cs.want, "%s: %v, want %v", cs.name, e, cs.want)
		testing.expectf(t, len(s.captured) == cs.requests, "%s: %d requests", cs.name, len(s.captured))
		if e == .None { continue }
		testing.expectf(t, r.buckets == nil && r.backing == nil && !r.more, "%s: a list came with the error", cs.name)
		testing.expectf(t, f.err == e && f.operation == .List_Buckets && f.code == cs.code && f.effect == .None && f.attempts == cs.requests, "%s: %v", cs.name, f)
		testing.expectf(t, f.request_id == ("R1" if cs.name == "denied in a 200" else ""), "%s: id %q", cs.name, f.request_id)
	}
}

@(test)
test_bucket_allocation_sweep :: proc(t: ^testing.T) {
	Case :: struct {
		call:  Bucket_Call,
		steps: []Step,
		end:   Error, // without a fault
	}
	owned := ok_step(409, nil, embedded_error("BucketAlreadyOwnedByYou"))
	for cs in ([]Case {
		{.List, {ok_step(200, nil, TWO_BUCKETS)}, .None},
		{.Create, {lost_step(.Truncated, .Head), owned}, .Http_Error},
		{.Delete, {lost_step(.Truncated, .Head), ok_step(204)}, .None},
	}) {
		ended := false
		for k in 1 ..= 400 {
			s := Replies{steps = cs.steps}
			c := replies_client(t, &s, 1)
			defer client_destroy(&c)
			c.caps += {.Admin}
			plain := c.allocator
			fault := Fault{fail_at = k, inner = plain}
			c.allocator = fault_allocator(&fault)
			f: Failure
			e := call_bucket(&c, cs.call, "example-bucket", &f)
			effect := f.effect
			failure_destroy(&f)
			c.allocator = plain
			if fault.count < k {
				testing.expectf(t, e == cs.end && k > 10 && s.sent == len(cs.steps), "%v: %v after %d allocations", cs.call, e, k)
				ended = true
				break
			}
			// A fault while the refusal is read only loses its code.
			testing.expectf(t, e == .Allocation || (e == .Http_Error && cs.end == e), "%v: fault %d gave %v", cs.call, k, e)
			testing.expectf(t, cs.call == .List || (effect == .None) == (s.sent == 0), "%v: fault %d after %d requests gave %v", cs.call, k, s.sent, effect)
		}
		testing.expectf(t, ended, "%v: the sweep did not end", cs.call)
	}
}

// The tables of the operations that were there before did not change.
@(test)
test_new_operations_leave_the_tables :: proc(t: ^testing.T) {
	Row :: struct {
		op:      Operation,
		missing: Error,
		code:    string,
		needs:   Capabilities,
		writes:  bool,
	}
	rows := [?]Row {
		{.Head_Bucket, .Not_Found_Bucket, "NoSuchBucket", {.Read}, false},
		{.Head_Object, .Not_Found_Object, "NoSuchKey", {.Read}, false},
		{.Get_Object, .Not_Found_Object, "NoSuchKey", {.Read}, false},
		{.Put_Object, .Not_Found_Object, "NoSuchKey", {.Write}, true},
		{.Delete_Object, .Not_Found_Object, "NoSuchKey", {.Delete}, true},
		{.List_Objects, .Not_Found_Bucket, "NoSuchBucket", {.List}, false},
		{.Copy_Object, .Not_Found_Object, "NoSuchKey", {.Read, .Write}, true},
		{.Delete_Objects, .Not_Found_Bucket, "NoSuchBucket", {.Delete}, true},
		{.Create_Bucket, .Not_Found_Bucket, "NoSuchBucket", {.Admin}, true},
		{.Delete_Bucket, .Not_Found_Bucket, "NoSuchBucket", {.Admin}, true},
		{.List_Buckets, .Http_Error, "UnknownError", {.List}, false},
	}
	testing.expect_value(t, len(rows), len(Operation))
	for row, i in rows {
		testing.expect_value(t, int(row.op), i) // new members come last
		testing.expect_value(t, map_status(row.op, 404, ""), row.missing)
		testing.expect_value(t, map_status(row.op, 404, "NoSuchBucket"), Error.Not_Found_Bucket)
		testing.expect_value(t, fallback_code(row.op, 404), row.code)
		testing.expect_value(t, required_capabilities(row.op), row.needs)
		testing.expect_value(t, is_write(row.op), row.writes)
		for status in 200 ..= 599 {
			if status == 404 { continue }
			testing.expect_value(t, map_status(row.op, status, ""), map_status(.Get_Object, status, ""))
			testing.expect_value(t, fallback_code(row.op, status), fallback_code(.Get_Object, status))
		}
	}
}
