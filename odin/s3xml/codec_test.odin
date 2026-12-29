package s3xml

import "core:mem"
import "core:strings"
import "core:testing"

// Offline tests. Fixtures are literal inputs taken from the Rust suites
// (soko-s3-core/tests/sigv4_and_xml.rs, audit_regressions.rs, soko-client
// tests, bukko-storage s3_soko paginated_list_prefix); expected values are
// written independently of the codec. Cases marked ODIN-EXTRA are additional.

LIST_HEAD :: "<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated>"

@(private = "file")
expect_success :: proc(t: ^testing.T, o: Outcome, loc := #caller_location) -> bool {
	testing.expect(t, o.kind == .Success, "expected success outcome", loc = loc)
	return o.kind == .Success
}

expect_local :: proc(t: ^testing.T, o: Outcome, f: Failure, loc := #caller_location) {
	testing.expect_value(t, o.kind, Outcome_Kind.Local_Failure, loc)
	testing.expect_value(t, o.failure, f, loc)
}

list_fails :: proc(t: ^testing.T, body: string, loc := #caller_location) {
	r, o := parse_list_objects_v2(200, body)
	defer destroy_list_objects_v2(&r)
	defer destroy_outcome(&o)
	testing.expect(t, o.kind != .Success, "expected rejection", loc = loc)
}

// probe parses a list body, releases any result and returns only the outcome.
probe :: proc(body: string) -> Outcome {
	r, o := parse_list_objects_v2(200, body)
	destroy_list_objects_v2(&r)
	return o
}

// ------------------------------------------------------------------ numbers

@(test)
decimal_boundaries :: proc(t: ^testing.T) {
	v32, e := decimal_u32("4294967295")
	testing.expect_value(t, e, Number_Error.None)
	testing.expect_value(t, v32, max(u32))
	_, e = decimal_u32("4294967296")
	testing.expect_value(t, e, Number_Error.Overflow)
	v64: u64
	v64, e = decimal_u64("18446744073709551615")
	testing.expect_value(t, e, Number_Error.None)
	testing.expect_value(t, v64, max(u64))
	_, e = decimal_u64("18446744073709551616")
	testing.expect_value(t, e, Number_Error.Overflow)
	_, e = decimal_u64("99999999999999999999999")
	testing.expect_value(t, e, Number_Error.Overflow)
	v64, e = decimal_u64("0")
	testing.expect(t, e == .None && v64 == 0, "zero")
	v64, e = decimal_u64("+7")
	testing.expect(t, e == .None && v64 == 7, "plus")
	v64, e = decimal_u64("000")
	testing.expect(t, e == .None && v64 == 0, "leading zeros")
	for bad in ([?]string{"", "+", "-1", " 1", "1 ", "1x", "++1", "0x10", "１"}) {
		_, e = decimal_u64(bad)
		testing.expect_value(t, e, Number_Error.Syntax)
	}
	v16: u16
	v16, e = decimal_u16("65535")
	testing.expect(t, e == .None && v16 == 65535, "u16 max")
	_, e = decimal_u16("65536")
	testing.expect_value(t, e, Number_Error.Overflow)
	_, e = decimal_u16("1x")
	testing.expect_value(t, e, Number_Error.Syntax)
}

// -------------------------------------------------------------- ListObjectsV2

@(test)
list_round_trip_fields :: proc(t: ^testing.T) {
	// sigv4_and_xml.rs / s3_xml_shapes_round_trip (wire order of encode_list_objects_v2_xml)
	xml := "<ListBucketResult><Name>bucket</Name><Prefix></Prefix><MaxKeys>2</MaxKeys><IsTruncated>true</IsTruncated><NextContinuationToken>x&amp;y</NextContinuationToken><Contents><Key>x&lt;y</Key><LastModified>today</LastModified><ETag>&quot;hash&quot;</ETag><Size>5</Size></Contents><CommonPrefixes><Prefix>dir/</Prefix></CommonPrefixes></ListBucketResult>"
	r, o := parse_list_objects_v2(200, xml)
	defer destroy_list_objects_v2(&r)
	if !expect_success(t, o) {return}
	testing.expect_value(t, r.name, "bucket")
	testing.expect_value(t, r.prefix, "")
	testing.expect_value(t, r.max_keys, u32(2))
	testing.expect(t, r.is_truncated, "truncated")
	_, has_sa := r.start_after.?
	_, has_ct := r.continuation_token.?
	testing.expect(t, !has_sa && !has_ct, "absent optionals")
	nt, has_nt := r.next_continuation_token.?
	testing.expect(t, has_nt && nt == "x&y", "next token")
	testing.expect_value(t, len(r.contents), 1)
	testing.expect_value(t, r.contents[0].key, "x<y")
	testing.expect_value(t, r.contents[0].last_modified, "today")
	testing.expect_value(t, r.contents[0].etag, "\"hash\"")
	testing.expect_value(t, r.contents[0].size, u64(5))
	testing.expect_value(t, len(r.common_prefixes), 1)
	testing.expect_value(t, r.common_prefixes[0], "dir/")
}

@(test)
list_url_decoding_audit_fixture :: proc(t: ^testing.T) {
	// audit_regressions.rs / xml_limits_strict_leaf_and_url_decoding
	xml := "<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated><EncodingType>url</EncodingType><StartAfter>a+b%2Fc</StartAfter><ContinuationToken>c%2Fd</ContinuationToken><NextContinuationToken>a%2Fb</NextContinuationToken><Contents><Key>a+b%2Fc</Key><LastModified>d</LastModified><ETag>e</ETag><Size>1</Size></Contents><CommonPrefixes><Prefix>a%2F</Prefix><Prefix>b%2F</Prefix></CommonPrefixes></ListBucketResult>"
	r, o := parse_list_objects_v2(200, xml)
	defer destroy_list_objects_v2(&r)
	if !expect_success(t, o) {return}
	testing.expect_value(t, r.prefix, "")
	sa, _ := r.start_after.?
	ct, _ := r.continuation_token.?
	nt, _ := r.next_continuation_token.?
	testing.expect_value(t, sa, "a b/c")
	testing.expect_value(t, ct, "c/d")
	testing.expect_value(t, nt, "a/b")
	testing.expect_value(t, r.contents[0].key, "a b/c")
	testing.expect_value(t, len(r.common_prefixes), 2)
	testing.expect_value(t, r.common_prefixes[0], "a/")
	testing.expect_value(t, r.common_prefixes[1], "b/")
	testing.expect(t, !r.is_truncated, "false truncation preserved with next token")
}

@(test)
list_encoding_type_order_and_modes :: proc(t: ^testing.T) {
	// ODIN-EXTRA: EncodingType after the data, literal and double-encoded text.
	late := "<ListBucketResult><Name>n%2B</Name><Prefix>p+q</Prefix><MaxKeys>1</MaxKeys><IsTruncated>true</IsTruncated><NextContinuationToken>%2B%252F</NextContinuationToken><EncodingType>url</EncodingType></ListBucketResult>"
	r, o := parse_list_objects_v2(200, late)
	if expect_success(t, o) {
		testing.expect_value(t, r.name, "n%2B") // Name untouched
		testing.expect_value(t, r.prefix, "p q")
		nt, _ := r.next_continuation_token.?
		testing.expect_value(t, nt, "+%2F") // decoded exactly once
	}
	destroy_list_objects_v2(&r)

	plain := "<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>true</IsTruncated><NextContinuationToken>+/%2F==</NextContinuationToken><ContinuationToken></ContinuationToken></ListBucketResult>"
	r, o = parse_list_objects_v2(200, plain)
	if expect_success(t, o) {
		nt, _ := r.next_continuation_token.?
		testing.expect_value(t, nt, "+/%2F==")
		ct, has := r.continuation_token.?
		testing.expect(t, has && ct == "", "present-empty token differs from absent")
		_, has_sa := r.start_after.?
		testing.expect(t, !has_sa, "absent StartAfter")
	}
	destroy_list_objects_v2(&r)

	for enc in ([?]string{"base64", "URL", ""}) {
		list_fails(t, strings.concatenate({"<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>true</IsTruncated><EncodingType>", enc, "</EncodingType></ListBucketResult>"}, context.temp_allocator))
	}
	for bad in ([?]string{"%", "%G0", "%FF", "a%2", "%C3"}) {
		list_fails(t, strings.concatenate({"<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>true</IsTruncated><EncodingType>url</EncodingType><Prefix>", bad, "</Prefix></ListBucketResult>"}, context.temp_allocator))
	}
	// Invalid percent text is fine without url mode.
	r, o = parse_list_objects_v2(200, "<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>true</IsTruncated><Prefix>%GG%FF</Prefix></ListBucketResult>")
	if expect_success(t, o) {testing.expect_value(t, r.prefix, "%GG%FF")}
	destroy_list_objects_v2(&r)
	free_all(context.temp_allocator)
}

@(test)
list_japanese_entities_cdata :: proc(t: ^testing.T) {
	// ODIN-EXTRA: Japanese keys, numeric refs, split CDATA, URL-encoded UTF-8.
	xml := "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<ListBucketResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">\n  <Name>資料</Name>\n  <Prefix>資料/</Prefix>\n  <MaxKeys>1000</MaxKeys>\n  <IsTruncated>false</IsTruncated>\n  <Contents><Key>資料/猫 &amp; 犬.png</Key><LastModified>2024-01-01T00:00:00.000Z</LastModified><ETag>&quot;e&quot;</ETag><Size>12</Size><StorageClass>STANDARD</StorageClass><Owner><ID>x</ID></Owner></Contents>\n  <Contents><Key>&#x8CC7;&#26009;/<![CDATA[a<b]]><![CDATA[&c]]>&#10;</Key><LastModified>t</LastModified><ETag>e2</ETag><Size>+3</Size></Contents>\n  <CommonPrefixes><Prefix>資料/猫/</Prefix></CommonPrefixes>\n</ListBucketResult>"
	r, o := parse_list_objects_v2(200, xml)
	defer destroy_list_objects_v2(&r)
	if !expect_success(t, o) {return}
	testing.expect_value(t, r.name, "資料")
	testing.expect_value(t, r.prefix, "資料/")
	testing.expect_value(t, r.max_keys, u32(1000))
	testing.expect_value(t, len(r.contents), 2)
	testing.expect_value(t, r.contents[0].key, "資料/猫 & 犬.png")
	testing.expect_value(t, r.contents[1].key, "資料/a<b&c\n")
	testing.expect_value(t, r.contents[1].size, u64(3))
	testing.expect_value(t, r.common_prefixes[0], "資料/猫/")

	enc := "<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated><EncodingType>url</EncodingType><Contents><Key>%E8%B3%87%E6%96%99/%E7%8C%AB+%26</Key><LastModified>t</LastModified><ETag>e</ETag><Size>0</Size></Contents></ListBucketResult>"
	r2, o2 := parse_list_objects_v2(200, enc)
	defer destroy_list_objects_v2(&r2)
	if expect_success(t, o2) {testing.expect_value(t, r2.contents[0].key, "資料/猫 &")}
}

@(test)
list_pagination_pages_pass_through :: proc(t: ^testing.T) {
	// soko-client audit_client_regressions + bukko paginated_list_prefix:
	// pages are decoded independently and never filtered, sorted or followed.
	empty_trunc := "<ListBucketResult><Name>b</Name><Prefix>documents/h/</Prefix><MaxKeys>1000</MaxKeys><IsTruncated>true</IsTruncated><NextContinuationToken>tok==</NextContinuationToken></ListBucketResult>"
	r, o := parse_list_objects_v2(200, empty_trunc)
	if expect_success(t, o) {
		nt, ok := r.next_continuation_token.?
		testing.expect(t, ok && nt == "tok==" && r.is_truncated && len(r.contents) == 0, "empty truncated page")
	}
	destroy_list_objects_v2(&r)

	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "<ListBucketResult><Name>b</Name><Prefix>documents/h/</Prefix><MaxKeys>1000</MaxKeys><IsTruncated>false</IsTruncated>")
	order := [?]string{"documents/h/c", "documents/h/a", "documents/h/b", "other/x", "documents/h/a"} // unsorted, duplicate, foreign
	for k in order {
		strings.write_string(&sb, "<Contents><Key>")
		strings.write_string(&sb, k)
		strings.write_string(&sb, "</Key><LastModified>t</LastModified><ETag>e</ETag><Size>1</Size></Contents>")
	}
	strings.write_string(&sb, "</ListBucketResult>")
	r, o = parse_list_objects_v2(200, strings.to_string(sb))
	if expect_success(t, o) {
		testing.expect_value(t, len(r.contents), len(order))
		for k, i in order {testing.expect_value(t, r.contents[i].key, k)}
		_, has := r.next_continuation_token.?
		testing.expect(t, !has, "final page has no token")
	}
	destroy_list_objects_v2(&r)
	free_all(context.temp_allocator)

	// Unusual flag/token combination returned unchanged.
	odd := "<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>true</IsTruncated></ListBucketResult>"
	r, o = parse_list_objects_v2(200, odd)
	if expect_success(t, o) {
		_, has := r.next_continuation_token.?
		testing.expect(t, r.is_truncated && !has, "truncated without token passes through")
	}
	destroy_list_objects_v2(&r)
}

@(test)
list_required_fields_and_numbers :: proc(t: ^testing.T) {
	list_fails(t, "<ListBucketResult><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>") // Name
	list_fails(t, "<ListBucketResult><Name>b</Name><IsTruncated>false</IsTruncated></ListBucketResult>")
	list_fails(t, "<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys></ListBucketResult>")
	for tr in ([?]string{"TRUE", "1", "", " true", "yes"}) {
		list_fails(t, strings.concatenate({"<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>", tr, "</IsTruncated></ListBucketResult>"}, context.temp_allocator))
	}
	// duplicate singletons
	list_fails(t, "<ListBucketResult><Name>b</Name><Name>c</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>")
	list_fails(t, LIST_HEAD + "<Prefix>a</Prefix><Prefix>b</Prefix></ListBucketResult>")
	// missing metadata in Contents
	list_fails(t, LIST_HEAD + "<Contents><Key>k</Key><LastModified>t</LastModified><Size>1</Size></Contents></ListBucketResult>")
	// leaf with nested element
	list_fails(t, "<ListBucketResult><Name><x/></Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>")
	list_fails(t, LIST_HEAD + "<CommonPrefixes><Prefix><x/></Prefix></CommonPrefixes></ListBucketResult>")
	// numbers
	mk := func_list_with_maxkeys
	_, o := mk("4294967296")
	expect_local(t, o, .Overflow)
	_, o = mk("-1")
	expect_local(t, o, .Malformed)
	_, o = mk(" 1")
	expect_local(t, o, .Malformed)
	r, o2 := mk("4294967295")
	testing.expect(t, o2.kind == .Success && r == max(u32), "u32 max")
	r, o2 = mk("0")
	testing.expect(t, o2.kind == .Success && r == 0, "u32 zero")
	free_all(context.temp_allocator)
}

@(private = "file")
func_list_with_maxkeys :: proc(v: string) -> (u32, Outcome) {
	xml := strings.concatenate({"<ListBucketResult><Name>b</Name><MaxKeys>", v, "</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>"}, context.temp_allocator)
	r, o := parse_list_objects_v2(200, xml)
	mk := r.max_keys
	destroy_list_objects_v2(&r)
	return mk, o
}

@(test)
list_size_u64_boundaries :: proc(t: ^testing.T) {
	for c in ([?]struct {
			s:  string,
			ok: bool,
			v:  u64,
		}{{"0", true, 0}, {"18446744073709551615", true, max(u64)}, {"18446744073709551616", false, 0}}) {
		xml := strings.concatenate({LIST_HEAD, "<Contents><Key>k</Key><LastModified>t</LastModified><ETag>e</ETag><Size>", c.s, "</Size></Contents></ListBucketResult>"}, context.temp_allocator)
		r, o := parse_list_objects_v2(200, xml)
		if c.ok {
			testing.expect(t, o.kind == .Success && r.contents[0].size == c.v, "size boundary")
		} else {
			expect_local(t, o, .Overflow)
		}
		destroy_list_objects_v2(&r)
	}
	free_all(context.temp_allocator)
}

// ------------------------------------------------------------------ namespaces

@(test)
namespaces_bare_default_prefixed :: proc(t: ^testing.T) {
	// ODIN-EXTRA
	body := "<Name>b</Name><MaxKeys>7</MaxKeys><IsTruncated>false</IsTruncated>"
	bare := strings.concatenate({"<ListBucketResult>", body, "</ListBucketResult>"}, context.temp_allocator)
	dflt := strings.concatenate({"<ListBucketResult xmlns=\"urn:s3\">", body, "</ListBucketResult>"}, context.temp_allocator)
	pref := "<s:ListBucketResult xmlns:s=\"urn:s3\"><s:Name>b</s:Name><s:MaxKeys>7</s:MaxKeys><s:IsTruncated>false</s:IsTruncated></s:ListBucketResult>"
	for x in ([?]string{bare, dflt, pref}) {
		r, o := parse_list_objects_v2(200, x)
		testing.expect(t, o.kind == .Success && r.name == "b" && r.max_keys == 7, "namespace form")
		destroy_list_objects_v2(&r)
	}
	// Foreign lookalike children cannot satisfy required fields.
	foreign_child := "<ListBucketResult xmlns=\"urn:s3\" xmlns:f=\"urn:other\"><f:Name>x</f:Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>"
	list_fails(t, foreign_child)
	// Shadowed prefix: inner s now means another URI, so Name is foreign.
	shadow := "<s:ListBucketResult xmlns:s=\"urn:s3\"><s:MaxKeys>1</s:MaxKeys><s:IsTruncated>false</s:IsTruncated><s:Name xmlns:s=\"urn:z\">x</s:Name></s:ListBucketResult>"
	list_fails(t, shadow)
	// Binding restored after close: second s:Name is in scope again.
	restored := "<s:ListBucketResult xmlns:s=\"urn:s3\"><s:MaxKeys>1</s:MaxKeys><s:IsTruncated>false</s:IsTruncated><x xmlns:s=\"urn:z\"><s:Name>no</s:Name></x><s:Name>yes</s:Name></s:ListBucketResult>"
	r, o := parse_list_objects_v2(200, restored)
	testing.expect(t, o.kind == .Success && r.name == "yes", "restored binding")
	destroy_list_objects_v2(&r)
	// Default namespace undeclaration makes the child foreign.
	undecl := "<ListBucketResult xmlns=\"urn:s3\"><Name xmlns=\"\">x</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>"
	list_fails(t, undecl)
	// Unbound prefixes, bad bindings, duplicate attributes.
	list_fails(t, "<p:ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></p:ListBucketResult>")
	list_fails(t, LIST_HEAD + "<x q:a=\"1\"/></ListBucketResult>")
	list_fails(t, "<ListBucketResult xmlns:p=\"\"><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>")
	list_fails(t, "<ListBucketResult xmlns:xmlns=\"u\"><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>")
	list_fails(t, LIST_HEAD + "<x a=\"1\" a=\"2\"/></ListBucketResult>")
	list_fails(t, LIST_HEAD + "<x xmlns:p=\"u\" xmlns:q=\"u\" p:a=\"1\" q:a=\"2\"/></ListBucketResult>")
	free_all(context.temp_allocator)
}

// ------------------------------------------------------------ malformed input

@(test)
structure_rejections :: proc(t: ^testing.T) {
	ok_body :: "<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>"
	r, o := parse_list_objects_v2(200, ok_body)
	testing.expect(t, o.kind == .Success, "baseline")
	destroy_list_objects_v2(&r)
	bad := [?]string {
		"",
		"   ",
		"<ListBucketResult>",
		"<ListBucketResult></Other>",
		"<ListBucketResult><Name>b</ListBucketResult>",
		ok_body + ok_body, // multiple roots
		ok_body + "x", // trailing junk
		ok_body + "<a/>",
		"junk" + ok_body,
		" " + ok_body, // non-XML whitespace
		"<?xml version=\"1.0\"?><?xml version=\"1.0\"?>" + ok_body, // repeated declaration
		" <?xml version=\"1.0\"?>" + ok_body, // declaration not first
		"<!-- c --><?xml version=\"1.0\"?>" + ok_body,
		"<?xml version=\"1.1\"?>" + ok_body,
		"<?xml version=\"1.0\" encoding=\"latin1\"?>" + ok_body,
		"<?xml encoding=\"UTF-8\"?>" + ok_body,
		"<!DOCTYPE x>" + ok_body,
		"<!DOCTYPE x [<!ENTITY e \"v\">]>" + ok_body,
		"<ListBucketResult><!ENTITY e \"v\"><Name>b</Name></ListBucketResult>",
		"<!ENTITY e \"v\">" + ok_body,
		"<ListBucketResult><Name>&e;</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>",
		"<ListBucketResult><Name>&amp</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>",
		"<ListBucketResult><Name>&#0;</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>",
		"<ListBucketResult><Name>&#xD800;</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>",
		"<ListBucketResult><Name>&#x110000;</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>",
		"<ListBucketResult><Name>&#x99999999999;</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>",
		"<ListBucketResult><Name>&#;</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>",
		"<ListBucketResult><Name>&#X41;</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>",
		"<ListBucketResult><Name>a]]>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>",
		"<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated><x a=\"&bad;\"/></ListBucketResult>",
		"<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated><x a=\"<\"/></ListBucketResult>",
		"<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated><x a=1/></ListBucketResult>",
		"<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated><x a=\"1\"b=\"2\"/></ListBucketResult>",
		"<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated><a:b:c/></ListBucketResult>",
		"<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated><!-- a -- b --></ListBucketResult>",
		"<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated><?xml foo?></ListBucketResult>",
		"<ListBucketResult>text<Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>", // mixed container
		"<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated><![CDATA[x]]></ListBucketResult>",
		"<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult",
		"<Other><Name>b</Name></Other>",
		"<1bad/>",
		"<",
		"</ListBucketResult>",
	}
	for b, i in bad {
		r, o = parse_list_objects_v2(200, b)
		testing.expectf(t, o.kind != .Success, "case %d should fail: %s", i, b)
		destroy_list_objects_v2(&r)
		destroy_outcome(&o)
	}
	// Valid framing that must be accepted.
	good := [?]string {
		"<?xml version=\"1.0\"?>\n" + ok_body + "\n",
		"<?xml version='1.0' encoding='utf-8' standalone='yes'?>" + ok_body,
		"<!-- before --><?pi data?>" + ok_body + "<!-- after --><?pi?>  \n",
		"\r\n\t " + ok_body,
		"<ListBucketResult ><Name >b</Name ><MaxKeys\n>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult >",
	}
	for b, i in good {
		r, o = parse_list_objects_v2(200, b)
		testing.expectf(t, o.kind == .Success, "good case %d should pass", i)
		destroy_list_objects_v2(&r)
	}
}

@(test)
invalid_bytes_and_characters :: proc(t: ^testing.T) {
	// Mutate the body with forbidden literal bytes and characters.
	prefix := "<ListBucketResult><Name>"
	suffix := "</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>"
	bad_name := [?]string {
		"\x00", "\x01", "\x08", "\x0b", "\x0c", "\x1f", "\xff", "\xc0\x80", "\xed\xa0\x80", "\xf4\x90\x80\x80",
		"\xef\xbf\xbe", "\xef\xbf\xbf", "\xe3\x81", "\x80", "&#1;", "&#x1F;", "&#xFFFE;", "&#xFFFF;", "&#xDFFF;",
	}
	for b, i in bad_name {
		x := strings.concatenate({prefix, b, suffix}, context.temp_allocator)
		r, o := parse_list_objects_v2(200, x)
		testing.expectf(t, o.kind != .Success, "bad char case %d", i)
		destroy_list_objects_v2(&r)
	}
	good_name := [?]string{"\t\n\r", "é", "\U0001F600", "�", "퟿", "", "&#x10FFFF;", "&#9;", "&#x20;"}
	for b, i in good_name {
		x := strings.concatenate({prefix, b, suffix}, context.temp_allocator)
		r, o := parse_list_objects_v2(200, x)
		testing.expectf(t, o.kind == .Success, "good char case %d", i)
		destroy_list_objects_v2(&r)
	}
	free_all(context.temp_allocator)
}

// --------------------------------------------------------------------- limits

@(private = "file")
nested_list :: proc(extra_open: int, tail: string) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, LIST_HEAD)
	for _ in 0 ..< extra_open {strings.write_string(&sb, "<x>")}
	strings.write_string(&sb, tail)
	for _ in 0 ..< extra_open {strings.write_string(&sb, "</x>")}
	strings.write_string(&sb, "</ListBucketResult>")
	return strings.to_string(sb)
}

@(test)
depth_limits :: proc(t: ^testing.T) {
	o := probe(nested_list(63, "")) // deepest element at depth 64
	testing.expect_value(t, o.kind, Outcome_Kind.Success)
	o = probe(nested_list(64, ""))
	expect_local(t, o, .Limit)
	o = probe(nested_list(62, "<e/>")) // empty at depth 64
	testing.expect_value(t, o.kind, Outcome_Kind.Success)
	o = probe(nested_list(63, "<e/>")) // empty at depth 65
	expect_local(t, o, .Limit)
	o = probe(nested_list(10_000, ""))
	expect_local(t, o, .Limit)
	free_all(context.temp_allocator)
}

@(test)
node_limits :: proc(t: ^testing.T) {
	// LIST_HEAD accounts for 4 nodes (root + 3 fields).
	for c in ([?]struct {
			n:  int,
			ok: bool,
		}{{MAX_NODES - 4, true}, {MAX_NODES - 3, false}}) {
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		strings.write_string(&sb, LIST_HEAD)
		for _ in 0 ..< c.n {strings.write_string(&sb, "<a/>")}
		strings.write_string(&sb, "</ListBucketResult>")
		r, o := parse_list_objects_v2(200, strings.to_string(sb))
		if c.ok {
			testing.expect_value(t, o.kind, Outcome_Kind.Success)
		} else {
			expect_local(t, o, .Limit)
		}
		destroy_list_objects_v2(&r)
		free_all(context.temp_allocator)
	}
}

@(test)
attribute_limits :: proc(t: ^testing.T) {
	make_attrs :: proc(n: int, ns: bool) -> string {
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		strings.write_string(&sb, LIST_HEAD)
		strings.write_string(&sb, "<x")
		for i in 0 ..< n {
			strings.write_string(&sb, " a")
			strings.write_int(&sb, i)
			strings.write_string(&sb, "=\"v\"")
		}
		strings.write_string(&sb, "/></ListBucketResult>")
		return strings.to_string(sb)
	}
	o := probe(make_attrs(64, false))
	testing.expect_value(t, o.kind, Outcome_Kind.Success)
	o = probe(make_attrs(65, false))
	expect_local(t, o, .Limit)
	// 64 declarations plus one more attribute exceeds the cap (declarations count).
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, LIST_HEAD)
	strings.write_string(&sb, "<x")
	for i in 0 ..< 64 {
		strings.write_string(&sb, " xmlns:p")
		strings.write_int(&sb, i)
		strings.write_string(&sb, "=\"u\"")
	}
	strings.write_string(&sb, " z=\"1\"/></ListBucketResult>")
	o = probe(strings.to_string(sb))
	expect_local(t, o, .Limit)
	free_all(context.temp_allocator)
}

@(test)
byte_limit_inclusive :: proc(t: ^testing.T) {
	head := "<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>"
	buf := make([]u8, MAX_BYTES + 1)
	defer delete(buf)
	copy(buf, head)
	for i in len(head) ..< len(buf) {buf[i] = ' '}
	r, o := parse_list_objects_v2(200, string(buf[:MAX_BYTES]))
	testing.expect_value(t, o.kind, Outcome_Kind.Success)
	destroy_list_objects_v2(&r)
	_, o = parse_list_objects_v2(200, string(buf[:MAX_BYTES + 1]))
	expect_local(t, o, .Limit)
}

@(test)
ignored_branches_are_validated :: proc(t: ^testing.T) {
	// Extensions are skipped as units but still fully validated.
	list_fails(t, LIST_HEAD + "<Owner><ID>&bogus;</ID></Owner></ListBucketResult>")
	list_fails(t, LIST_HEAD + "<Owner><ID>x</Owner></ListBucketResult>")
	r, o := parse_list_objects_v2(200, LIST_HEAD + "<Owner><ID>x</ID><DisplayName>y</DisplayName></Owner><KeyCount>zzz</KeyCount></ListBucketResult>")
	testing.expect_value(t, o.kind, Outcome_Kind.Success) // KeyCount is never trusted
	destroy_list_objects_v2(&r)
}

// --------------------------------------------------------- other response ops

@(test)
list_buckets_and_errors :: proc(t: ^testing.T) {
	xml := "<ListAllMyBucketsResult><Buckets><Bucket><Name>a&amp;b&#9;&#10;&#13;&lt;&gt;&apos;&quot;猫</Name><CreationDate>2013-05-24T00:00:00Z</CreationDate></Bucket><Bucket><Name>two</Name><CreationDate>d</CreationDate></Bucket></Buckets></ListAllMyBucketsResult>"
	r, o := parse_list_buckets(200, xml)
	if expect_success(t, o) {
		testing.expect_value(t, len(r.buckets), 2)
		testing.expect_value(t, r.buckets[0].name, "a&b\t\n\r<>'\"猫")
		testing.expect_value(t, r.buckets[0].creation_date, "2013-05-24T00:00:00Z")
		testing.expect_value(t, r.buckets[1].name, "two")
	}
	destroy_list_buckets(&r)
	r, o = parse_list_buckets(200, "<ListAllMyBucketsResult><Buckets/></ListAllMyBucketsResult>")
	testing.expect(t, o.kind == .Success && len(r.buckets) == 0, "empty Buckets valid")
	destroy_list_buckets(&r)
	r, o = parse_list_buckets(200, "<ListAllMyBucketsResult></ListAllMyBucketsResult>")
	expect_local(t, o, .Wrong_Shape)
	r, o = parse_list_buckets(200, "<ListAllMyBucketsResult><Buckets/><Buckets/></ListAllMyBucketsResult>")
	expect_local(t, o, .Wrong_Shape)
	r, o = parse_list_buckets(200, "<ListAllMyBucketsResult><Buckets><Bucket><Name>a</Name></Bucket></Buckets></ListAllMyBucketsResult>")
	expect_local(t, o, .Wrong_Shape)
	r, o = parse_list_buckets(200, "<ListBucketResult/>")
	expect_local(t, o, .Wrong_Shape)

	// Typed errors.
	r, o = parse_list_buckets(403, "<Error><Code>AccessDenied</Code><Message>no &amp; yes</Message><Resource>/b</Resource><RequestId>R1</RequestId></Error>")
	testing.expect_value(t, o.kind, Outcome_Kind.Service_Error)
	testing.expect_value(t, o.error.status, u16(403))
	testing.expect_value(t, o.error.code, "AccessDenied")
	testing.expect_value(t, o.error.message, "no & yes")
	res, _ := o.error.resource.?
	rid, _ := o.error.request_id.?
	testing.expect_value(t, res, "/b")
	testing.expect_value(t, rid, "R1")
	destroy_outcome(&o)
	// code-only 400 with unknown code preserved; Message defaults to empty.
	_, o = parse_list_buckets(400, "<Error><Code>WeirdVendorThing</Code></Error>")
	testing.expect_value(t, o.kind, Outcome_Kind.Service_Error)
	testing.expect_value(t, o.error.code, "WeirdVendorThing")
	testing.expect_value(t, o.error.message, "")
	_, has_res := o.error.resource.?
	testing.expect(t, !has_res, "absent resource")
	destroy_outcome(&o)
	// Missing Code is local; non-2xx without Error is never success.
	_, o = parse_list_buckets(400, "<Error><Message>x</Message></Error>")
	expect_local(t, o, .Wrong_Shape)
	_, o = parse_list_buckets(500, "<ListAllMyBucketsResult><Buckets/></ListAllMyBucketsResult>")
	expect_local(t, o, .Wrong_Shape)
	_, o = parse_list_buckets(199, "<ListAllMyBucketsResult><Buckets/></ListAllMyBucketsResult>")
	expect_local(t, o, .Wrong_Shape)
	_, o = parse_list_buckets(503, "not xml")
	expect_local(t, o, .Malformed)
}

// A list of buckets that is only a part says so in one of three ways.
@(test)
list_buckets_in_pages :: proc(t: ^testing.T) {
	Case :: struct {
		extra: string,
		fails: bool,
		more:  bool,
	}
	for cs in ([]Case {
		{"", false, false},
		{"<IsTruncated>false</IsTruncated>", false, false},
		{"<IsTruncated>true</IsTruncated>", false, true},
		{"<IsTruncated>maybe</IsTruncated>", true, false},
		{"<IsTruncated>True</IsTruncated>", true, false},
		{"<IsTruncated/>", true, false},
		{"<IsTruncated><x/></IsTruncated>", true, false},
		{"<IsTruncated>false</IsTruncated><IsTruncated>false</IsTruncated>", true, false},
		{"<ContinuationToken>t</ContinuationToken>", false, true},
		{"<ContinuationToken/>", false, false},
		{"<ContinuationToken/><ContinuationToken/>", true, false},
		{"<NextContinuationToken>t</NextContinuationToken>", false, true},
		{"<NextContinuationToken></NextContinuationToken>", false, false},
		{"<NextContinuationToken/><NextContinuationToken/>", true, false},
		{"<IsTruncated>false</IsTruncated><ContinuationToken>t</ContinuationToken>", false, true},
		{"<Owner><IsTruncated>true</IsTruncated></Owner>", false, false}, // not of the list
	}) {
		body := strings.concatenate({"<ListAllMyBucketsResult><Buckets><Bucket><Name>one</Name><CreationDate>d</CreationDate></Bucket></Buckets>", cs.extra, "</ListAllMyBucketsResult>"}, context.temp_allocator)
		r, o := parse_list_buckets(200, body)
		defer destroy_list_buckets(&r)
		if cs.fails {
			testing.expectf(t, o.kind == .Local_Failure && o.failure == .Wrong_Shape && r.backing == nil, "%s: %v", cs.extra, o)
			continue
		}
		testing.expectf(t, o.kind == .Success && r.more == cs.more && len(r.buckets) == 1 && r.buckets[0].name == "one", "%s: %v %v", cs.extra, o, r)
	}
}

@(test)
embedded_errors_on_200 :: proc(t: ^testing.T) {
	slow := "<Error><Code>SlowDown</Code><Message>retry</Message></Error>"
	internal := "<Error><Code>InternalError</Code><Message>We encountered an internal error.</Message><RequestId>q</RequestId></Error>"
	_, o := parse_copy_object(200, slow)
	testing.expect_value(t, o.kind, Outcome_Kind.Service_Error)
	testing.expect_value(t, o.error.status, u16(200))
	testing.expect_value(t, o.error.code, "SlowDown")
	destroy_outcome(&o)
	_, o = parse_complete_multipart(200, internal)
	testing.expect_value(t, o.kind, Outcome_Kind.Service_Error)
	testing.expect_value(t, o.error.code, "InternalError")
	destroy_outcome(&o)
	_, o = parse_delete_objects(200, slow)
	testing.expect_value(t, o.kind, Outcome_Kind.Service_Error)
	destroy_outcome(&o)
	_, o = parse_create_multipart(200, slow)
	testing.expect_value(t, o.kind, Outcome_Kind.Service_Error)
	destroy_outcome(&o)
	_, o = parse_list_objects_v2(200, slow)
	testing.expect_value(t, o.kind, Outcome_Kind.Service_Error)
	destroy_outcome(&o)
	// Error missing Code on 200 Copy: local failure, not success.
	_, o = parse_copy_object(200, "<Error><Message>m</Message></Error>")
	expect_local(t, o, .Wrong_Shape)
}

@(test)
delete_copy_create_results :: proc(t: ^testing.T) {
	d := "<DeleteResult><Deleted><Key>a</Key></Deleted><Error><Key>b</Key><Code>Denied</Code><Message>no &amp; yes</Message></Error><Deleted><Key>c</Key></Deleted></DeleteResult>"
	r, o := parse_delete_objects(200, d)
	if expect_success(t, o) {
		testing.expect_value(t, len(r.deleted), 2)
		testing.expect_value(t, r.deleted[0], "a")
		testing.expect_value(t, r.deleted[1], "c")
		testing.expect_value(t, len(r.errors), 1)
		testing.expect_value(t, r.errors[0].key, "b")
		testing.expect_value(t, r.errors[0].code, "Denied")
		testing.expect_value(t, r.errors[0].message, "no & yes")
	}
	destroy_delete_objects(&r)
	r, o = parse_delete_objects(200, "<DeleteResult/>") // quiet empty result
	testing.expect(t, o.kind == .Success && len(r.deleted) == 0 && len(r.errors) == 0, "quiet empty")
	destroy_delete_objects(&r)
	_, o = parse_delete_objects(200, "<DeleteResult><Error><Key>b</Key><Code>c</Code></Error></DeleteResult>")
	expect_local(t, o, .Wrong_Shape)

	cp, o2 := parse_copy_object(200, "<CopyObjectResult><LastModified>date</LastModified><ETag>&quot;a&quot;</ETag></CopyObjectResult>")
	if expect_success(t, o2) {
		testing.expect_value(t, cp.last_modified, "date")
		testing.expect_value(t, cp.etag, "\"a\"")
	}
	destroy_copy_object(&cp)
	_, o2 = parse_copy_object(200, "<CopyObjectResult><LastModified>d</LastModified></CopyObjectResult>")
	expect_local(t, o2, .Wrong_Shape)

	cr, o3 := parse_create_multipart(200, "<InitiateMultipartUploadResult><Bucket>bucket</Bucket><Key>a&amp;b</Key><UploadId>id</UploadId></InitiateMultipartUploadResult>")
	if expect_success(t, o3) {
		testing.expect_value(t, cr.bucket, "bucket")
		testing.expect_value(t, cr.key, "a&b")
		testing.expect_value(t, cr.upload_id, "id")
	}
	destroy_create_multipart(&cr)
	_, o3 = parse_create_multipart(200, "<InitiateMultipartUploadResult><Bucket>b</Bucket><Key>k</Key></InitiateMultipartUploadResult>")
	expect_local(t, o3, .Wrong_Shape)
}

@(test)
complete_multipart_compat :: proc(t: ^testing.T) {
	full := "<CompleteMultipartUploadResult><Location>http://l</Location><Bucket>b</Bucket><Key>k&amp;</Key><ETag>&quot;abc-2&quot;</ETag></CompleteMultipartUploadResult>"
	r, o := parse_complete_multipart(200, full)
	if expect_success(t, o) {
		testing.expect_value(t, r.location, "http://l")
		testing.expect_value(t, r.bucket, "b")
		testing.expect_value(t, r.key, "k&")
		testing.expect_value(t, r.etag, "\"abc-2\"")
	}
	destroy_complete_multipart(&r)
	r, o = parse_complete_multipart(200, "<CompleteMultipartUploadResult><ETag>e</ETag></CompleteMultipartUploadResult>")
	testing.expect(t, o.kind == .Success && r.location == "" && r.bucket == "" && r.key == "" && r.etag == "e", "etag only")
	destroy_complete_multipart(&r)

	invalid := [?]string {
		"<CompleteMultipartUploadResult><ETag></ETag></CompleteMultipartUploadResult>", // empty ETag
		"<CompleteMultipartUploadResult><ETag>a</ETag><ETag>b</ETag></CompleteMultipartUploadResult>", // duplicate
		"<CompleteMultipartUploadResult/>", // missing ETag
		"<Other/>",
		"<CompleteMultipartUploadResult>",
		"not xml",
		"<Error><Message>no code</Message></Error>", // malformed root Error
		"<!DOCTYPE x><CompleteMultipartUploadResult><ETag>e</ETag></CompleteMultipartUploadResult>",
	}
	for b, i in invalid {
		_, o = parse_complete_multipart(200, b)
		testing.expectf(t, o.kind == .Service_Error, "invalid completion %d", i)
		testing.expect_value(t, o.error.status, u16(200))
		testing.expect_value(t, o.error.code, "InvalidResponse")
		testing.expect_value(t, o.error.message, "invalid completion XML")
		_, has := o.error.resource.?
		testing.expect(t, !has, "no resource")
		destroy_outcome(&o)
	}
	_, o = parse_complete_multipart(500, full) // non-2xx never success
	testing.expect_value(t, o.kind, Outcome_Kind.Service_Error)
	testing.expect_value(t, o.error.status, u16(500))
	// Resource failures stay local.
	_, o = parse_complete_multipart(200, nested_list(64, ""))
	expect_local(t, o, .Limit)
	free_all(context.temp_allocator)
}

// ------------------------------------------------------------------- encoders

@(test)
encode_delete_bytes :: proc(t: ^testing.T) {
	x, f := encode_delete_objects_request({"a&b", "two"}, true)
	testing.expect_value(t, f, Failure.None)
	testing.expect_value(t, string(x), "<Delete><Object><Key>a&amp;b</Key></Object><Object><Key>two</Key></Object><Quiet>true</Quiet></Delete>")
	delete(x)
	x, f = encode_delete_objects_request({"a&b", "two"}, false)
	testing.expect_value(t, string(x), "<Delete><Object><Key>a&amp;b</Key></Object><Object><Key>two</Key></Object><Quiet>false</Quiet></Delete>")
	delete(x)
	x, f = encode_delete_objects_request({"q<>\"'\r\n\t猫", "q<>\"'\r\n\t猫"}, false) // duplicates preserved
	testing.expect_value(t, string(x), "<Delete><Object><Key>q&lt;&gt;&quot;&apos;&#13;\n\t猫</Key></Object><Object><Key>q&lt;&gt;&quot;&apos;&#13;\n\t猫</Key></Object><Quiet>false</Quiet></Delete>")
	delete(x)
	// Encoded request survives the Rust-style key round trip through our text rules.
	_, f = encode_delete_objects_request({}, false)
	testing.expect_value(t, f, Failure.Invalid_Argument)
	_, f = encode_delete_objects_request({"a\x01"}, false)
	testing.expect_value(t, f, Failure.Invalid_Argument)
	_, f = encode_delete_objects_request({"a\xff"}, false)
	testing.expect_value(t, f, Failure.Invalid_Argument)
	_, f = encode_delete_objects_request({"a\xef\xbf\xbe"}, false)
	testing.expect_value(t, f, Failure.Invalid_Argument)
	keys := make([]string, MAX_DELETE_KEYS + 1)
	defer delete(keys)
	for i in 0 ..< len(keys) {keys[i] = "k"}
	x, f = encode_delete_objects_request(keys[:MAX_DELETE_KEYS], false)
	testing.expect_value(t, f, Failure.None)
	delete(x)
	_, f = encode_delete_objects_request(keys, false)
	testing.expect_value(t, f, Failure.Invalid_Argument)
}

@(test)
encode_complete_bytes :: proc(t: ^testing.T) {
	x, f := encode_complete_multipart_request({{1, "\"abc\""}})
	testing.expect_value(t, f, Failure.None)
	testing.expect_value(t, string(x), "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>&quot;abc&quot;</ETag></Part></CompleteMultipartUpload>")
	delete(x)
	x, f = encode_complete_multipart_request({{65535, "b\r"}, {2, "a"}, {2, "a"}})
	testing.expect_value(t, string(x), "<CompleteMultipartUpload><Part><PartNumber>65535</PartNumber><ETag>b&#13;</ETag></Part><Part><PartNumber>2</PartNumber><ETag>a</ETag></Part><Part><PartNumber>2</PartNumber><ETag>a</ETag></Part></CompleteMultipartUpload>")
	delete(x)
	_, f = encode_complete_multipart_request({})
	testing.expect_value(t, f, Failure.Invalid_Argument)
	_, f = encode_complete_multipart_request({{1, ""}})
	testing.expect_value(t, f, Failure.Invalid_Argument)
	_, f = encode_complete_multipart_request({{1, "a\x00"}})
	testing.expect_value(t, f, Failure.Invalid_Argument)
	parts := make([]Completed_Part, MAX_PARTS + 1)
	defer delete(parts)
	for i in 0 ..< len(parts) {parts[i] = {1, "e"}}
	x, f = encode_complete_multipart_request(parts[:MAX_PARTS])
	testing.expect_value(t, f, Failure.None)
	delete(x)
	_, f = encode_complete_multipart_request(parts)
	testing.expect_value(t, f, Failure.Invalid_Argument)
}

@(test)
encode_output_cap :: proc(t: ^testing.T) {
	// 1000 keys of 6000 '&' expand to > 16 MiB: Limit, nothing allocated.
	big := strings.repeat("&", 6000)
	defer delete(big)
	keys := make([]string, MAX_DELETE_KEYS)
	defer delete(keys)
	for i in 0 ..< len(keys) {keys[i] = big}
	_, f := encode_delete_objects_request(keys, false)
	testing.expect_value(t, f, Failure.Limit)
}

@(test)
encode_round_trips_through_decoder_text_rules :: proc(t: ^testing.T) {
	// ODIN-EXTRA: escaping inverts under the parser (CR via &#13; survives).
	w := Writer{counting = true}
	put_element(&w, "Key", "a\r&<>\"'\t\n猫")
	buf := make([]u8, w.pos)
	defer delete(buf)
	w = Writer{buf = buf}
	put_element(&w, "Key", "a\r&<>\"'\t\n猫")
	xml := strings.concatenate({"<CopyObjectResult><LastModified>x</LastModified>", string(buf), "</CopyObjectResult>"})
	defer delete(xml)
	d, f := parse_document(transmute([]u8)xml, context.allocator)
	defer document_destroy(&d)
	testing.expect_value(t, f, Failure.None)
	testing.expect_value(t, leaf_bytes(&d, 2), "a\r&<>\"'\t\n猫")
}

// ----------------------------------------------- ownership, lifetime, failure

@(test)
result_does_not_alias_input :: proc(t: ^testing.T) {
	src := strings.clone(LIST_HEAD + "<NextContinuationToken>tok&amp;1</NextContinuationToken></ListBucketResult>")
	defer delete(src)
	// make it truncated-agnostic; token retained across overwrite and page destruction
	r, o := parse_list_objects_v2(200, src)
	if !expect_success(t, o) {return}
	raw := transmute([]u8)src
	for i in 0 ..< len(raw) {raw[i] = 'Z'}
	nt, _ := r.next_continuation_token.?
	testing.expect_value(t, nt, "tok&1")
	testing.expect_value(t, r.name, "b")
	kept := strings.clone(nt)
	destroy_list_objects_v2(&r)
	testing.expect_value(t, kept, "tok&1")
	delete(kept)
}

Fail_Allocator :: struct {
	backing: mem.Allocator,
	count:   int,
	fail_at: int, // 1-based index of the allocation that fails; 0 = never
	failed:  bool,
}

fail_allocator_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	f := (^Fail_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.count += 1
		if f.fail_at != 0 && f.count == f.fail_at {
			f.failed = true
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
allocation_failure_sweep_no_leaks_no_partial :: proc(t: ^testing.T) {
	xml := "<?xml version=\"1.0\"?><ListBucketResult xmlns=\"urn:s3\" xmlns:e=\"urn:e\"><Name>b</Name><Prefix>p%2F</Prefix><MaxKeys>2</MaxKeys><IsTruncated>true</IsTruncated><EncodingType>url</EncodingType><NextContinuationToken>t</NextContinuationToken><Contents><Key>k%20</Key><LastModified>t</LastModified><ETag>e</ETag><Size>1</Size></Contents><CommonPrefixes><Prefix>a%2F</Prefix></CommonPrefixes><e:x a=\"1\"/></ListBucketResult>"
	err_xml := "<Error><Code>X</Code><Message>m</Message><Resource>/r</Resource></Error>"
	for fail_at in 1 ..= 40 {
		for body in ([?]string{xml, err_xml}) {
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			fa := Fail_Allocator {
				backing = mem.tracking_allocator(&track),
				fail_at = fail_at,
			}
			alloc := mem.Allocator{fail_allocator_proc, &fa}
			r, o := parse_list_objects_v2(200, body, alloc)
			if fa.failed {
				testing.expect_value(t, o.kind, Outcome_Kind.Local_Failure)
				testing.expect_value(t, o.failure, Failure.Allocation)
				testing.expect(t, r.backing == nil && r.contents == nil && len(r.name) == 0, "no partial result")
				testing.expect(t, o.error.backing == nil, "no error allocation on failure")
			}
			destroy_list_objects_v2(&r, alloc)
			destroy_outcome(&o, alloc)
			testing.expectf(t, len(track.allocation_map) == 0, "leak at fail_at=%d", fail_at)
			mem.tracking_allocator_destroy(&track)
		}
	}
}

@(test)
encoder_allocation_failure :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	fa := Fail_Allocator {
		backing = mem.tracking_allocator(&track),
		fail_at = 1,
	}
	_, f := encode_delete_objects_request({"a"}, true, mem.Allocator{fail_allocator_proc, &fa})
	testing.expect_value(t, f, Failure.Allocation)
	testing.expect_value(t, len(track.allocation_map), 0)
}

// ------------------------------------------------------------------- machine

@(test)
machine_declaration_and_root_rules :: proc(t: ^testing.T) {
	m := machine_init()
	testing.expect(t, machine_step(&m, .Decl) && machine_step(&m, .Start) && machine_step(&m, .End_Match), "decl root")
	testing.expect_value(t, m.phase, Phase.Root_Closed)
	testing.expect(t, machine_step(&m, .Eof), "eof")
	testing.expect_value(t, m.phase, Phase.Accepted)
	testing.expect_value(t, machine_verdict(&m), Verdict.Success)

	m = machine_init()
	machine_step(&m, .Misc)
	testing.expect(t, !machine_step(&m, .Decl), "decl after other event")
	testing.expect(t, !machine_step(&m, .Eof), "failure absorbing")
	testing.expect_value(t, m.phase, Phase.Failed)

	m = machine_init()
	machine_step(&m, .Empty, true)
	machine_step(&m, .Eof)
	testing.expect_value(t, machine_verdict(&m), Verdict.Service_Error)

	m = machine_init()
	machine_step(&m, .Empty)
	testing.expect(t, !machine_step(&m, .Start), "second root")

	m = machine_init()
	testing.expect(t, !machine_step(&m, .Eof), "no root")
	m = machine_init()
	machine_step(&m, .Start)
	testing.expect(t, !machine_step(&m, .Eof), "unclosed root")
	m = machine_init()
	testing.expect(t, !machine_step(&m, .Text_Data), "data before root")
	m = machine_init()
	machine_step(&m, .Start)
	machine_step(&m, .End_Match)
	testing.expect(t, !machine_step(&m, .Text_Data), "data after root")
}

@(test)
machine_limit_boundaries :: proc(t: ^testing.T) {
	// Same small bounds as parser.qnt (max_depth 2, max_nodes 3).
	m := machine_init(2, 3)
	testing.expect(t, machine_step(&m, .Start) && machine_step(&m, .Start), "depth 2 ok")
	testing.expect(t, !machine_step(&m, .Empty), "depth 3 rejected")
	testing.expect(t, m.limit_hit, "limit flagged")

	m = machine_init(2, 3)
	machine_step(&m, .Start)
	testing.expect(t, machine_step(&m, .Empty) && machine_step(&m, .Empty), "3 nodes ok")
	testing.expect(t, !machine_step(&m, .Empty), "4th node rejected")
	testing.expect_value(t, m.nodes, 3)
}
