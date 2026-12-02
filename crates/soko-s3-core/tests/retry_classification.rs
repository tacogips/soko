use soko_s3_core::types::{RetryClass, classify_retry};

#[test]
fn transient_s3_errors_and_http_statuses_are_retryable() {
    for status in [408, 429, 500, 503, 599] {
        assert_eq!(classify_retry(status, None), RetryClass::Retryable);
    }
    for code in [
        "InternalError",
        "SlowDown",
        "ServiceUnavailable",
        "RequestTimeout",
        "Throttling",
        "ThrottlingException",
    ] {
        assert_eq!(classify_retry(200, Some(code)), RetryClass::Retryable);
    }
    assert_eq!(
        classify_retry(400, Some("RequestTimeout")),
        RetryClass::Retryable
    );
}

#[test]
fn precondition_change_takes_precedence_and_other_errors_do_not_retry() {
    assert_eq!(
        classify_retry(412, Some("InternalError")),
        RetryClass::PreconditionChanged
    );
    for (status, code) in [
        (200, "InvalidPart"),
        (400, "InvalidRequest"),
        (403, "AccessDenied"),
        (404, "NoSuchKey"),
    ] {
        assert_eq!(classify_retry(status, Some(code)), RetryClass::NonRetryable);
    }
    assert_eq!(classify_retry(200, None), RetryClass::NonRetryable);
}
