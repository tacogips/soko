use soko_s3_core::{
    types::{HttpResponseHead, Timestamp},
    xml::{encode_error_xml, parse_head_error},
};

#[test]
fn xml_declaration_must_be_first_and_unique() {
    use soko_s3_core::xml::parse_error_xml;
    let body = "<Error><Code>Denied</Code></Error>";
    for prefix in [
        "<?xml version=\"1.0\"?><?xml version=\"1.0\"?>",
        " \n<?xml version=\"1.0\"?>",
        "<!--comment--><?xml version=\"1.0\"?>",
    ] {
        assert!(parse_error_xml(400, &format!("{prefix}{body}")).is_err());
    }
    assert!(parse_error_xml(400, &format!("<?xml version=\"1.0\"?>{body}")).is_ok());
}

#[test]
fn timestamps_round_trip() {
    let timestamp = Timestamp(1_445_412_480);
    assert_eq!(timestamp.format_iso8601().unwrap(), "20151021T072800Z");
    assert_eq!(
        Timestamp::parse_iso8601("20151021T072800Z").unwrap(),
        timestamp
    );
    assert_eq!(
        timestamp.format_http_date().unwrap(),
        "Wed, 21 Oct 2015 07:28:00 GMT"
    );
    assert_eq!(
        Timestamp::parse_http_date("Wed, 21 Oct 2015 07:28:00 GMT").unwrap(),
        timestamp
    );
}

#[test]
fn head_errors_have_no_body_dependency() {
    for (status, expected) in [
        (304, "NotModified"),
        (403, "AccessDenied"),
        (404, "NoSuchKey"),
        (412, "PreconditionFailed"),
    ] {
        let head = HttpResponseHead {
            status,
            headers: vec![("X-Amz-Request-Id".into(), "<id>".into())],
        };
        let error = parse_head_error(&head, Some("bucket"), Some("key"));
        assert_eq!(error.code, expected);
        assert_eq!(error.request_id.as_deref(), Some("<id>"));
        assert!(encode_error_xml(&error).contains("&lt;id&gt;"));
    }
}

#[test]
fn fixed_clock_signatures_enforce_presign_expiration() {
    use soko_s3_core::{sigv4::*, types::*};
    let now = Timestamp(1_445_412_480);
    let credentials = Credentials {
        access_key_id: "example".into(),
        secret_access_key: "test-secret".into(),
        session_token: None,
    };
    let entry = KeyEntry {
        access_key_id: credentials.access_key_id.clone(),
        secret_access_key: credentials.secret_access_key.clone(),
        caps: Capabilities::default(),
        scope: BucketScope::All,
    };
    let endpoint = EndpointConfig {
        endpoint_url: "https://example.test".into(),
        region: "us-east-1".into(),
        addressing: AddressingMode::PathStyle,
    };
    let bucket = BucketName::new("example-bucket").unwrap();
    let key = ObjectKey::new("some/key").unwrap();
    let url = presign_url(
        &endpoint,
        &credentials,
        http::Method::GET,
        &bucket,
        &key,
        3600,
        now,
    )
    .unwrap();
    let head = HttpRequestHead {
        method: http::Method::GET,
        uri: url,
        headers: vec![("host".into(), "example.test".into())],
    };
    for offset in [-900, 3600] {
        assert!(
            verify_request(
                &head,
                "us-east-1",
                Timestamp(now.0 + offset),
                false,
                false,
                false,
                |_| Some(&entry)
            )
            .is_ok()
        );
    }
    assert!(
        verify_request(
            &head,
            "us-east-1",
            Timestamp(now.0 + 1800),
            false,
            false,
            false,
            |_| Some(&entry)
        )
        .is_ok()
    );
    assert_eq!(
        verify_request(
            &head,
            "us-east-1",
            Timestamp(now.0 + 3601),
            false,
            false,
            false,
            |_| Some(&entry)
        )
        .unwrap_err()
        .code,
        "AccessDenied"
    );
    assert_eq!(
        verify_request(
            &head,
            "us-east-1",
            Timestamp(now.0 - 901),
            false,
            false,
            false,
            |_| Some(&entry)
        )
        .unwrap_err()
        .code,
        "RequestTimeTooSkewed"
    );
    for expiry in [0, 604_801] {
        assert!(
            presign_url(
                &endpoint,
                &credentials,
                http::Method::GET,
                &bucket,
                &key,
                expiry,
                now
            )
            .is_err()
        );
    }
    let mut signed = HttpRequestHead {
        method: http::Method::GET,
        uri: "https://example.test/example-bucket/key".into(),
        headers: vec![],
    };
    sign_request(
        &mut signed,
        &credentials,
        "us-east-1",
        &PayloadHashMode::UnsignedPayload,
        now,
    )
    .unwrap();
    assert!(
        verify_request(
            &signed,
            "us-east-1",
            Timestamp(now.0 - 900),
            false,
            false,
            false,
            |_| Some(&entry)
        )
        .is_ok()
    );
    assert_eq!(
        verify_request(
            &signed,
            "us-east-1",
            Timestamp(now.0 - 901),
            false,
            false,
            false,
            |_| Some(&entry)
        )
        .unwrap_err()
        .code,
        "RequestTimeTooSkewed"
    );
    assert!(
        verify_request(
            &signed,
            "us-east-1",
            Timestamp(now.0 + 900),
            false,
            false,
            false,
            |_| Some(&entry)
        )
        .is_ok()
    );
    assert_eq!(
        verify_request(
            &signed,
            "us-east-1",
            Timestamp(now.0 + 901),
            false,
            false,
            false,
            |_| Some(&entry)
        )
        .unwrap_err()
        .code,
        "RequestTimeTooSkewed"
    );
}

#[test]
fn xml_error_round_trip() {
    use soko_s3_core::{
        types::S3Error,
        xml::{encode_error_xml, parse_error_xml},
    };
    let error = S3Error {
        status: 403,
        code: "AccessDenied".into(),
        message: "no <access> & more".into(),
        resource: Some("/a&b".into()),
        request_id: Some("id".into()),
    };
    assert_eq!(
        parse_error_xml(403, &encode_error_xml(&error)).unwrap(),
        error
    );
}

#[test]
fn streaming_verifies_fragmented_chunks_and_rejects_tampering() {
    use hmac::{Hmac, Mac};
    use sha2::{Digest, Sha256};
    use soko_s3_core::sigv4::StreamingSigV4Verifier;
    fn mac(key: &[u8], text: &str) -> Vec<u8> {
        let mut mac = Hmac::<Sha256>::new_from_slice(key).unwrap();
        mac.update(text.as_bytes());
        mac.finalize().into_bytes().to_vec()
    }
    fn hash(data: &[u8]) -> String {
        hex::encode(Sha256::digest(data))
    }
    let signing = mac(
        &mac(&mac(&mac(b"AWS4secret", "20151021"), "us-east-1"), "s3"),
        "aws4_request",
    );
    let seed = "0".repeat(64);
    let make = |prev: &str, data: &[u8]| {
        let input = format!(
            "AWS4-HMAC-SHA256-PAYLOAD\n20151021T072800Z\n20151021/us-east-1/s3/aws4_request\n{prev}\n{}\n{}",
            hash(b""),
            hash(data)
        );
        hex::encode(mac(&signing, &input))
    };
    let sig1 = make(&seed, b"abc");
    let sig2 = make(&sig1, b"def");
    let final_sig = make(&sig2, b"");
    let wire = format!(
        "3;chunk-signature={sig1}\r\nabc\r\n3;chunk-signature={sig2}\r\ndef\r\n0;chunk-signature={final_sig}\r\n\r\n"
    );
    let mut verifier =
        StreamingSigV4Verifier::new("secret", "20151021T072800Z", "us-east-1", &seed, 6);
    let mut decoded = Vec::new();
    for fragment in wire.as_bytes().chunks(7) {
        decoded.extend(verifier.feed(fragment).unwrap());
    }
    assert_eq!(decoded, b"abcdef");
    assert!(verifier.finish().is_ok());
    let tampered = wire.replacen("abc", "abd", 1);
    let mut verifier =
        StreamingSigV4Verifier::new("secret", "20151021T072800Z", "us-east-1", &seed, 6);
    assert!(verifier.feed(tampered.as_bytes()).is_err());
}

#[test]
fn aws_published_presign_vector() {
    use soko_s3_core::{sigv4::presign_url, types::*};
    // https://docs.aws.amazon.com/AmazonS3/latest/developerguide/sigv4-query-string-auth.html
    let credentials = Credentials {
        access_key_id: "AKIAIOSFODNN7EXAMPLE".into(),
        secret_access_key: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY".into(),
        session_token: None,
    };
    let endpoint = EndpointConfig {
        endpoint_url: "https://s3.amazonaws.com".into(),
        region: "us-east-1".into(),
        addressing: AddressingMode::VirtualHost,
    };
    let url = presign_url(
        &endpoint,
        &credentials,
        http::Method::GET,
        &BucketName::new("examplebucket").unwrap(),
        &ObjectKey::new("test.txt").unwrap(),
        86400,
        Timestamp::parse_iso8601("20130524T000000Z").unwrap(),
    )
    .unwrap();
    assert!(url.ends_with(
        "X-Amz-Signature=aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404"
    ));
}

#[test]
fn complete_multipart_detects_embedded_error() {
    use soko_s3_core::xml::*;
    let result = CompleteMultipartResult {
        location: "https://s3/a&b".into(),
        bucket: "bucket".into(),
        key: "a&b".into(),
        etag: "\"tag\"".into(),
    };
    assert_eq!(
        parse_complete_multipart_result_xml(
            200,
            &encode_complete_multipart_result_xml(&result).unwrap()
        )
        .unwrap(),
        result
    );
    let error = parse_complete_multipart_result_xml(
        200,
        "<Error><Code>InternalError</Code><Message>retry</Message></Error>",
    )
    .unwrap_err();
    assert_eq!(error.code, "InternalError");
}

#[test]
fn s3_xml_shapes_round_trip() {
    use soko_s3_core::xml::*;
    let buckets = vec![BucketItem {
        name: "a&b\t\n\r<>'\"猫".into(),
        creation_date: "2013-05-24T00:00:00Z".into(),
    }];
    assert_eq!(
        parse_list_buckets_xml(&encode_list_buckets_xml(&buckets).unwrap()).unwrap(),
        buckets
    );
    let list = ListObjectsV2Result {
        name: "bucket".into(),
        prefix: "".into(),
        start_after: None,
        continuation_token: None,
        max_keys: 2,
        is_truncated: true,
        next_continuation_token: Some("x&y".into()),
        contents: vec![ObjectItem {
            key: "x<y".into(),
            last_modified: "today".into(),
            etag: "\"hash\"".into(),
            size: 5,
        }],
        common_prefixes: vec!["dir/".into()],
    };
    assert_eq!(
        parse_list_objects_v2_xml(&encode_list_objects_v2_xml(&list).unwrap()).unwrap(),
        list
    );
    let request = DeleteObjectsRequest {
        keys: vec!["a&b".into(), "two".into()],
        quiet: true,
    };
    assert_eq!(
        parse_delete_objects_request_xml(&encode_delete_objects_request_xml(&request).unwrap())
            .unwrap(),
        request
    );
    let result = DeleteObjectsResult {
        deleted: vec!["a".into()],
        errors: vec![DeleteError {
            key: "b".into(),
            code: "Denied".into(),
            message: "no & yes".into(),
        }],
    };
    assert_eq!(
        parse_delete_objects_result_xml(&encode_delete_objects_result_xml(&result).unwrap())
            .unwrap(),
        result
    );
    let copy = CopyObjectResult {
        last_modified: "date".into(),
        etag: "\"a\"".into(),
    };
    assert_eq!(
        parse_copy_object_result_xml(&encode_copy_object_result_xml(&copy).unwrap()).unwrap(),
        copy
    );
    let create = CreateMultipartResult {
        bucket: "bucket".into(),
        key: "a&b".into(),
        upload_id: "id".into(),
    };
    assert_eq!(
        parse_create_multipart_xml(&encode_create_multipart_xml(&create).unwrap()).unwrap(),
        create
    );
    let parts = vec![CompletedPart {
        part_number: 1,
        etag: "\"abc\"".into(),
    }];
    assert_eq!(
        parse_complete_multipart_request_xml(
            &encode_complete_multipart_request_xml(&parts).unwrap()
        )
        .unwrap(),
        parts
    );
}

#[test]
fn xml_encoders_reject_illegal_characters_and_error_encoder_sanitizes() {
    use soko_s3_core::{
        types::{CoreError, S3Error},
        xml::*,
    };
    let bad = "bad\u{1}".to_string();
    let encodings = [
        encode_list_buckets_xml(&[BucketItem {
            name: bad.clone(),
            creation_date: "date".into(),
        }]),
        encode_list_objects_v2_xml(&ListObjectsV2Result {
            name: bad.clone(),
            prefix: String::new(),
            start_after: None,
            continuation_token: None,
            max_keys: 1,
            is_truncated: false,
            next_continuation_token: None,
            contents: vec![],
            common_prefixes: vec![],
        }),
        encode_delete_objects_request_xml(&DeleteObjectsRequest {
            keys: vec![bad.clone()],
            quiet: false,
        }),
        encode_delete_objects_result_xml(&DeleteObjectsResult {
            deleted: vec![bad.clone()],
            errors: vec![],
        }),
        encode_copy_object_result_xml(&CopyObjectResult {
            last_modified: bad.clone(),
            etag: "tag".into(),
        }),
        encode_create_multipart_xml(&CreateMultipartResult {
            bucket: "bucket".into(),
            key: bad.clone(),
            upload_id: "id".into(),
        }),
        encode_complete_multipart_request_xml(&[CompletedPart {
            part_number: 1,
            etag: bad.clone(),
        }]),
        encode_complete_multipart_result_xml(&CompleteMultipartResult {
            location: "loc".into(),
            bucket: "bucket".into(),
            key: bad.clone(),
            etag: "tag".into(),
        }),
    ];
    for encoding in encodings {
        assert!(matches!(encoding, Err(CoreError::InvalidValue(_))));
    }
    let error = S3Error {
        status: 400,
        code: bad.clone(),
        message: bad.clone(),
        resource: Some(bad.clone()),
        request_id: Some(bad),
    };
    let xml = encode_error_xml(&error);
    assert!(!xml.contains('\u{1}'));
    assert_eq!(xml.matches('\u{FFFD}').count(), 4);
    let parsed = parse_error_xml(400, &xml).unwrap();
    assert_eq!(parsed.message, "bad\u{FFFD}");
}

#[test]
fn xml_parsers_reject_illegal_xml_10() {
    use soko_s3_core::xml::*;
    for invalid in [
        "\u{0}", "\u{1}", "\u{b}", "\u{ffff}", "&#x00;", "&#x01;", "&#x0B;", "&#xFFFF;",
    ] {
        assert!(parse_list_buckets_xml(&format!("<ListAllMyBucketsResult><Buckets><Bucket><Name>{invalid}</Name><CreationDate>x</CreationDate></Bucket></Buckets></ListAllMyBucketsResult>")).is_err());
        assert!(
            parse_error_xml(
                400,
                &format!("<Error><Code>Bad</Code><Message>{invalid}</Message></Error>")
            )
            .is_err()
        );
        assert!(parse_complete_multipart_result_xml(200, &format!("<CompleteMultipartUploadResult><Location>{invalid}</Location><Bucket>b</Bucket><Key>k</Key><ETag>e</ETag></CompleteMultipartUploadResult>")).is_err());
    }
    for prefix in ["<?xml version=\"1.1\"?>", "<!DOCTYPE Error>"] {
        assert!(
            parse_error_xml(
                400,
                &format!("{prefix}<Error><Code>Bad</Code><Message>x</Message></Error>")
            )
            .is_err()
        );
        assert!(
            parse_list_buckets_xml(&format!(
                "{prefix}<ListAllMyBucketsResult><Buckets/></ListAllMyBucketsResult>"
            ))
            .is_err()
        );
        assert!(parse_complete_multipart_result_xml(200, &format!("{prefix}<CompleteMultipartUploadResult><Location>l</Location><Bucket>b</Bucket><Key>k</Key><ETag>e</ETag></CompleteMultipartUploadResult>")).is_err());
    }
}

#[test]
fn encoded_slash_signature_is_bound_to_original_path() {
    use soko_s3_core::{sigv4::*, types::*};
    let creds = Credentials {
        access_key_id: "id".into(),
        secret_access_key: "test-secret".into(),
        session_token: None,
    };
    let entry = KeyEntry {
        access_key_id: creds.access_key_id.clone(),
        secret_access_key: creds.secret_access_key.clone(),
        caps: Capabilities::default(),
        scope: BucketScope::All,
    };
    let now = Timestamp(1_445_412_480);
    let mut head = HttpRequestHead {
        method: http::Method::GET,
        uri: "https://example.test/bucket/a%2Fb".into(),
        headers: vec![],
    };
    sign_request(
        &mut head,
        &creds,
        "us-east-1",
        &PayloadHashMode::UnsignedPayload,
        now,
    )
    .unwrap();
    assert!(
        verify_request(&head, "us-east-1", now, false, false, false, |_| Some(
            &entry
        ))
        .is_ok()
    );
    head.uri = "https://example.test/bucket/a/b".into();
    assert_eq!(
        verify_request(&head, "us-east-1", now, false, false, false, |_| Some(
            &entry
        ))
        .unwrap_err()
        .code,
        "SignatureDoesNotMatch"
    );
}

#[test]
fn aws_published_header_vectors() {
    use soko_s3_core::{sigv4::*, types::*};
    // https://docs.aws.amazon.com/AmazonS3/latest/developerguide/sig-v4-header-based-auth.html
    let creds = Credentials {
        access_key_id: "AKIAIOSFODNN7EXAMPLE".into(),
        secret_access_key: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY".into(),
        session_token: None,
    };
    let now = Timestamp::parse_iso8601("20130524T000000Z").unwrap();
    let empty_hash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
    for (uri, headers, expected) in [
        (
            "https://examplebucket.s3.amazonaws.com/test.txt",
            vec![("range".into(), "bytes=0-9".into())],
            "f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41",
        ),
        (
            "https://examplebucket.s3.amazonaws.com/?prefix=J&max-keys=2",
            vec![],
            "34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7",
        ),
    ] {
        let mut head = HttpRequestHead {
            method: http::Method::GET,
            uri: uri.into(),
            headers,
        };
        sign_request(
            &mut head,
            &creds,
            "us-east-1",
            &PayloadHashMode::ExactSha256(empty_hash.into()),
            now,
        )
        .unwrap();
        assert!(
            head.headers
                .iter()
                .any(|(name, value)| name == "authorization" && value.ends_with(expected))
        );
    }
}

#[test]
fn invalid_expiry_and_token_tampering_fail_verification() {
    use soko_s3_core::{sigv4::*, types::*};
    let creds = Credentials {
        access_key_id: "id".into(),
        secret_access_key: "secret-for-test".into(),
        session_token: Some("token+/value".into()),
    };
    let entry = KeyEntry {
        access_key_id: creds.access_key_id.clone(),
        secret_access_key: creds.secret_access_key.clone(),
        caps: Capabilities::default(),
        scope: BucketScope::All,
    };
    let endpoint = EndpointConfig {
        endpoint_url: "https://example.test".into(),
        region: "test-1".into(),
        addressing: AddressingMode::PathStyle,
    };
    let now = Timestamp(1_445_412_480);
    let url = presign_url(
        &endpoint,
        &creds,
        http::Method::GET,
        &BucketName::new("bucket").unwrap(),
        &ObjectKey::new("utf8/猫 +").unwrap(),
        60,
        now,
    )
    .unwrap();
    let mut head = HttpRequestHead {
        method: http::Method::GET,
        uri: url.clone(),
        headers: vec![("host".into(), "example.test".into())],
    };
    assert!(verify_request(&head, "test-1", now, false, false, false, |_| Some(&entry)).is_ok());
    assert!(
        verify_request(
            &head,
            "test-1",
            Timestamp(now.0 + 60),
            false,
            false,
            false,
            |_| Some(&entry)
        )
        .is_ok()
    );
    assert_eq!(
        verify_request(
            &head,
            "test-1",
            Timestamp(now.0 + 61),
            false,
            false,
            false,
            |_| Some(&entry)
        )
        .unwrap_err()
        .code,
        "AccessDenied"
    );
    for bad in ["0", "604801"] {
        head.uri = url.replace("X-Amz-Expires=60", &format!("X-Amz-Expires={bad}"));
        assert_eq!(
            verify_request(&head, "test-1", now, false, false, false, |_| Some(&entry))
                .unwrap_err()
                .code,
            "AuthorizationQueryParametersError"
        );
    }
    head.uri = url.replace("token%2B%2Fvalue", "different");
    assert_eq!(
        verify_request(&head, "test-1", now, false, false, false, |_| Some(&entry))
            .unwrap_err()
            .code,
        "SignatureDoesNotMatch"
    );
}

#[test]
fn unsigned_body_policy_and_ambiguous_headers() {
    use soko_s3_core::{sigv4::*, types::*};
    let creds = Credentials {
        access_key_id: "id".into(),
        secret_access_key: "secret-for-test".into(),
        session_token: None,
    };
    let entry = KeyEntry {
        access_key_id: creds.access_key_id.clone(),
        secret_access_key: creds.secret_access_key.clone(),
        caps: Capabilities::default(),
        scope: BucketScope::All,
    };
    let now = Timestamp(1_445_412_480);
    let mut head = HttpRequestHead {
        method: http::Method::PUT,
        uri: "https://example.test/bucket/key".into(),
        headers: vec![],
    };
    sign_request(
        &mut head,
        &creds,
        "us-east-1",
        &PayloadHashMode::UnsignedPayload,
        now,
    )
    .unwrap();
    assert!(
        verify_request(&head, "us-east-1", now, false, false, true, |_| Some(
            &entry
        ))
        .is_err()
    );
    assert!(verify_request(&head, "us-east-1", now, false, true, true, |_| Some(&entry)).is_ok());
    assert!(verify_request(&head, "us-east-1", now, true, false, true, |_| Some(&entry)).is_ok());
    head.headers
        .push(("X-Amz-Content-Sha256".into(), "another".into()));
    assert!(verify_request(&head, "us-east-1", now, true, false, true, |_| Some(&entry)).is_err());
}
