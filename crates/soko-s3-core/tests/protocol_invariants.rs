use proptest::prelude::*;
use soko_s3_core::range::{RangeHeaderParse, RangeSpec, parse_range_header, resolve_range};

proptest! {
    #[test]
    fn resolved_ranges_have_positive_length_and_fit(first: u64, last: u64, size: u64) {
        for spec in [RangeSpec::Closed { first, last }, RangeSpec::FromStart { first }, RangeSpec::Suffix { count: first }] {
            if let Some(range) = resolve_range(spec, size) {
                prop_assert!(range.first <= range.last);
                prop_assert!(range.last < size);
                let length = range.length();
                prop_assert!(length.is_some_and(|len| len > 0 && len <= size));
            }
        }
    }
}

#[test]
fn syntax_and_boundaries_are_distinct() {
    assert_eq!(
        parse_range_header("bytes=1-2,3-4"),
        RangeHeaderParse::IgnoreMultiRange
    );
    assert_eq!(
        parse_range_header("items=1-2"),
        RangeHeaderParse::IgnoreMalformedOrUnit
    );
    assert_eq!(
        parse_range_header("bytes=18446744073709551616-"),
        RangeHeaderParse::UnsatisfiableSyntax
    );
    assert!(resolve_range(RangeSpec::Suffix { count: 0 }, 1).is_none());
    assert!(resolve_range(RangeSpec::FromStart { first: 0 }, 0).is_none());
    assert!(resolve_range(RangeSpec::Closed { first: 2, last: 1 }, 4).is_none());
    let range = resolve_range(RangeSpec::Suffix { count: 9 }, 3);
    assert_eq!(range.map(|r| (r.first, r.last)), Some((0, 2)));
}

#[test]
fn conditional_weak_and_date_rules() {
    use soko_s3_core::{conditional::*, types::*};
    let strong = ETag {
        weak: false,
        opaque_tag: "v".into(),
    };
    let weak = ETag {
        weak: true,
        opaque_tag: "v".into(),
    };
    let condition = ETagListCondition::Tags(vec![weak.clone()]);
    assert_eq!(
        eval_conditional(
            ConditionalMethod::Get,
            Some(&strong),
            Some(Timestamp(4)),
            Some(&condition),
            None,
            None,
            None
        ),
        ConditionalOutcome::PreconditionFailed412
    );
    assert_eq!(
        eval_conditional(
            ConditionalMethod::Get,
            Some(&strong),
            Some(Timestamp(4)),
            None,
            None,
            Some(&condition),
            None
        ),
        ConditionalOutcome::NotModified304
    );
    assert_eq!(
        eval_if_range(&IfRangeHeader::ETag(weak), &strong, Timestamp(4), false),
        IfRangeOutcome::FullObject200
    );
    assert_eq!(
        eval_if_range(
            &IfRangeHeader::HttpDate(Timestamp(4)),
            &strong,
            Timestamp(4),
            false
        ),
        IfRangeOutcome::FullObject200
    );
}

#[test]
fn capability_copy_requires_destination_and_source() {
    use soko_s3_core::{auth::*, types::*};
    let key = KeyEntry {
        access_key_id: "id".into(),
        secret_access_key: "test".into(),
        caps: Capabilities {
            can_read: true,
            can_write: true,
            ..Capabilities::default()
        },
        scope: BucketScope::AllowList(vec!["destination".into()]),
    };
    assert_eq!(
        authorize_copy(false, true, Some(&key), "source", "destination"),
        AuthDecision::Deny403
    );
    assert_eq!(
        authorize_copy(true, true, Some(&key), "source", "destination"),
        AuthDecision::Allow
    );
    assert_eq!(
        authorize_copy(true, false, Some(&key), "source", "destination"),
        AuthDecision::Deny403
    );
}

#[test]
fn coalescing_preserves_caller_order() {
    use soko_s3_core::range_plan::*;
    let plan = plan_coalesced_ranges(
        &[(5, 3), (0, 2), (5, 3), (2, 0)],
        10,
        CoalesceConfig {
            gap_bytes: 3,
            max_merged_span_bytes: 8,
            max_overfetch_bytes: 3,
        },
    )
    .unwrap();
    assert_eq!(plan.spans, vec![Chunk { first: 0, last: 7 }]);
    assert_eq!(plan.mappings[0].offset_in_span, 5);
    assert_eq!(plan.mappings[1].offset_in_span, 0);
    assert_eq!(plan.mappings[2].offset_in_span, 5);
    assert_eq!(plan.mappings[3].span_index, None);
}

#[test]
fn routing_path_virtual_host_and_traversal() {
    use soko_s3_core::{
        auth::{ResolvedRoute, resolve_route},
        types::HttpRequestHead,
    };
    let mut head = HttpRequestHead {
        method: http::Method::GET,
        uri: "/example-bucket/path%20key".into(),
        headers: vec![],
    };
    assert!(
        matches!(resolve_route(&head, &[]), Ok(ResolvedRoute::GetObject { key, .. }) if key.as_str() == "path key")
    );
    head.uri = "/path".into();
    head.headers = vec![("host".into(), "example-bucket.storage.test:9000".into())];
    assert!(
        matches!(resolve_route(&head, &["storage.test".into()]), Ok(ResolvedRoute::GetObject { bucket, .. }) if bucket.as_str() == "example-bucket")
    );
    head.uri = "/../path".into();
    assert!(resolve_route(&head, &["storage.test".into()]).is_err());
    head.uri = "/path?partNumber=1&uploadId=upload".into();
    head.method = http::Method::PUT;
    assert!(matches!(
        resolve_route(&head, &["storage.test".into()]),
        Ok(ResolvedRoute::UploadPart { part_number: 1, .. })
    ));
}

#[test]
fn credentials_redact_and_facade_builds_signed_request() {
    use soko_s3_core::{GetObjectInput, S3Protocol, types::*};
    let creds = Credentials {
        access_key_id: "id".into(),
        secret_access_key: "private-test-value".into(),
        session_token: Some("private-token-value".into()),
    };
    let debug = format!("{creds:?}");
    assert!(!debug.contains("private-test-value"));
    assert!(!debug.contains("private-token-value"));
    let protocol = S3Protocol::new(
        EndpointConfig {
            endpoint_url: "http://localhost:9000".into(),
            region: "us-east-1".into(),
            addressing: AddressingMode::PathStyle,
        },
        Some(creds),
    );
    let req = GetObjectInput {
        bucket: BucketName::new("bucket").unwrap(),
        key: ObjectKey::new("a b/file").unwrap(),
        range: Some((1, 3)),
        if_match: None,
        if_none_match: None,
    };
    let head = protocol
        .build_get_head(&req, Timestamp(1_445_412_480))
        .unwrap();
    assert_eq!(head.uri, "http://localhost:9000/bucket/a%20b/file");
    assert!(head.headers.iter().any(|(name, _)| name == "authorization"));
}

proptest! {
    #[test]
    fn chunks_tile_exactly(start in 0u64..10000, length in 1u64..1000, chunk_size in 1u64..100) {
        use soko_s3_core::range_plan::plan_range_chunks;
        let stop = start + length - 1; let chunks = plan_range_chunks(start,stop,chunk_size);
        prop_assert_eq!(chunks.first().map(|c| c.first),Some(start));
        prop_assert_eq!(chunks.last().map(|c| c.last),Some(stop));
        for chunk in &chunks { prop_assert!(chunk.first <= chunk.last); prop_assert!(chunk.length().is_some_and(|n| n <= chunk_size)); }
        for pair in chunks.windows(2) { prop_assert_eq!(pair[0].last + 1,pair[1].first); }
    }
    #[test]
    fn coalesced_mappings_recover_requests(requests in prop::collection::vec((0u64..100,0u64..20),0..30)) {
        use soko_s3_core::range_plan::*;
        let plan = plan_coalesced_ranges(&requests,120,CoalesceConfig { gap_bytes: 5,max_merged_span_bytes: 120,max_overfetch_bytes: 100 }).unwrap();
        for ((offset,len),mapping) in requests.iter().zip(&plan.mappings) {
            if *len == 0 { prop_assert_eq!(mapping.span_index,None); } else {
                let span = plan.spans[mapping.span_index.unwrap()];
                prop_assert_eq!(span.first + mapping.offset_in_span as u64,*offset);
                prop_assert_eq!(mapping.len as u64,*len);
                prop_assert!(*offset + *len - 1 <= span.last);
            }
        }
    }
}

#[test]
fn conditional_precedence_and_strict_chunk_validation() {
    use soko_s3_core::{conditional::*, range_plan::*, types::*};
    let tag = ETag {
        weak: false,
        opaque_tag: "v".into(),
    };
    let wrong = ETag {
        weak: false,
        opaque_tag: "other".into(),
    };
    let none = ETagListCondition::Tags(vec![wrong]);
    assert_eq!(
        eval_conditional(
            ConditionalMethod::Get,
            Some(&tag),
            Some(Timestamp(1)),
            None,
            None,
            Some(&none),
            Some(Timestamp(2))
        ),
        ConditionalOutcome::Proceed
    );
    assert_eq!(
        eval_conditional(
            ConditionalMethod::Put,
            Some(&tag),
            None,
            None,
            None,
            Some(&ETagListCondition::Wildcard),
            None
        ),
        ConditionalOutcome::PreconditionFailed412
    );
    assert_eq!(
        eval_conditional(
            ConditionalMethod::Put,
            None,
            None,
            Some(&ETagListCondition::Wildcard),
            None,
            None,
            None
        ),
        ConditionalOutcome::PreconditionFailed412
    );
    let expected = ChunkExpectation {
        first: 1,
        last: 3,
        total_size: 10,
        etag: tag,
    };
    let mut head = HttpResponseHead {
        status: 206,
        headers: vec![
            ("content-range".into(), "bytes 1-3/10".into()),
            ("etag".into(), "\"v\"".into()),
        ],
    };
    assert!(validate_range_chunk(&head, &expected, 3).is_ok());
    assert!(validate_range_chunk(&head, &expected, 2).is_err());
    head.status = 200;
    assert!(validate_range_chunk(&head, &expected, 3).is_err());
    head.status = 206;
    head.headers[0].1 = "bytes 1-3/11".into();
    assert!(validate_range_chunk(&head, &expected, 3).is_err());
    head.headers[0].1 = "bytes 1-3/10".into();
    head.headers[1].1 = "W/\"v\"".into();
    assert!(validate_range_chunk(&head, &expected, 3).is_err());
}

#[test]
fn capability_matrix_and_public_read_boundaries() {
    use soko_s3_core::{auth::*, types::*};
    let read_only = Capabilities {
        can_read: true,
        ..Capabilities::default()
    };
    let entry = KeyEntry {
        access_key_id: "id".into(),
        secret_access_key: "test".into(),
        caps: read_only,
        scope: BucketScope::AllowList(vec!["allowed".into()]),
    };
    let reads = [S3Op::GetObject, S3Op::HeadObject, S3Op::HeadBucket];
    let other = [
        S3Op::PutObject,
        S3Op::CopyObject,
        S3Op::MultipartUpload,
        S3Op::DeleteObject,
        S3Op::ListObjects,
        S3Op::ListBuckets,
        S3Op::CreateBucket,
        S3Op::DeleteBucket,
    ];
    for op in reads {
        assert!(check_client_guardrail(read_only, op));
        assert_eq!(
            authorize_server(false, false, Some(&entry), "allowed", op),
            AuthDecision::Deny403
        );
        assert_eq!(
            authorize_server(false, true, Some(&entry), "other", op),
            AuthDecision::Deny403
        );
        assert_eq!(
            authorize_server(false, true, Some(&entry), "allowed", op),
            AuthDecision::Allow
        );
        assert_eq!(
            authorize_server(true, false, None, "other", op),
            AuthDecision::Allow
        );
    }
    for op in other {
        assert!(!check_client_guardrail(read_only, op));
        assert_eq!(
            authorize_server(true, false, Some(&entry), "allowed", op),
            AuthDecision::Deny403
        );
        assert_eq!(
            authorize_server(false, true, Some(&entry), "allowed", op),
            AuthDecision::Deny403
        );
    }
}

#[test]
fn invalid_chunk_bounds_and_duplicate_validators_are_rejected() {
    use soko_s3_core::{range_plan::*, types::*};
    let tag = ETag::parse("\"v\"").unwrap();
    let expected = ChunkExpectation {
        first: 5,
        last: 9,
        total_size: 5,
        etag: tag.clone(),
    };
    let mut head = HttpResponseHead {
        status: 206,
        headers: vec![
            ("content-range".into(), "bytes 5-9/5".into()),
            ("etag".into(), "\"v\"".into()),
        ],
    };
    assert!(validate_range_chunk(&head, &expected, 5).is_err());
    let expected = ChunkExpectation {
        first: 5,
        last: 9,
        total_size: 10,
        etag: tag,
    };
    head.headers[0].1 = "bytes 5-9/10".into();
    head.headers.push(("ETag".into(), "\"other\"".into()));
    assert!(validate_range_chunk(&head, &expected, 5).is_err());
}

#[test]
fn xml_character_contract_for_keys_and_routes() {
    use soko_s3_core::{auth::resolve_route, types::*};

    assert!(ObjectKey::new("valid\t\n\r雪").is_ok());
    let illegal = [
        ('\0', "%00"),
        ('\u{1}', "%01"),
        ('\u{8}', "%08"),
        ('\u{b}', "%0B"),
        ('\u{c}', "%0C"),
        ('\u{1f}', "%1F"),
        ('\u{fffe}', "%EF%BF%BE"),
        ('\u{ffff}', "%EF%BF%BF"),
    ];
    let mut head = HttpRequestHead {
        method: http::Method::GET,
        uri: "/bucket/key%09%0A%0D%E9%9B%AA".into(),
        headers: vec![],
    };
    assert!(resolve_route(&head, &[]).is_ok());
    for (character, encoded) in illegal {
        assert!(ObjectKey::new(format!("key{character}")).is_err());
        head.uri = format!("/bucket/key{encoded}");
        let error = resolve_route(&head, &[]).unwrap_err();
        assert_eq!((error.status, error.code.as_str()), (400, "InvalidRequest"));
        for name in ["prefix", "delimiter", "continuation-token", "start-after"] {
            head.uri = format!("/bucket?list-type=2&{name}=value{encoded}");
            let error = resolve_route(&head, &[]).unwrap_err();
            assert_eq!((error.status, error.code.as_str()), (400, "InvalidRequest"));
        }
    }
}

#[test]
fn inclusive_range_lengths_are_checked_at_u64_boundaries() {
    use soko_s3_core::{range::ResolvedRange, range_plan::*, types::*};

    for (first, last, expected) in [
        (10, 5, None),
        (0, u64::MAX, None),
        (1, u64::MAX, Some(u64::MAX)),
        (0, u64::MAX - 1, Some(u64::MAX)),
    ] {
        assert_eq!(ResolvedRange { first, last }.length(), expected);
        assert_eq!(Chunk { first, last }.length(), expected);
    }
    assert_eq!(
        plan_range_chunks(0, u64::MAX, u64::MAX),
        vec![
            Chunk {
                first: 0,
                last: u64::MAX - 1
            },
            Chunk {
                first: u64::MAX,
                last: u64::MAX
            },
        ]
    );
    let head = HttpResponseHead {
        status: 206,
        headers: vec![],
    };
    for (first, last) in [(10, 5), (0, u64::MAX)] {
        let expected = ChunkExpectation {
            first,
            last,
            total_size: u64::MAX,
            etag: ETag::parse("\"v\"").unwrap(),
        };
        assert!(validate_range_chunk(&head, &expected, 0).is_err());
    }
}

proptest! {
    #[test]
    fn range_resolution_clamps_and_rejects_unsatisfiable(size in 1u64..u64::MAX, first: u64, last: u64) {
        let closed = resolve_range(RangeSpec::Closed { first, last }, size);
        if first < size && first <= last {
            let range = closed.unwrap();
            prop_assert_eq!((range.first, range.last), (first, last.min(size - 1)));
        } else {
            prop_assert!(closed.is_none());
        }
        prop_assert!(resolve_range(RangeSpec::FromStart { first: size }, size).is_none(), "start outside object");
        prop_assert!(resolve_range(RangeSpec::Closed { first, last }, 0).is_none(), "empty object");
        prop_assert!(resolve_range(RangeSpec::Suffix { count: 0 }, size).is_none(), "zero suffix");
    }
}

#[test]
fn conditional_methods_wildcards_and_if_range_boundaries() {
    use soko_s3_core::{conditional::*, types::*};
    let tag = ETag::parse("\"value\"").unwrap();
    let weak = ETag::parse("W/\"value\"").unwrap();
    let weak_list = ETagListCondition::Tags(vec![weak]);
    for (method, outcome) in [
        (ConditionalMethod::Get, ConditionalOutcome::NotModified304),
        (ConditionalMethod::Head, ConditionalOutcome::NotModified304),
        (
            ConditionalMethod::Put,
            ConditionalOutcome::PreconditionFailed412,
        ),
        (
            ConditionalMethod::Delete,
            ConditionalOutcome::PreconditionFailed412,
        ),
    ] {
        assert_eq!(
            eval_conditional(method, Some(&tag), None, None, None, Some(&weak_list), None),
            outcome
        );
        assert_eq!(
            eval_conditional(
                method,
                None,
                None,
                None,
                None,
                Some(&ETagListCondition::Wildcard),
                None
            ),
            ConditionalOutcome::Proceed
        );
        assert_eq!(
            eval_conditional(
                method,
                Some(&tag),
                None,
                Some(&ETagListCondition::Wildcard),
                None,
                None,
                None
            ),
            ConditionalOutcome::Proceed
        );
    }
    assert_eq!(
        eval_if_range(&IfRangeHeader::ETag(tag.clone()), &tag, Timestamp(5), false),
        IfRangeOutcome::ApplyRange
    );
    assert_eq!(
        eval_if_range(
            &IfRangeHeader::HttpDate(Timestamp(5)),
            &tag,
            Timestamp(5),
            true
        ),
        IfRangeOutcome::ApplyRange
    );
    assert_eq!(
        eval_if_range(
            &IfRangeHeader::HttpDate(Timestamp(4)),
            &tag,
            Timestamp(5),
            true
        ),
        IfRangeOutcome::FullObject200
    );
}
