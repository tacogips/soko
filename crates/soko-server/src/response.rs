//! S3 error response framing.

use bytes::Bytes;
use http::{HeaderValue, Method, Response, StatusCode, header};
use http_body_util::{BodyExt, Empty, Full, combinators::BoxBody};
use hyper::body::Body;
use soko_s3_core::{types::S3Error, xml::encode_error_xml};

/// Response body used by the HTTP server.
pub type ResponseBody = BoxBody<Bytes, std::io::Error>;

/// Builds an S3 error response, ensuring HEAD never sends a body.
#[must_use]
pub fn error_response(method: &Method, err: &S3Error, req_id: &str) -> Response<ResponseBody> {
    let mut error = err.clone();
    error.request_id = Some(req_id.to_owned());
    let body = if *method == Method::HEAD {
        Empty::<Bytes>::new()
            .map_err(|never| match never {})
            .boxed()
    } else {
        Full::new(Bytes::from(encode_error_xml(&error)))
            .map_err(|never| match never {})
            .boxed()
    };
    let length = body.size_hint().exact().unwrap_or(0);
    let mut response = Response::new(body);
    *response.status_mut() =
        StatusCode::from_u16(err.status).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
    let headers = response.headers_mut();
    headers.insert(
        "x-amz-request-id",
        HeaderValue::from_str(req_id).unwrap_or_else(|_| HeaderValue::from_static("invalid")),
    );
    if *method != Method::HEAD {
        headers.insert(
            header::CONTENT_TYPE,
            HeaderValue::from_static("application/xml"),
        );
        if let Ok(value) = HeaderValue::from_str(&length.to_string()) {
            headers.insert(header::CONTENT_LENGTH, value);
        }
    }
    response
}

#[cfg(test)]
mod tests {
    use super::*;

    fn missing() -> S3Error {
        S3Error {
            status: 404,
            code: "NoSuchKey".into(),
            message: "Missing".into(),
            resource: None,
            request_id: None,
        }
    }

    #[tokio::test]
    async fn head_error_has_no_body() {
        let response = error_response(&Method::HEAD, &missing(), "request-1");
        assert_eq!(response.status(), StatusCode::NOT_FOUND);
        assert_eq!(response.headers()["x-amz-request-id"], "request-1");
        let body = response
            .into_body()
            .collect()
            .await
            .expect("collect body")
            .to_bytes();
        assert!(body.is_empty());
    }

    #[tokio::test]
    async fn get_error_has_xml_and_matching_length() {
        let response = error_response(&Method::GET, &missing(), "request-2");
        assert_eq!(response.status(), StatusCode::NOT_FOUND);
        assert_eq!(response.headers()[header::CONTENT_TYPE], "application/xml");
        let length: usize = response.headers()[header::CONTENT_LENGTH]
            .to_str()
            .expect("header text")
            .parse()
            .expect("integer length");
        let body = response
            .into_body()
            .collect()
            .await
            .expect("collect body")
            .to_bytes();
        assert_eq!(length, body.len());
        assert!(
            std::str::from_utf8(&body)
                .expect("UTF-8")
                .contains("<Code>NoSuchKey</Code>")
        );
    }
}
