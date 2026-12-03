use soko_s3_core::xml::*;

#[test]
fn all_xml_parsers_reject_forbidden_xml_10_constructs() {
    type ParserCase = (&'static str, fn(&str) -> bool);
    let cases: &[ParserCase] = &[
        ("<Error><Code>Bad</Code></Error>", |s| {
            parse_error_xml(400, s).is_ok()
        }),
        (
            "<ListAllMyBucketsResult><Buckets/></ListAllMyBucketsResult>",
            |s| parse_list_buckets_xml(s).is_ok(),
        ),
        (
            "<ListBucketResult><Name>b</Name><Prefix></Prefix><MaxKeys>1</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>",
            |s| parse_list_objects_v2_xml(s).is_ok(),
        ),
        ("<Delete><Object><Key>k</Key></Object></Delete>", |s| {
            parse_delete_objects_request_xml(s).is_ok()
        }),
        (
            "<DeleteResult><Deleted><Key>k</Key></Deleted></DeleteResult>",
            |s| parse_delete_objects_result_xml(s).is_ok(),
        ),
        (
            "<CopyObjectResult><LastModified>d</LastModified><ETag>e</ETag></CopyObjectResult>",
            |s| parse_copy_object_result_xml(s).is_ok(),
        ),
        (
            "<InitiateMultipartUploadResult><Bucket>b</Bucket><Key>k</Key><UploadId>i</UploadId></InitiateMultipartUploadResult>",
            |s| parse_create_multipart_xml(s).is_ok(),
        ),
        (
            "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>e</ETag></Part></CompleteMultipartUpload>",
            |s| parse_complete_multipart_request_xml(s).is_ok(),
        ),
        (
            "<CompleteMultipartUploadResult><Location>l</Location><Bucket>b</Bucket><Key>k</Key><ETag>e</ETag></CompleteMultipartUploadResult>",
            |s| parse_complete_multipart_result_xml(200, s).is_ok(),
        ),
    ];
    for (valid, accepts) in cases {
        assert!(accepts(valid), "invalid test control: {valid}");
        let split = valid.find('>').unwrap() + 1;
        for illegal in [
            "\0", "\u{1}", "\u{b}", "\u{ffff}", "&#x00;", "&#x01;", "&#x0B;", "&#xFFFF;",
        ] {
            let input = format!("{}{illegal}{}", &valid[..split], &valid[split..]);
            assert!(!accepts(&input), "accepted {illegal:?}: {valid}");
        }
        for prefix in ["<!DOCTYPE root>", "<?xml version=\"1.1\"?>"] {
            assert!(
                !accepts(&format!("{prefix}{valid}")),
                "accepted {prefix}: {valid}"
            );
        }
    }
}

#[test]
fn deeply_nested_xml_is_rejected_at_the_depth_limit() {
    let deeply_nested = format!("{}{}", "<a>".repeat(10_000), "</a>".repeat(10_000));
    assert!(parse_delete_objects_request_xml(&deeply_nested).is_err());
    assert!(parse_error_xml(400, &deeply_nested).is_err());
    assert!(
        parse_delete_objects_request_xml("<Delete><Object><Key>key</Key></Object></Delete>")
            .is_ok()
    );

    let at_limit = format!(
        "<Delete><Object><Key>k</Key></Object>{}{}</Delete>",
        "<a>".repeat(63),
        "</a>".repeat(63)
    );
    assert!(parse_delete_objects_request_xml(&at_limit).is_ok());
    let over_limit = format!(
        "<Delete><Object><Key>k</Key></Object>{}{}</Delete>",
        "<a>".repeat(64),
        "</a>".repeat(64)
    );
    assert!(
        parse_delete_objects_request_xml(&over_limit)
            .unwrap_err()
            .to_string()
            .contains("invalid S3 XML")
    );
    let empty_over_limit = format!(
        "<Delete><Object><Key>k</Key></Object>{}<b/>{}</Delete>",
        "<a>".repeat(63),
        "</a>".repeat(63)
    );
    assert!(
        parse_delete_objects_request_xml(&empty_over_limit)
            .unwrap_err()
            .to_string()
            .contains("invalid S3 XML")
    );
}
