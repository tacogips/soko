//! Embedded Web GUI (`/_soko/`) static asset serving and session cookie helpers.

use bytes::Bytes;
use http::{HeaderMap, HeaderValue, Method, Request, Response, StatusCode, header};
use http_body_util::{BodyExt, Empty, Full};
use hyper::body::Incoming;

use crate::{response::ResponseBody, server::ServerContext};

const INDEX_HTML: &str = include_str!("../assets/gui/index.html");
const STYLE_CSS: &str = include_str!("../assets/gui/style.css");
const APP_JS: &str = include_str!("../assets/gui/app.js");

pub(crate) const SESSION_COOKIE_NAME: &str = "soko_session";
pub(crate) const SESSION_TTL_SECS: i64 = 86_400;

/// Intercepts GUI static asset requests, browser `GET /` redirects, and `/_soko/api/*` calls.
///
/// Returns `Ok(response)` if handled by the GUI subsystem, or `Err(req)` if the request
/// should proceed to normal S3 routing untouched.
#[allow(clippy::result_large_err)]
pub(crate) async fn maybe_handle_gui(
    ctx: &ServerContext,
    req: Request<Incoming>,
    is_tls: bool,
) -> Result<Response<ResponseBody>, Request<Incoming>> {
    if !ctx.config.gui_enabled {
        return Err(req);
    }

    let path = req.uri().path();
    let method = req.method();

    // Browser GET / -> 302 /_soko/ when Accept contains text/html, no Authorization header,
    // and no presigned X-Amz-Signature query parameter.
    if *method == Method::GET && path == "/" && is_browser_html_root_request(&req) {
        return Ok(redirect_to_gui());
    }

    if path == "/_soko" {
        return Ok(redirect_to_gui());
    }

    if path.starts_with("/_soko/api/") {
        return Ok(crate::gui_api::handle_api(ctx, req, is_tls).await);
    }

    if *method == Method::GET || *method == Method::HEAD {
        match path {
            "/_soko/" | "/_soko/index.html" => {
                return Ok(static_asset_response(
                    method,
                    INDEX_HTML,
                    "text/html; charset=utf-8",
                ));
            }
            "/_soko/style.css" => {
                return Ok(static_asset_response(
                    method,
                    STYLE_CSS,
                    "text/css; charset=utf-8",
                ));
            }
            "/_soko/app.js" => {
                return Ok(static_asset_response(
                    method,
                    APP_JS,
                    "application/javascript; charset=utf-8",
                ));
            }
            _ => {}
        }
    }

    if path.starts_with("/_soko/") {
        return Ok(plain_status_response(StatusCode::NOT_FOUND, "not found"));
    }

    Err(req)
}

fn is_browser_html_root_request(req: &Request<Incoming>) -> bool {
    if req.headers().contains_key(header::AUTHORIZATION) {
        return false;
    }
    if let Some(query) = req.uri().query()
        && query.split('&').any(|pair| {
            let key = pair.split('=').next().unwrap_or("");
            key.eq_ignore_ascii_case("x-amz-signature")
        })
    {
        return false;
    }
    req.headers()
        .get(header::ACCEPT)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|accept| accept.to_ascii_lowercase().contains("text/html"))
}

fn redirect_to_gui() -> Response<ResponseBody> {
    let mut res = Response::new(
        Empty::<Bytes>::new()
            .map_err(|never| match never {})
            .boxed(),
    );
    *res.status_mut() = StatusCode::FOUND;
    res.headers_mut()
        .insert(header::LOCATION, HeaderValue::from_static("/_soko/"));
    res
}

fn static_asset_response(
    method: &Method,
    content: &'static str,
    content_type: &'static str,
) -> Response<ResponseBody> {
    let body = if *method == Method::HEAD {
        Empty::<Bytes>::new()
            .map_err(|never| match never {})
            .boxed()
    } else {
        Full::new(Bytes::from_static(content.as_bytes()))
            .map_err(|never| match never {})
            .boxed()
    };
    let mut res = Response::new(body);
    let headers = res.headers_mut();
    headers.insert(header::CONTENT_TYPE, HeaderValue::from_static(content_type));
    headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-cache"));
    headers.insert(
        "x-content-type-options",
        HeaderValue::from_static("nosniff"),
    );
    if let Ok(len) = HeaderValue::from_str(&content.len().to_string()) {
        headers.insert(header::CONTENT_LENGTH, len);
    }
    res
}

fn plain_status_response(status: StatusCode, msg: &'static str) -> Response<ResponseBody> {
    let mut res = Response::new(
        Full::new(Bytes::from_static(msg.as_bytes()))
            .map_err(|never| match never {})
            .boxed(),
    );
    *res.status_mut() = status;
    res.headers_mut().insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("text/plain; charset=utf-8"),
    );
    res
}

/// Extracts the `soko_session` cookie value from HTTP request headers.
#[must_use]
pub(crate) fn extract_session_cookie(headers: &HeaderMap) -> Option<String> {
    for value in headers.get_all(header::COOKIE) {
        let Ok(raw) = value.to_str() else {
            continue;
        };
        for pair in raw.split(';') {
            let trimmed = pair.trim();
            if let Some((name, val)) = trimmed.split_once('=')
                && name.trim() == SESSION_COOKIE_NAME
            {
                let token = val.trim();
                if !token.is_empty() {
                    return Some(token.to_owned());
                }
            }
        }
    }
    None
}

/// Formats a `Set-Cookie` header value establishing a GUI session.
#[must_use]
pub(crate) fn build_session_cookie(token: &str, is_tls: bool) -> String {
    if is_tls {
        format!(
            "{SESSION_COOKIE_NAME}={token}; HttpOnly; SameSite=Lax; Path=/_soko; Max-Age={SESSION_TTL_SECS}; Secure"
        )
    } else {
        format!(
            "{SESSION_COOKIE_NAME}={token}; HttpOnly; SameSite=Lax; Path=/_soko; Max-Age={SESSION_TTL_SECS}"
        )
    }
}

/// Formats a `Set-Cookie` header value clearing the GUI session cookie.
#[must_use]
pub(crate) fn build_clear_session_cookie(is_tls: bool) -> String {
    if is_tls {
        format!("{SESSION_COOKIE_NAME}=; HttpOnly; SameSite=Lax; Path=/_soko; Max-Age=0; Secure")
    } else {
        format!("{SESSION_COOKIE_NAME}=; HttpOnly; SameSite=Lax; Path=/_soko; Max-Age=0")
    }
}
