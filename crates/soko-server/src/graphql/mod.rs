//! GraphQL API implementation.

mod budget;
mod executor;
mod resolvers;
mod validate;

use soko_s3_core::types::KeyEntry;

#[derive(Clone)]
pub(crate) struct GraphQlPrincipal {
    pub sig_valid: bool,
    pub key: Option<KeyEntry>,
}

#[derive(Debug, Clone, serde::Serialize)]
pub(crate) struct GraphQlErrorItem {
    pub message: String,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub path: Vec<serde_json::Value>,
    pub extensions: serde_json::Value,
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct GraphQlRequest {
    pub query: String,
    pub variables: Option<serde_json::Map<String, serde_json::Value>>,
    pub operation_name: Option<String>,
}

pub(crate) struct RequestError {
    pub status: http::StatusCode,
    pub code: &'static str,
}

/// Authenticate before parsing, enforcing the HTTP body cap and signed digest.
pub(crate) async fn read_graphql_request(
    request: http::Request<hyper::body::Incoming>,
    head: &soko_s3_core::types::HttpRequestHead,
    ctx: &crate::server::ServerContext,
    is_tls: bool,
) -> Result<(GraphQlPrincipal, GraphQlRequest), RequestError> {
    use http_body_util::BodyExt;
    let invalid = || RequestError {
        status: http::StatusCode::BAD_REQUEST,
        code: "BAD_USER_INPUT",
    };
    let forbidden = || RequestError {
        status: http::StatusCode::FORBIDDEN,
        code: "FORBIDDEN",
    };
    let mime = request
        .headers()
        .get(http::header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.split(';').next())
        .map(str::trim);
    if !mime.is_some_and(|v| {
        v.eq_ignore_ascii_case("application/json")
            || v.eq_ignore_ascii_case("application/graphql+json")
    }) {
        return Err(RequestError {
            status: http::StatusCode::UNSUPPORTED_MEDIA_TYPE,
            code: "UNSUPPORTED_MEDIA_TYPE",
        });
    }
    let has_auth = request.headers().contains_key(http::header::AUTHORIZATION);
    let signed = if has_auth {
        let (verified, key) = crate::server::verify_and_lookup_key(
            head,
            &ctx.config,
            ctx.auth_store.as_deref(),
            (ctx.clock)(),
            is_tls,
            true,
        );
        Some((
            verified.map_err(|_| forbidden())?,
            key.ok_or_else(forbidden)?,
        ))
    } else {
        None
    };
    let content_md5 = request
        .headers()
        .get("content-md5")
        .map(|value| value.to_str().map_err(|_| invalid()))
        .transpose()?;
    let mut verifier = signed
        .as_ref()
        .map(|(auth, key)| {
            crate::payload::PayloadVerifier::new(
                auth,
                &key.secret_access_key,
                content_md5,
                is_tls || ctx.config.allow_unsigned_payload,
            )
            .map_err(|_| forbidden())
        })
        .transpose()?;
    let collected = http_body_util::Limited::new(
        request.into_body(),
        ctx.config.graphql_max_http_body_bytes(),
    )
    .collect()
    .await
    .map_err(|_| RequestError {
        status: http::StatusCode::PAYLOAD_TOO_LARGE,
        code: "PAYLOAD_TOO_LARGE",
    })?;
    let bytes = collected.to_bytes();
    let decoded = if let Some(verifier) = &mut verifier {
        verifier.feed(&bytes).map_err(|_| forbidden())?
    } else {
        bytes.to_vec()
    };
    if let Some(verifier) = verifier {
        verifier.finish().map_err(|_| forbidden())?;
    }
    let body = serde_json::from_slice(&decoded).map_err(|_| invalid())?;
    let principal = match signed {
        Some((_, key)) => GraphQlPrincipal {
            sig_valid: true,
            key: Some(key),
        },
        None => GraphQlPrincipal {
            sig_valid: false,
            key: None,
        },
    };
    Ok((principal, body))
}

fn response(
    status: http::StatusCode,
    value: serde_json::Value,
) -> http::Response<crate::response::ResponseBody> {
    use http_body_util::BodyExt;
    let bytes = serde_json::to_vec(&value).unwrap_or_else(|_| b"{}".to_vec());
    let mut response = http::Response::new(
        http_body_util::Full::new(bytes::Bytes::from(bytes))
            .map_err(|never: std::convert::Infallible| match never {})
            .boxed(),
    );
    *response.status_mut() = status;
    response.headers_mut().insert(
        http::header::CONTENT_TYPE,
        http::HeaderValue::from_static("application/json"),
    );
    response
}

fn error_response(
    status: http::StatusCode,
    code: &str,
    message: &str,
) -> http::Response<crate::response::ResponseBody> {
    response(
        status,
        serde_json::json!({"errors":[{"message":message,"extensions":{"code":code}}]}),
    )
}

pub(crate) async fn handle_graphql(
    request: http::Request<hyper::body::Incoming>,
    head: soko_s3_core::types::HttpRequestHead,
    ctx: crate::server::ServerContext,
    is_tls: bool,
) -> http::Response<crate::response::ResponseBody> {
    let (principal, request) = match read_graphql_request(request, &head, &ctx, is_tls).await {
        Ok(value) => value,
        Err(error) => return error_response(error.status, error.code, "Invalid GraphQL request"),
    };
    let doc = match soko_s3_core::graphql::parse_document(&request.query) {
        Ok(doc) => doc,
        Err(error) => {
            let code = match error {
                soko_s3_core::graphql::GraphQlParseError::Syntax(_) => "SYNTAX_ERROR",
                _ => "VALIDATION_ERROR",
            };
            return error_response(
                http::StatusCode::BAD_REQUEST,
                code,
                "Invalid GraphQL document",
            );
        }
    };
    let operation =
        match soko_s3_core::graphql::select_operation(&doc, request.operation_name.as_deref()) {
            Ok(operation) => operation,
            Err(_) => {
                return error_response(
                    http::StatusCode::BAD_REQUEST,
                    "VALIDATION_ERROR",
                    "Invalid operation selection",
                );
            }
        };
    let variables = request.variables.unwrap_or_default();
    match executor::execute(&doc, operation, &variables, &principal, &ctx).await {
        Ok(value) if executor::projected_len(&value) <= ctx.config.graphql_max_response_bytes() => {
            response(http::StatusCode::OK, value)
        }
        Ok(_) => error_response(
            http::StatusCode::OK,
            "PAYLOAD_TOO_LARGE",
            "Response limit exceeded",
        ),
        Err((status, error)) => response(
            http::StatusCode::from_u16(status).unwrap_or(http::StatusCode::INTERNAL_SERVER_ERROR),
            serde_json::json!({"errors":[error]}),
        ),
    }
}
