use soko_s3_core::{
    S3Protocol,
    auth::{ResolvedRoute, parse_valid_host_header, resolve_route},
    conditional::{ETagListCondition, IfRangeHeader, parse_etag_list, parse_if_range},
    range::{RangeHeaderParse, RangeSpec, parse_range_header, resolve_range},
    range_plan::{
        Chunk, ChunkExpectation, CoalesceConfig, plan_coalesced_ranges, validate_range_chunk,
    },
    types::{
        AddressingMode, BucketName, ETag, EndpointConfig, HttpRequestHead, HttpResponseHead,
        Timestamp,
    },
    xml::*,
};

fn endpoint(url: &str) -> EndpointConfig {
    EndpointConfig {
        endpoint_url: url.into(),
        region: "us-east-1".into(),
        addressing: AddressingMode::PathStyle,
    }
}

fn request(method: http::Method, uri: &str) -> HttpRequestHead {
    HttpRequestHead {
        method,
        uri: uri.into(),
        headers: vec![],
    }
}

#[test]
fn bucket_endpoint_and_http_dates_validate_boundaries() {
    for value in ["a-.b", "a.-b"] {
        assert!(BucketName::new(value).is_err());
    }
    assert!(
        endpoint("http://user:pass@127.0.0.1:9000")
            .validate()
            .is_err()
    );
    assert!(endpoint("http://[::1]:9000").validate().is_ok());
    for date in [
        "Sun, 06 Nov 1994 08:49:37 GMT",
        "Sunday, 06-Nov-94 08:49:37 GMT",
        "Sun Nov  6 08:49:37 1994",
    ] {
        assert_eq!(
            Timestamp::parse_http_date(date).unwrap(),
            Timestamp(784111777)
        );
        assert_eq!(
            parse_if_range(date).unwrap(),
            IfRangeHeader::HttpDate(Timestamp(784111777))
        );
    }
    assert!(Timestamp::parse_http_date("Sun, 32 Nov 1994 08:49:37 GMT").is_err());
}

#[test]
fn host_and_route_reject_ambiguous_requests() {
    assert_eq!(parse_valid_host_header("[::1]:9000").unwrap(), "[::1]");
    assert_eq!(
        parse_valid_host_header("EXAMPLE.com:80").unwrap(),
        "example.com"
    );
    for value in [
        "",
        "example:99999",
        "example:+80",
        "example:",
        "[::1",
        "user@host",
        "host/path",
    ] {
        assert!(parse_valid_host_header(value).is_err(), "{value}");
    }
    let mut head = request(http::Method::GET, "/bucket/key");
    head.headers = vec![
        ("Host".into(), "example.com".into()),
        ("host".into(), "example.com".into()),
    ];
    assert!(resolve_route(&head, &[]).is_err());
    head.headers.clear();
    for (method, path) in [
        (http::Method::GET, "/bucket/%2e%2e/key"),
        (http::Method::DELETE, "/bucket?acl"),
        (http::Method::PUT, "/bucket?policy"),
        (http::Method::GET, "/bucket?list-type=1"),
        (http::Method::PUT, "/bucket/key?partNumber=1"),
        (http::Method::POST, "/bucket/key?uploads&uploadId=x"),
        (http::Method::GET, "/bucket?prefix=a&prefix=b"),
        (http::Method::GET, "/bucket?max-keys=+5"),
    ] {
        let error = resolve_route(&request(method, path), &[]).unwrap_err();
        assert!([400, 501].contains(&error.status), "{path}: {error:?}");
    }
    let mut copy = request(http::Method::PUT, "/bucket/key");
    copy.headers
        .push(("x-amz-copy-source".into(), "/bucket/%2e%2e/key".into()));
    assert!(resolve_route(&copy, &[]).is_err());
    copy.uri.push_str("?uploadId=x&partNumber=1");
    assert_eq!(resolve_route(&copy, &[]).unwrap_err().status, 501);
    assert!(matches!(
        resolve_route(&request(http::Method::GET, "/bucket?max-keys=5000"), &[]),
        Ok(ResolvedRoute::ListObjectsV2 { max_keys: 1000, .. })
    ));
}

#[test]
fn range_overflows_clamp_only_end_and_suffix() {
    let closed = RangeSpec::Closed {
        first: 0,
        last: u64::MAX,
    };
    assert_eq!(
        parse_range_header("bytes=0-99999999999999999999999999"),
        RangeHeaderParse::Valid(closed)
    );
    assert_eq!(
        resolve_range(closed, 8).map(|r| (r.first, r.last)),
        Some((0, 7))
    );
    assert!(resolve_range(closed, 0).is_none());
    assert_eq!(
        parse_range_header("bytes=-99999999999999999999999999"),
        RangeHeaderParse::Valid(RangeSpec::Suffix { count: u64::MAX })
    );
    assert_eq!(
        parse_range_header("bytes=99999999999999999999999999-"),
        RangeHeaderParse::UnsatisfiableSyntax
    );
}

#[test]
fn conditional_parsers_keep_quoted_commas_and_reject_bad_lists() {
    assert_eq!(parse_etag_list("*").unwrap(), ETagListCondition::Wildcard);
    assert_eq!(
        parse_etag_list("\"a,b\", W/\"v\"").unwrap(),
        ETagListCondition::Tags(vec![
            ETag::parse("\"a,b\"").unwrap(),
            ETag::parse("W/\"v\"").unwrap()
        ])
    );
    for value in ["\"unterminated", "\"x\",", "\"x\"garbage", "*,\"x\""] {
        assert!(parse_etag_list(value).is_err());
    }
    for value in ["\"v\"", "W/\"v\""] {
        assert!(matches!(parse_if_range(value), Ok(IfRangeHeader::ETag(_))));
    }
}

#[test]
fn coalesced_containment_and_chunk_header_validation() {
    let config = CoalesceConfig {
        gap_bytes: 0,
        max_merged_span_bytes: 4,
        max_overfetch_bytes: 0,
    };
    let plan = plan_coalesced_ranges(&[(0, 4), (1, 2)], 8, config).unwrap();
    assert_eq!(plan.spans, vec![Chunk { first: 0, last: 3 }]);
    assert_eq!(plan.mappings[1].offset_in_span, 1);
    let over_limit_plan = plan_coalesced_ranges(&[(0, 5), (1, 2)], 8, config).unwrap();
    assert_eq!(over_limit_plan.spans, vec![Chunk { first: 0, last: 4 }]);
    assert_eq!(over_limit_plan.mappings[1].span_index, Some(0));
    assert_eq!(over_limit_plan.mappings[1].offset_in_span, 1);
    let tag = ETag::parse("\"x\"").unwrap();
    let expected = ChunkExpectation {
        first: 0,
        last: 3,
        total_size: 8,
        etag: tag,
    };
    let mut head = HttpResponseHead {
        status: 206,
        headers: vec![
            ("Content-Range".into(), " \tBYTES 0-3/8\t".into()),
            ("ETag".into(), "\"x\"".into()),
        ],
    };
    assert!(validate_range_chunk(&head, &expected, 4).is_ok());
    head.headers
        .push(("content-range".into(), "bytes 0-3/8".into()));
    assert!(validate_range_chunk(&head, &expected, 4).is_err());
    head.headers.pop();
    head.status = 200;
    assert!(validate_range_chunk(&head, &expected, 4).is_err());
}

#[test]
fn duplicate_object_response_headers_are_rejected() {
    let protocol = S3Protocol::new(endpoint("http://localhost"), None);
    for (name, value) in [
        ("content-length", "4"),
        ("etag", "\"v\""),
        ("last-modified", "Sun, 06 Nov 1994 08:49:37 GMT"),
    ] {
        let head = HttpResponseHead {
            status: 200,
            headers: vec![
                (name.into(), value.into()),
                (name.to_ascii_uppercase(), value.into()),
            ],
        };
        assert!(protocol.parse_get_head(&head).is_err(), "{name}");
    }
}

#[test]
fn xml_limits_strict_leaf_and_url_decoding() {
    assert!(
        parse_delete_objects_request_xml(
            "<Delete xmlns=\"urn:s3\" note=\"a&amp;b\"><Object><Key>x</Key></Object></Delete>"
        )
        .is_ok()
    );
    assert!(
        parse_delete_objects_request_xml(
            "<Delete note=\"&unknown;\"><Object><Key>x</Key></Object></Delete>"
        )
        .is_err()
    );
    assert!(parse_delete_objects_request_xml("<Delete/>").is_err());
    let objects = "<Object><Key>x</Key></Object>".repeat(1001);
    assert!(parse_delete_objects_request_xml(&format!("<Delete>{objects}</Delete>")).is_err());
    assert!(parse_complete_multipart_request_xml("<CompleteMultipartUpload/>").is_err());
    assert!(
        parse_delete_objects_request_xml("<Delete><Object><Key><nested/></Key></Object></Delete>")
            .is_err()
    );
    assert!(
        parse_delete_objects_request_xml(
            "<Delete><Object><Key>a</Key><Key>b</Key></Object></Delete>"
        )
        .is_err()
    );
    assert!(
        parse_delete_objects_request_xml("\u{a0}<Delete><Object><Key>x</Key></Object></Delete>")
            .is_err()
    );
    let nodes = "<a/>".repeat(65537);
    assert!(
        parse_delete_objects_request_xml(&format!(
            "<Delete><Object><Key>x</Key></Object>{nodes}</Delete>"
        ))
        .is_err()
    );
    let xml = "<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated><EncodingType>url</EncodingType><StartAfter>a+b%2Fc</StartAfter><ContinuationToken>c%2Fd</ContinuationToken><NextContinuationToken>a%2Fb</NextContinuationToken><Contents><Key>a+b%2Fc</Key><LastModified>d</LastModified><ETag>e</ETag><Size>1</Size></Contents><CommonPrefixes><Prefix>a%2F</Prefix><Prefix>b%2F</Prefix></CommonPrefixes></ListBucketResult>";
    let list = parse_list_objects_v2_xml(xml).unwrap();
    assert_eq!(list.prefix, "");
    assert_eq!(list.start_after.as_deref(), Some("a b/c"));
    assert_eq!(list.continuation_token.as_deref(), Some("c/d"));
    let encoded = soko_s3_core::xml::encode_list_objects_v2_xml(&list).unwrap();
    assert_eq!(parse_list_objects_v2_xml(&encoded).unwrap(), list);
    let mut absent = list.clone();
    absent.start_after = None;
    absent.continuation_token = None;
    let encoded_absent = soko_s3_core::xml::encode_list_objects_v2_xml(&absent).unwrap();
    assert!(!encoded_absent.contains("<StartAfter>"));
    assert!(!encoded_absent.contains("<ContinuationToken>"));
    assert_eq!(parse_list_objects_v2_xml(&encoded_absent).unwrap(), absent);
    assert_eq!(list.contents[0].key, "a b/c");
    assert_eq!(list.common_prefixes, vec!["a/", "b/"]);
    assert_eq!(list.next_continuation_token.as_deref(), Some("a/b"));
    assert_eq!(
        parse_complete_multipart_result_or_error_xml(
            "<Error><Code>SlowDown</Code><Message>retry</Message></Error>"
        )
        .unwrap_err()
        .code,
        "SlowDown"
    );
}

#[test]
fn sigv4_presigned_auth_and_query_ambiguity() {
    use soko_s3_core::{
        sigv4::{presign_url, verify_request},
        types::{BucketScope, Capabilities, Credentials, KeyEntry, ObjectKey},
    };
    let now = Timestamp(1_445_412_480);
    let credentials = Credentials {
        access_key_id: "id".into(),
        secret_access_key: "test-secret".into(),
        session_token: None,
    };
    let entry = KeyEntry {
        access_key_id: "id".into(),
        secret_access_key: "test-secret".into(),
        caps: Capabilities::default(),
        scope: BucketScope::All,
    };
    let url = presign_url(
        &endpoint("https://example.test"),
        &credentials,
        http::Method::GET,
        &BucketName::new("bucket").unwrap(),
        &ObjectKey::new("key").unwrap(),
        60,
        now,
    )
    .unwrap();
    let mut head = request(http::Method::GET, &url);
    head.headers.push(("host".into(), "example.test".into()));
    head.headers
        .push(("x-amz-content-sha256".into(), "a".repeat(64)));
    assert!(
        verify_request(&head, "us-east-1", now, false, true, false, |_| Some(
            &entry
        ))
        .is_ok()
    );
    let mut duplicate = head.clone();
    duplicate.uri.push_str("&X-Amz-Algorithm=AWS4-HMAC-SHA256");
    assert_eq!(
        verify_request(&duplicate, "us-east-1", now, false, true, false, |_| Some(
            &entry
        ))
        .unwrap_err()
        .code,
        "AuthorizationQueryParametersError"
    );
    let mut mixed = head.clone();
    mixed.headers.push(("authorization".into(), "test".into()));
    assert_eq!(
        verify_request(&mixed, "us-east-1", now, false, true, false, |_| Some(
            &entry
        ))
        .unwrap_err()
        .code,
        "AuthorizationQueryParametersError"
    );
    let mut bad_expiry = head;
    bad_expiry.uri = bad_expiry
        .uri
        .replace("X-Amz-Expires=60", "X-Amz-Expires=+60");
    assert_eq!(
        verify_request(&bad_expiry, "us-east-1", now, false, true, false, |_| Some(
            &entry
        ))
        .unwrap_err()
        .code,
        "AuthorizationQueryParametersError"
    );
}

#[test]
fn sigv4_empty_query_segments_and_stream_size_limit() {
    use soko_s3_core::{
        sigv4::{PayloadHashMode, StreamingSigV4Verifier, sign_request},
        types::Credentials,
    };
    let creds = Credentials {
        access_key_id: "id".into(),
        secret_access_key: "test-secret".into(),
        session_token: None,
    };
    let now = Timestamp(1_445_412_480);
    for (clean, extra) in [("/", "/?"), ("/?a=1&b=2", "/?a=1&&b=2")] {
        let mut a = request(http::Method::GET, clean);
        a.headers.push(("host".into(), "example.test".into()));
        let mut b = request(http::Method::GET, extra);
        b.headers.push(("host".into(), "example.test".into()));
        sign_request(
            &mut a,
            &creds,
            "us-east-1",
            &PayloadHashMode::UnsignedPayload,
            now,
        )
        .unwrap();
        sign_request(
            &mut b,
            &creds,
            "us-east-1",
            &PayloadHashMode::UnsignedPayload,
            now,
        )
        .unwrap();
        assert_eq!(a.headers, b.headers);
    }
    let mut verifier = StreamingSigV4Verifier::new(
        "secret",
        "20151021T072800Z",
        "us-east-1",
        &"0".repeat(64),
        u64::MAX,
    );
    let line = format!("1000001;chunk-signature={}\r\n", "0".repeat(64));
    let error = verifier.feed(line.as_bytes()).unwrap_err();
    assert_eq!(error.status, 400);
    assert_eq!(error.code, "InvalidRequest");
}

#[test]
fn object_head_exposes_content_type() {
    let protocol = S3Protocol::new(endpoint("http://localhost"), None);
    let with_type = HttpResponseHead {
        status: 200,
        headers: vec![
            ("Content-Type".into(), "application/pdf".into()),
            ("content-length".into(), "4".into()),
        ],
    };
    let meta = protocol.parse_head_response(&with_type).unwrap();
    assert_eq!(meta.content_type.as_deref(), Some("application/pdf"));
    let without_type = HttpResponseHead {
        status: 200,
        headers: vec![("content-length".into(), "4".into())],
    };
    assert_eq!(
        protocol.parse_get_head(&without_type).unwrap().content_type,
        None
    );
}
