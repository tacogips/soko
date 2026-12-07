//! Dedicated HTTP/1.1 management API listener (`--admin-listen`) and session cookie helpers.

use std::{convert::Infallible, net::SocketAddr, sync::Arc, time::Duration};

use http::{HeaderMap, Request, Response, StatusCode, header};
use hyper::{body::Incoming, server::conn::http1, service::service_fn};
use hyper_util::rt::TokioIo;
use tokio::{
    net::TcpListener,
    sync::watch,
    task::{JoinHandle, JoinSet},
};

use crate::{admin_api::json_error, response::ResponseBody, server::ServerContext};

pub(crate) const SESSION_COOKIE_NAME: &str = "soko_session";
pub(crate) const SESSION_TTL_SECS: i64 = 86_400;

/// Binds and spawns the optional dedicated JSON management API listener.
pub(crate) async fn spawn_admin_listener(
    addr: SocketAddr,
    ctx: Arc<ServerContext>,
    mut shutdown: watch::Receiver<bool>,
) -> anyhow::Result<(SocketAddr, JoinHandle<()>)> {
    let listener = TcpListener::bind(addr).await?;
    let bound_addr = listener.local_addr()?;

    let task = tokio::spawn(async move {
        let mut connections = JoinSet::new();
        loop {
            if *shutdown.borrow() {
                break;
            }
            let accepted = tokio::select! {
                changed = shutdown.changed() => {
                    if changed.is_err() || *shutdown.borrow() {
                        break;
                    }
                    continue;
                }
                Some(_) = connections.join_next(), if !connections.is_empty() => continue,
                res = listener.accept() => res,
            };
            let (stream, _) = match accepted {
                Ok(conn) => conn,
                Err(error)
                    if matches!(
                        error.raw_os_error(),
                        Some(libc::ECONNABORTED | libc::ECONNRESET | libc::EMFILE | libc::ENFILE)
                    ) =>
                {
                    tokio::time::sleep(Duration::from_millis(50)).await;
                    continue;
                }
                Err(error) => {
                    tracing::warn!(?error, "admin listener accept error; stopping");
                    break;
                }
            };
            let ctx = Arc::clone(&ctx);
            connections.spawn(async move {
                let service =
                    service_fn(move |request| handle_admin_request(request, Arc::clone(&ctx)));
                let _ = http1::Builder::new()
                    .keep_alive(true)
                    .serve_connection(TokioIo::new(stream), service)
                    .await;
            });
        }
        connections.abort_all();
        while connections.join_next().await.is_some() {}
    });

    Ok((bound_addr, task))
}

async fn handle_admin_request(
    req: Request<Incoming>,
    ctx: Arc<ServerContext>,
) -> Result<Response<ResponseBody>, Infallible> {
    let path = req.uri().path();
    if path.starts_with("/api/") || path.starts_with("/_soko/api/") {
        return Ok(crate::admin_api::handle_api(&ctx, req, false).await);
    }
    Ok(json_error(StatusCode::NOT_FOUND, "not found"))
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

/// Formats a `Set-Cookie` header value establishing a management API session.
#[must_use]
pub(crate) fn build_session_cookie(token: &str, is_tls: bool) -> String {
    if is_tls {
        format!(
            "{SESSION_COOKIE_NAME}={token}; HttpOnly; SameSite=Lax; Path=/; Max-Age={SESSION_TTL_SECS}; Secure"
        )
    } else {
        format!(
            "{SESSION_COOKIE_NAME}={token}; HttpOnly; SameSite=Lax; Path=/; Max-Age={SESSION_TTL_SECS}"
        )
    }
}

/// Formats a `Set-Cookie` header value clearing the management API session cookie.
#[must_use]
pub(crate) fn build_clear_session_cookie(is_tls: bool) -> String {
    if is_tls {
        format!("{SESSION_COOKIE_NAME}=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0; Secure")
    } else {
        format!("{SESSION_COOKIE_NAME}=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0")
    }
}
