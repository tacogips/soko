package s3xml

import "core:mem"
import "core:strings"
import "core:testing"

// Round 2 regressions for review.md findings F1, F2, F3 and F5.

LIST_TAIL :: "</ListBucketResult>"

// F1: childless containers must not accept non-whitespace text.
@(test)
childless_container_text_rejected :: proc(t: ^testing.T) {
	_, o := parse_delete_objects(200, "<DeleteResult>junk</DeleteResult>")
	expect_local(t, o, .Wrong_Shape)
	_, o = parse_list_buckets(200, "<ListAllMyBucketsResult><Buckets>junk</Buckets></ListAllMyBucketsResult>")
	expect_local(t, o, .Wrong_Shape)
	expect_local(t, probe(LIST_HEAD + "<CommonPrefixes>junk</CommonPrefixes>" + LIST_TAIL), .Wrong_Shape)
	_, o = parse_delete_objects(200, "<DeleteResult><![CDATA[junk]]></DeleteResult>")
	expect_local(t, o, .Wrong_Shape)
	_, o = parse_delete_objects(200, "<DeleteResult>junk<Deleted><Key>a</Key></Deleted></DeleteResult>")
	expect_local(t, o, .Wrong_Shape)
	_, o = parse_delete_objects(200, "<DeleteResult><Deleted><Key>a</Key></Deleted>junk</DeleteResult>")
	expect_local(t, o, .Wrong_Shape)
	o = parse_error(404, "<Error>junk</Error>")
	expect_local(t, o, .Wrong_Shape)

	// Whitespace-only equivalents remain accepted.
	r1, o1 := parse_delete_objects(200, "<DeleteResult> \n\t\r </DeleteResult>")
	defer destroy_delete_objects(&r1)
	testing.expect_value(t, o1.kind, Outcome_Kind.Success)
	r2, o2 := parse_list_buckets(200, "<ListAllMyBucketsResult>\n <Buckets> \n </Buckets>\n</ListAllMyBucketsResult>")
	defer destroy_list_buckets(&r2)
	testing.expect_value(t, o2.kind, Outcome_Kind.Success)
	testing.expect_value(
		t,
		probe(LIST_HEAD + "<CommonPrefixes>\n </CommonPrefixes>" + LIST_TAIL).kind,
		Outcome_Kind.Success,
	)
}

// F2: standalone error decoding.
@(test)
standalone_error_parsing :: proc(t: ^testing.T) {
	o := parse_error(
		404,
		"<?xml version=\"1.0\"?><Error><Code>NoSuchKey</Code><Message>gone &amp; 猫</Message><Resource>/b/猫</Resource><RequestId>r1</RequestId><Extra/></Error>",
	)
	defer destroy_outcome(&o)
	testing.expect_value(t, o.kind, Outcome_Kind.Service_Error)
	testing.expect_value(t, o.error.status, u16(404))
	testing.expect_value(t, o.error.code, "NoSuchKey")
	testing.expect_value(t, o.error.message, "gone & 猫")
	res, has_res := o.error.resource.?
	testing.expect(t, has_res && res == "/b/猫", "resource")
	rid, has_rid := o.error.request_id.?
	testing.expect(t, has_rid && rid == "r1", "request id")

	o2 := parse_error(200, "<Error><Code>Odd</Code></Error>")
	defer destroy_outcome(&o2)
	testing.expect_value(t, o2.kind, Outcome_Kind.Service_Error)
	testing.expect_value(t, o2.error.message, "")
	testing.expect(t, o2.error.resource == nil && o2.error.request_id == nil, "optionals absent")

	for bad in ([?]string {
			"",
			"not xml",
			"<Error><Message>m</Message></Error>",
			"<Error><Code>a</Code><Code>b</Code></Error>",
			"<Error><Code><x/></Code></Error>",
			"<ListBucketResult/>",
			"<!DOCTYPE Error><Error><Code>c</Code></Error>",
			"<Error><Code>c</Code>",
		}) {
		ob := parse_error(500, bad)
		testing.expect(t, ob.kind == .Local_Failure, "bad error body is a local failure")
		destroy_outcome(&ob)
	}
}

// F3: processing instruction grammar.
@(test)
processing_instruction_grammar :: proc(t: ^testing.T) {
	for pi in ([?]string{"<?pi?>", "<?pi data?>", "<?pi\tdata ? with question?>", "<?pi ?>"}) {
		body := strings.concatenate({LIST_HEAD, pi, LIST_TAIL}, context.temp_allocator)
		testing.expect_value(t, probe(body).kind, Outcome_Kind.Success)
		body = strings.concatenate({pi, LIST_HEAD, LIST_TAIL}, context.temp_allocator)
		testing.expect_value(t, probe(body).kind, Outcome_Kind.Success)
	}
	for pi in ([?]string{"<?pi?foo?>", "<?pi?x>", "<?pi", "<?pi data", "<?pi/>", "<?XmL data?>", "<? data?>"}) {
		list_fails(t, strings.concatenate({LIST_HEAD, pi, LIST_TAIL}, context.temp_allocator))
	}
	free_all(context.temp_allocator)
}

// Mixed content minimized, for every response decoder.
@(test)
mixed_content_minimized :: proc(t: ^testing.T) {
	list_fails(t, "<ListBucketResult>x<Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>")
	list_fails(
		t,
		LIST_HEAD + "<Contents>x<Key>a</Key><LastModified>t</LastModified><ETag>e</ETag><Size>1</Size></Contents>" + LIST_TAIL,
	)
	list_fails(
		t,
		LIST_HEAD + "<Contents><Key>a</Key>x<LastModified>t</LastModified><ETag>e</ETag><Size>1</Size></Contents>" + LIST_TAIL,
	)
	list_fails(t, LIST_HEAD + "<CommonPrefixes><Prefix>a</Prefix>x</CommonPrefixes>" + LIST_TAIL)
	_, o := parse_copy_object(200, "<CopyObjectResult>x<LastModified>t</LastModified><ETag>e</ETag></CopyObjectResult>")
	expect_local(t, o, .Wrong_Shape)
	_, o = parse_create_multipart(
		200,
		"<InitiateMultipartUploadResult><Bucket>b</Bucket>x<Key>k</Key><UploadId>u</UploadId></InitiateMultipartUploadResult>",
	)
	expect_local(t, o, .Wrong_Shape)
	_, o = parse_list_buckets(
		200,
		"<ListAllMyBucketsResult><Buckets><Bucket>x<Name>a</Name><CreationDate>d</CreationDate></Bucket></Buckets></ListAllMyBucketsResult>",
	)
	expect_local(t, o, .Wrong_Shape)
	_, o = parse_delete_objects(200, "<DeleteResult><Deleted>x<Key>a</Key></Deleted></DeleteResult>")
	expect_local(t, o, .Wrong_Shape)
	o = parse_error(400, "<Error><Code>c</Code>x<Message>m</Message></Error>")
	expect_local(t, o, .Wrong_Shape)

	result, completion := parse_complete_multipart(
		200,
		"<CompleteMultipartUploadResult>x<ETag>e</ETag></CompleteMultipartUploadResult>",
	)
	defer destroy_complete_multipart(&result)
	defer destroy_outcome(&completion)
	testing.expect_value(t, completion.kind, Outcome_Kind.Service_Error)
	testing.expect_value(t, completion.error.code, "InvalidResponse")

	// Comments and PIs between children are not text.
	r, o3 := parse_list_objects_v2(
		200,
		LIST_HEAD + "<!--c--><?p d?>  <CommonPrefixes> <!--c--> <Prefix>a/</Prefix><?p?> </CommonPrefixes>" + LIST_TAIL,
	)
	defer destroy_list_objects_v2(&r)
	testing.expect_value(t, o3.kind, Outcome_Kind.Success)
	testing.expect_value(t, len(r.common_prefixes), 1)
}

@(private = "file")
decls :: proc(sb: ^strings.Builder, prefix: string, n: int) {
	for i in 0 ..< n {
		strings.write_string(sb, " xmlns:")
		strings.write_string(sb, prefix)
		strings.write_int(sb, i)
		strings.write_string(sb, "=\"u\"")
	}
}

// F5: MAX_NS_BINDINGS boundary across nested elements.
@(test)
namespace_binding_limit :: proc(t: ^testing.T) {
	build :: proc(inner, innermost: int) -> string {
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		strings.write_string(&sb, "<ListBucketResult")
		decls(&sb, "a", 64)
		strings.write_string(&sb, "><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated><x")
		decls(&sb, "b", inner)
		strings.write_string(&sb, ">")
		if innermost > 0 {
			strings.write_string(&sb, "<y")
			decls(&sb, "c", innermost)
			strings.write_string(&sb, "/>")
		}
		strings.write_string(&sb, "</x></ListBucketResult>")
		return strings.to_string(sb)
	}
	testing.expect_value(t, probe(build(64, 0)).kind, Outcome_Kind.Success) // 128 in scope
	expect_local(t, probe(build(64, 1)), .Limit) // 129 in scope
	// Bindings are released on close: siblings do not accumulate.
	sib := strings.concatenate(
		{
			"<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated>",
			"<x xmlns:a0=\"u\" xmlns:a1=\"u\"/><x xmlns:a0=\"u\"/></ListBucketResult>",
		},
		context.temp_allocator,
	)
	testing.expect_value(t, probe(sib).kind, Outcome_Kind.Success)
	free_all(context.temp_allocator)
}

// F5: encoder output of exactly MAX_BYTES is accepted, one more is a Limit.
@(test)
encode_output_cap_inclusive :: proc(t: ^testing.T) {
	overhead := len("<Delete><Object><Key></Key></Object><Quiet>false</Quiet></Delete>")
	key := make([]u8, MAX_BYTES - overhead + 1)
	defer delete(key)
	for &b in key {b = 'a'}
	xml, f := encode_delete_objects_request({string(key[:MAX_BYTES - overhead])}, false)
	testing.expect_value(t, f, Failure.None)
	testing.expect_value(t, len(xml), MAX_BYTES)
	delete(xml)
	xml, f = encode_delete_objects_request({string(key)}, false)
	testing.expect_value(t, f, Failure.Limit)
	testing.expect(t, xml == nil, "nothing returned")
}

@(private = "file")
Run :: proc(body: string, a: mem.Allocator) -> (Outcome_Kind, Failure, bool)

@(private = "file")
sweep :: proc(t: ^testing.T, run: Run, body: string) {
	k0, _, _ := run(body, context.allocator)
	testing.expect_value(t, k0, Outcome_Kind.Success)
	for fail_at in 1 ..= 30 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		fa := Fail_Allocator {
			backing = mem.tracking_allocator(&track),
			fail_at = fail_at,
		}
		kind, f, clean := run(body, mem.Allocator{fail_allocator_proc, &fa})
		if fa.failed {
			testing.expect_value(t, kind, Outcome_Kind.Local_Failure)
			testing.expect_value(t, f, Failure.Allocation)
			testing.expect(t, clean, "no partial result")
		}
		testing.expectf(t, len(track.allocation_map) == 0, "leak at fail_at=%d", fail_at)
		mem.tracking_allocator_destroy(&track)
	}
}

@(test)
allocation_failure_sweep_other_decoders :: proc(t: ^testing.T) {
	sweep(
		t,
		proc(body: string, a: mem.Allocator) -> (Outcome_Kind, Failure, bool) {
			r, o := parse_list_buckets(200, body, a)
			clean := r.backing == nil && r.buckets == nil
			destroy_list_buckets(&r, a)
			defer destroy_outcome(&o, a)
			return o.kind, o.failure, clean
		},
		"<ListAllMyBucketsResult><Buckets><Bucket><Name>a</Name><CreationDate>d</CreationDate></Bucket><Bucket><Name>b</Name><CreationDate>e</CreationDate></Bucket></Buckets></ListAllMyBucketsResult>",
	)
	sweep(
		t,
		proc(body: string, a: mem.Allocator) -> (Outcome_Kind, Failure, bool) {
			r, o := parse_delete_objects(200, body, a)
			clean := r.backing == nil
			destroy_delete_objects(&r, a)
			defer destroy_outcome(&o, a)
			return o.kind, o.failure, clean
		},
		"<DeleteResult><Deleted><Key>a</Key></Deleted><Error><Key>b</Key><Code>c</Code><Message>m</Message></Error></DeleteResult>",
	)
	sweep(
		t,
		proc(body: string, a: mem.Allocator) -> (Outcome_Kind, Failure, bool) {
			r, o := parse_complete_multipart(200, body, a)
			clean := r.backing == nil
			destroy_complete_multipart(&r, a)
			defer destroy_outcome(&o, a)
			return o.kind, o.failure, clean
		},
		"<CompleteMultipartUploadResult><Location>l</Location><Bucket>b</Bucket><Key>k</Key><ETag>e</ETag></CompleteMultipartUploadResult>",
	)
	for fail_at in 1 ..= 10 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		fa := Fail_Allocator {
			backing = mem.tracking_allocator(&track),
			fail_at = fail_at,
		}
		a := mem.Allocator{fail_allocator_proc, &fa}
		o := parse_error(404, "<Error><Code>c</Code><Message>m</Message></Error>", a)
		if fa.failed {
			testing.expect_value(t, o.failure, Failure.Allocation)
			testing.expect(t, o.error.backing == nil, "no error allocation")
		}
		destroy_outcome(&o, a)
		testing.expectf(t, len(track.allocation_map) == 0, "error leak at fail_at=%d", fail_at)
		mem.tracking_allocator_destroy(&track)
	}
	for fail_at in 1 ..= 5 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		fa := Fail_Allocator {
			backing = mem.tracking_allocator(&track),
			fail_at = fail_at,
		}
		a := mem.Allocator{fail_allocator_proc, &fa}
		xml, f := encode_complete_multipart_request({{1, "e1"}, {2, "e2"}}, a)
		if fa.failed {
			testing.expect_value(t, f, Failure.Allocation)
			testing.expect(t, xml == nil, "no partial output")
		}
		delete(xml, a)
		testing.expectf(t, len(track.allocation_map) == 0, "encode leak at fail_at=%d", fail_at)
		mem.tracking_allocator_destroy(&track)
	}
}

// F5: DTD, XML 1.1, misplaced declarations and entity declarations are
// rejected by every decoder (complete-multipart reports them as its static
// InvalidResponse service error).
@(test)
prologue_rejections_all_decoders :: proc(t: ^testing.T) {
	bodies := [?]string {
		"<ListAllMyBucketsResult><Buckets/></ListAllMyBucketsResult>",
		"<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>",
		"<DeleteResult/>",
		"<CopyObjectResult><LastModified>t</LastModified><ETag>e</ETag></CopyObjectResult>",
		"<InitiateMultipartUploadResult><Bucket>b</Bucket><Key>k</Key><UploadId>u</UploadId></InitiateMultipartUploadResult>",
		"<CompleteMultipartUploadResult><ETag>e</ETag></CompleteMultipartUploadResult>",
		"<Error><Code>c</Code></Error>",
	}
	prefixes := [?]string {
		"",
		"<!DOCTYPE x>",
		"<!DOCTYPE x [<!ENTITY e \"v\">]>",
		"<?xml version=\"1.1\"?>",
		" <?xml version=\"1.0\"?>",
		"<?xml version=\"1.0\"?><?xml version=\"1.0\"?>",
	}
	for body, bi in bodies {
		for prefix, pi in prefixes {
			doc := strings.concatenate({prefix, body}, context.temp_allocator)
			o: Outcome
			switch bi {
			case 0:
				r, oo := parse_list_buckets(200, doc)
				destroy_list_buckets(&r)
				o = oo
			case 1:
				r, oo := parse_list_objects_v2(200, doc)
				destroy_list_objects_v2(&r)
				o = oo
			case 2:
				r, oo := parse_delete_objects(200, doc)
				destroy_delete_objects(&r)
				o = oo
			case 3:
				r, oo := parse_copy_object(200, doc)
				destroy_copy_object(&r)
				o = oo
			case 4:
				r, oo := parse_create_multipart(200, doc)
				destroy_create_multipart(&r)
				o = oo
			case 5:
				r, oo := parse_complete_multipart(200, doc)
				destroy_complete_multipart(&r)
				o = oo
			case 6:
				o = parse_error(500, doc)
			}
			if pi == 0 {
				want := Outcome_Kind.Service_Error if bi == 6 else Outcome_Kind.Success
				testing.expect_value(t, o.kind, want)
			} else if bi == 5 {
				// Completion maps malformed XML to a synthetic service error.
				testing.expect_value(t, o.kind, Outcome_Kind.Service_Error)
				testing.expect_value(t, o.error.code, "InvalidResponse")
			} else {
				testing.expectf(t, o.kind == .Local_Failure, "body %d prefix %d must not succeed", bi, pi)
			}
			destroy_outcome(&o)
		}
	}
	free_all(context.temp_allocator)
}
