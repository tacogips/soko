//! JSON management API (`/api/*`) backed by `AuthStore`, `StorageEngine`, and `MountRegistry`.

use std::{
    collections::{BTreeMap, HashMap},
    io::Write as _,
    sync::Arc,
};

use bytes::Bytes;
use http::{HeaderValue, Method, Request, Response, StatusCode, header};
use http_body_util::{BodyExt, Empty, Full, Limited};
use hyper::body::Incoming;
use serde::{Deserialize, Serialize};
use soko_adapters::{AdapterError, AdapterListRequest, guess_content_type};
use soko_auth::{AuthError, AuthStore, UserRecord, UserRole};
use soko_s3_core::types::{BucketName, ObjectKey};
use soko_storage::{BucketReadSnapshot, ListObjectsOptions, StorageError};

use crate::{
    admin_api_admin::{handle_keys_route, handle_mounts_route, handle_users_route},
    admin_server::{
        SESSION_TTL_SECS, build_clear_session_cookie, build_session_cookie, extract_session_cookie,
    },
    response::ResponseBody,
    server::ServerContext,
};

const MAX_JSON_BODY_BYTES: usize = 1024 * 1024;
const MAX_UPLOAD_BODY_BYTES: usize = 64 * 1024 * 1024;

#[derive(Serialize)]
struct ErrorBody {
    error: String,
}

#[derive(Serialize)]
struct AuthStatusResponse {
    initialized: bool,
    authenticated: bool,
    user: Option<UserRecord>,
}

#[derive(Deserialize)]
struct CredentialsRequest {
    username: String,
    password: String,
}

#[derive(Serialize)]
struct BucketSummary {
    name: String,
    kind: String,
    read_only: bool,
    public_read: bool,
    created_at: i64,
}

#[derive(Deserialize)]
struct CreateBucketRequest {
    name: String,
    #[serde(default)]
    public_read: bool,
}

#[derive(Serialize)]
struct GuiObjectItem {
    key: String,
    size: u64,
    etag: String,
    last_modified: i64,
    content_type: String,
}

#[derive(Serialize)]
struct GuiListObjectsResponse {
    objects: Vec<GuiObjectItem>,
    common_prefixes: Vec<String>,
    is_truncated: bool,
    next_continuation_token: Option<String>,
}

/// Dispatches all `/api/*` (and legacy `/_soko/api/*`) management requests.
pub(crate) async fn handle_api(
    ctx: &ServerContext,
    req: Request<Incoming>,
    is_tls: bool,
) -> Response<ResponseBody> {
    let Some(auth_store) = ctx.auth_store.clone() else {
        return json_error(
            StatusCode::SERVICE_UNAVAILABLE,
            "SQLite auth store is not configured",
        );
    };

    let method = req.method().clone();
    let path = req.uri().path().to_owned();
    let sub = path
        .strip_prefix("/api")
        .or_else(|| path.strip_prefix("/_soko/api"))
        .unwrap_or("");

    match (method.clone(), sub) {
        (Method::GET, "/auth/status") => handle_auth_status(&auth_store, &req),
        (Method::POST, "/auth/setup") => handle_auth_setup(&auth_store, req, is_tls).await,
        (Method::POST, "/auth/login") => handle_auth_login(&auth_store, req, is_tls).await,
        (Method::POST, "/auth/logout") => handle_auth_logout(&auth_store, &req, is_tls),
        _ => dispatch_authenticated(ctx, &auth_store, req, method, sub).await,
    }
}

async fn dispatch_authenticated(
    ctx: &ServerContext,
    auth_store: &Arc<AuthStore>,
    req: Request<Incoming>,
    method: Method,
    sub: &str,
) -> Response<ResponseBody> {
    let user = match require_session(auth_store, req.headers()) {
        Ok((_, user)) => user,
        Err(resp) => return resp,
    };

    // Buckets & Objects (authenticated users)
    if sub == "/buckets" {
        return match method {
            Method::GET => handle_list_buckets(ctx, auth_store).await,
            Method::POST => handle_create_bucket(ctx, req).await,
            _ => json_error(StatusCode::METHOD_NOT_ALLOWED, "method not allowed"),
        };
    }

    if let Some(rest) = sub.strip_prefix("/buckets/") {
        return handle_bucket_subroute(ctx, req, method, rest).await;
    }

    // Admin-only management routes
    if sub == "/keys" || sub.starts_with("/keys/") {
        if let Err(resp) = require_admin(&user) {
            return resp;
        }
        return handle_keys_route(auth_store, &user, req, method, sub).await;
    }

    if sub == "/mounts" || sub.starts_with("/mounts/") {
        if let Err(resp) = require_admin(&user) {
            return resp;
        }
        return handle_mounts_route(ctx, auth_store, req, method, sub).await;
    }

    if sub == "/users" || sub.starts_with("/users/") {
        if let Err(resp) = require_admin(&user) {
            return resp;
        }
        return handle_users_route(auth_store, &user, req, method, sub).await;
    }

    json_error(StatusCode::NOT_FOUND, "API endpoint not found")
}

// -----------------------------------------------------------------------------
// Auth Endpoints
// -----------------------------------------------------------------------------

fn handle_auth_status(auth_store: &AuthStore, req: &Request<Incoming>) -> Response<ResponseBody> {
    let initialized = match auth_store.has_any_users() {
        Ok(v) => v,
        Err(err) => return auth_err_response(err),
    };
    let user = extract_session_cookie(req.headers())
        .and_then(|tok| auth_store.verify_session(&tok).ok().flatten())
        .map(|(_, u)| u);
    json_ok(
        StatusCode::OK,
        &AuthStatusResponse {
            initialized,
            authenticated: user.is_some(),
            user,
        },
    )
}

async fn handle_auth_setup(
    auth_store: &AuthStore,
    req: Request<Incoming>,
    is_tls: bool,
) -> Response<ResponseBody> {
    let body: CredentialsRequest = match read_json_body(req).await {
        Ok(v) => v,
        Err(resp) => return resp,
    };
    let created = match auth_store.bootstrap_admin_if_empty(&body.username, &body.password) {
        Ok(Some(user)) => user,
        Ok(None) => {
            return json_error(
                StatusCode::CONFLICT,
                "initial admin account is already configured",
            );
        }
        Err(err) => return auth_err_response(err),
    };
    let (raw_token, _) = match auth_store.create_session(created.id, SESSION_TTL_SECS) {
        Ok(pair) => pair,
        Err(err) => return auth_err_response(err),
    };
    let mut res = json_ok(StatusCode::OK, &serde_json::json!({ "user": created }));
    set_cookie_header(&mut res, &build_session_cookie(&raw_token, is_tls));
    res
}

async fn handle_auth_login(
    auth_store: &AuthStore,
    req: Request<Incoming>,
    is_tls: bool,
) -> Response<ResponseBody> {
    let body: CredentialsRequest = match read_json_body(req).await {
        Ok(v) => v,
        Err(resp) => return resp,
    };
    let user = match auth_store.verify_user(&body.username, &body.password) {
        Ok(Some(u)) => u,
        Ok(None) => return json_error(StatusCode::UNAUTHORIZED, "invalid username or password"),
        Err(err) => return auth_err_response(err),
    };
    let (raw_token, _) = match auth_store.create_session(user.id, SESSION_TTL_SECS) {
        Ok(pair) => pair,
        Err(err) => return auth_err_response(err),
    };
    let mut res = json_ok(StatusCode::OK, &serde_json::json!({ "user": user }));
    set_cookie_header(&mut res, &build_session_cookie(&raw_token, is_tls));
    res
}

fn handle_auth_logout(
    auth_store: &AuthStore,
    req: &Request<Incoming>,
    is_tls: bool,
) -> Response<ResponseBody> {
    let (token, _) = match require_session(auth_store, req.headers()) {
        Ok(pair) => pair,
        Err(resp) => return resp,
    };
    if let Err(err) = auth_store.delete_session(&token) {
        return auth_err_response(err);
    }
    let mut res = json_ok(StatusCode::OK, &serde_json::json!({ "ok": true }));
    set_cookie_header(&mut res, &build_clear_session_cookie(is_tls));
    res
}

fn require_session(
    auth_store: &AuthStore,
    headers: &http::HeaderMap,
) -> Result<(String, UserRecord), Response<ResponseBody>> {
    let Some(token) = extract_session_cookie(headers) else {
        return Err(json_error(
            StatusCode::UNAUTHORIZED,
            "authentication required",
        ));
    };
    match auth_store.verify_session(&token) {
        Ok(Some((_, user))) => Ok((token, user)),
        Ok(None) => Err(json_error(
            StatusCode::UNAUTHORIZED,
            "invalid or expired session",
        )),
        Err(err) => Err(auth_err_response(err)),
    }
}

fn require_admin(user: &UserRecord) -> Result<(), Response<ResponseBody>> {
    if user.role != UserRole::Admin {
        return Err(json_error(
            StatusCode::FORBIDDEN,
            "administrator privileges required",
        ));
    }
    Ok(())
}

// -----------------------------------------------------------------------------
// Buckets & Objects Endpoints
// -----------------------------------------------------------------------------

async fn handle_list_buckets(
    ctx: &ServerContext,
    auth_store: &Arc<AuthStore>,
) -> Response<ResponseBody> {
    let engine = Arc::clone(&ctx.engine);
    let mounts = ctx.mounts.clone();
    let store = Arc::clone(auth_store);
    let result = tokio::task::spawn_blocking(move || {
        let mut by_name: BTreeMap<String, BucketSummary> = BTreeMap::new();
        for (name, meta) in engine.list_buckets()? {
            by_name.insert(
                name.clone(),
                BucketSummary {
                    name,
                    kind: "native".to_owned(),
                    read_only: false,
                    public_read: meta.public_read,
                    created_at: meta.created_at,
                },
            );
        }
        let mount_times: HashMap<String, i64> = store
            .list_mounts()
            .unwrap_or_default()
            .into_iter()
            .map(|r| (r.bucket, r.created_at))
            .collect();
        for mounted in mounts.list() {
            let created_at = mount_times.get(&mounted.bucket).copied().unwrap_or(0);
            by_name.insert(
                mounted.bucket.clone(),
                BucketSummary {
                    name: mounted.bucket,
                    kind: mounted.adapter.kind().as_str().to_owned(),
                    read_only: mounted.adapter.is_read_only(),
                    public_read: mounted.public_read,
                    created_at,
                },
            );
        }
        Ok::<_, StorageError>(by_name.into_values().collect::<Vec<_>>())
    })
    .await;

    match result {
        Ok(Ok(buckets)) => json_ok(StatusCode::OK, &serde_json::json!({ "buckets": buckets })),
        Ok(Err(err)) => storage_err_response(err),
        Err(_) => json_error(StatusCode::INTERNAL_SERVER_ERROR, "internal task error"),
    }
}

async fn handle_create_bucket(
    ctx: &ServerContext,
    req: Request<Incoming>,
) -> Response<ResponseBody> {
    let body: CreateBucketRequest = match read_json_body(req).await {
        Ok(v) => v,
        Err(resp) => return resp,
    };
    if BucketName::new(&body.name).is_err() {
        return json_error(StatusCode::BAD_REQUEST, "invalid bucket name");
    }
    if ctx.mounts.contains(&body.name) {
        return json_error(
            StatusCode::CONFLICT,
            "bucket name collides with an active storage mount",
        );
    }
    let engine = Arc::clone(&ctx.engine);
    let name = body.name.clone();
    let public_read = body.public_read;
    let res = tokio::task::spawn_blocking(move || engine.create_bucket(&name, public_read)).await;
    match res {
        Ok(Ok(_)) => json_ok(
            StatusCode::CREATED,
            &serde_json::json!({ "name": body.name, "public_read": public_read }),
        ),
        Ok(Err(err)) => storage_err_response(err),
        Err(_) => json_error(StatusCode::INTERNAL_SERVER_ERROR, "internal task error"),
    }
}

async fn handle_bucket_subroute(
    ctx: &ServerContext,
    req: Request<Incoming>,
    method: Method,
    rest: &str,
) -> Response<ResponseBody> {
    let (raw_bucket, tail) = match rest.split_once('/') {
        Some((b, t)) => (b, Some(t)),
        None => (rest, None),
    };
    let Some(bucket) = percent_decode(raw_bucket) else {
        return json_error(StatusCode::BAD_REQUEST, "invalid bucket encoding");
    };
    if BucketName::new(&bucket).is_err() {
        return json_error(StatusCode::BAD_REQUEST, "invalid bucket name");
    }

    match (method, tail) {
        (Method::DELETE, None) => handle_delete_bucket(ctx, bucket).await,
        (Method::GET, Some("objects")) => handle_list_objects(ctx, &bucket, &req).await,
        (Method::GET, Some("object")) => handle_get_object(ctx, &bucket, &req).await,
        (Method::PUT, Some("object")) => handle_put_object(ctx, &bucket, req).await,
        (Method::DELETE, Some("object")) => handle_delete_object(ctx, &bucket, &req).await,
        _ => json_error(StatusCode::NOT_FOUND, "bucket endpoint not found"),
    }
}

async fn handle_delete_bucket(ctx: &ServerContext, bucket: String) -> Response<ResponseBody> {
    if ctx.mounts.contains(&bucket) {
        return json_error(
            StatusCode::CONFLICT,
            "cannot delete a mounted bucket via native bucket API; remove the mount instead",
        );
    }
    let engine = Arc::clone(&ctx.engine);
    match tokio::task::spawn_blocking(move || engine.delete_bucket(&bucket)).await {
        Ok(Ok(())) => empty_status(StatusCode::NO_CONTENT),
        Ok(Err(err)) => storage_err_response(err),
        Err(_) => json_error(StatusCode::INTERNAL_SERVER_ERROR, "internal task error"),
    }
}

async fn handle_list_objects(
    ctx: &ServerContext,
    bucket: &str,
    req: &Request<Incoming>,
) -> Response<ResponseBody> {
    let query = parse_query(req.uri().query());
    let prefix = query.get("prefix").cloned().unwrap_or_default();
    let delimiter = query.get("delimiter").cloned().filter(|d| !d.is_empty());
    let continuation_token = query
        .get("continuation_token")
        .cloned()
        .filter(|t| !t.is_empty());
    let max_keys = query
        .get("max_keys")
        .and_then(|v| v.parse::<u32>().ok())
        .unwrap_or(200)
        .min(1000);

    if let Some(mounted) = ctx.mounts.get(bucket) {
        let list_req = AdapterListRequest {
            prefix,
            delimiter,
            start_after: None,
            continuation_token,
            max_keys,
        };
        return match mounted.adapter.list_objects_v2(&list_req).await {
            Ok(page) => json_ok(
                StatusCode::OK,
                &GuiListObjectsResponse {
                    objects: page
                        .objects
                        .into_iter()
                        .map(|o| GuiObjectItem {
                            key: o.key,
                            size: o.size,
                            etag: o.etag,
                            last_modified: o.last_modified,
                            content_type: o.content_type,
                        })
                        .collect(),
                    common_prefixes: page.common_prefixes,
                    is_truncated: page.is_truncated,
                    next_continuation_token: page.next_continuation_token,
                },
            ),
            Err(err) => adapter_err_response(err),
        };
    }

    let engine = Arc::clone(&ctx.engine);
    let bucket_owned = bucket.to_owned();
    let options = ListObjectsOptions {
        prefix,
        delimiter,
        start_after: None,
        continuation_token,
        max_keys: Some(max_keys as usize),
    };
    let result = tokio::task::spawn_blocking(move || {
        engine.list_objects_v2_filtered(&bucket_owned, &options, |_, _| Ok(true))
    })
    .await;

    match result {
        Ok(Ok(page)) => {
            let is_truncated = page.next_continuation_token.is_some();
            json_ok(
                StatusCode::OK,
                &GuiListObjectsResponse {
                    objects: page
                        .objects
                        .into_iter()
                        .map(|(key, meta)| GuiObjectItem {
                            key,
                            size: meta.size,
                            etag: meta.etag,
                            last_modified: meta.last_modified,
                            content_type: meta.content_type,
                        })
                        .collect(),
                    common_prefixes: page.common_prefixes,
                    is_truncated,
                    next_continuation_token: page.next_continuation_token,
                },
            )
        }
        Ok(Err(err)) => storage_err_response(err),
        Err(_) => json_error(StatusCode::INTERNAL_SERVER_ERROR, "internal task error"),
    }
}

async fn handle_get_object(
    ctx: &ServerContext,
    bucket: &str,
    req: &Request<Incoming>,
) -> Response<ResponseBody> {
    let query = parse_query(req.uri().query());
    let Some(key) = query.get("key").filter(|k| !k.is_empty()).cloned() else {
        return json_error(
            StatusCode::BAD_REQUEST,
            "missing required query param 'key'",
        );
    };

    if let Some(mounted) = ctx.mounts.get(bucket) {
        return match mounted.adapter.get_object(&key, None).await {
            Ok((meta, data)) => {
                let mut content_type = meta.content_type;
                if let Some(store) = ctx.auth_store.as_ref()
                    && let Ok(Some(rec)) = store.get_object_meta(bucket, &key)
                    && let Some(ct) = rec.content_type
                    && !ct.is_empty()
                {
                    content_type = ct;
                }
                build_object_download_response(data, &content_type, &meta.etag)
            }
            Err(err) => adapter_err_response(err),
        };
    }

    let engine = Arc::clone(&ctx.engine);
    let bucket_owned = bucket.to_owned();
    let key_owned = key.clone();
    let snapshot = match tokio::task::spawn_blocking(move || {
        engine.get_pinned_with_bucket(&bucket_owned, &key_owned)
    })
    .await
    {
        Ok(Ok(snap)) => snap,
        Ok(Err(err)) => return storage_err_response(err),
        Err(_) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, "internal task error"),
    };

    let pinned = match snapshot {
        BucketReadSnapshot::Present {
            object: Some(pinned),
            ..
        } => Arc::new(pinned),
        BucketReadSnapshot::Present { object: None, .. } => {
            return json_error(StatusCode::NOT_FOUND, "object not found");
        }
        BucketReadSnapshot::MissingBucket => {
            return json_error(StatusCode::NOT_FOUND, "bucket not found");
        }
    };

    let size = pinned.meta.size;
    let content_type = pinned.meta.content_type.clone();
    let etag = pinned.meta.etag.clone();
    if size == 0 {
        return build_object_download_response(Bytes::new(), &content_type, &etag);
    }

    let reader = match ctx.engine.open_reader_async(&pinned).await {
        Ok(r) => r,
        Err(err) => return storage_err_response(err),
    };
    let engine = Arc::clone(&ctx.engine);
    let pinned_clone = Arc::clone(&pinned);
    match tokio::task::spawn_blocking(move || {
        engine.read_slice_owned_with_reader(&pinned_clone, &reader, 0, size, false)
    })
    .await
    {
        Ok(Ok(data)) => build_object_download_response(data, &content_type, &etag),
        Ok(Err(err)) => storage_err_response(err),
        Err(_) => json_error(StatusCode::INTERNAL_SERVER_ERROR, "internal task error"),
    }
}

fn build_object_download_response(
    data: Bytes,
    content_type: &str,
    etag: &str,
) -> Response<ResponseBody> {
    let len = data.len();
    let mut res = Response::new(Full::new(data).map_err(|never| match never {}).boxed());
    let headers = res.headers_mut();
    if let Ok(val) = HeaderValue::from_str(content_type) {
        headers.insert(header::CONTENT_TYPE, val);
    }
    if let Ok(val) = HeaderValue::from_str(etag) {
        headers.insert(header::ETAG, val);
    }
    if let Ok(val) = HeaderValue::from_str(&len.to_string()) {
        headers.insert(header::CONTENT_LENGTH, val);
    }
    headers.insert(
        "x-content-type-options",
        HeaderValue::from_static("nosniff"),
    );
    headers.insert(
        "content-security-policy",
        HeaderValue::from_static("default-src 'none'; sandbox"),
    );
    res
}

async fn handle_put_object(
    ctx: &ServerContext,
    bucket: &str,
    req: Request<Incoming>,
) -> Response<ResponseBody> {
    let query = parse_query(req.uri().query());
    let Some(key) = query.get("key").filter(|k| !k.is_empty()).cloned() else {
        return json_error(
            StatusCode::BAD_REQUEST,
            "missing required query param 'key'",
        );
    };
    if ObjectKey::new(&key).is_err() {
        return json_error(StatusCode::BAD_REQUEST, "invalid object key");
    }

    let content_type = req
        .headers()
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .filter(|s| !s.is_empty() && *s != "application/octet-stream")
        .map_or_else(|| guess_content_type(&key), ToOwned::to_owned);

    if let Some(mounted) = ctx.mounts.get(bucket) {
        if mounted.adapter.is_read_only() {
            return json_error(StatusCode::FORBIDDEN, "mount is read-only");
        }
        let body = match read_bytes_body(req, MAX_UPLOAD_BODY_BYTES).await {
            Ok(b) => b,
            Err(resp) => return resp,
        };
        return match mounted
            .adapter
            .put_object(&key, body, Some(&content_type))
            .await
        {
            Ok(meta) => {
                if let Some(store) = ctx.auth_store.as_ref() {
                    let _ =
                        store.put_object_meta(bucket, &key, Some(&content_type), &BTreeMap::new());
                }
                json_ok(
                    StatusCode::OK,
                    &GuiObjectItem {
                        key: meta.key,
                        size: meta.size,
                        etag: meta.etag,
                        last_modified: meta.last_modified,
                        content_type,
                    },
                )
            }
            Err(err) => adapter_err_response(err),
        };
    }

    let body = match read_bytes_body(req, MAX_UPLOAD_BODY_BYTES).await {
        Ok(b) => b,
        Err(resp) => return resp,
    };
    let engine = Arc::clone(&ctx.engine);
    let bucket_owned = bucket.to_owned();
    let key_owned = key.clone();
    let permit = match engine
        .write_maintenance_pool()
        .acquire_batch(1, engine.fd_wait_timeout())
        .await
    {
        Ok(p) => p,
        Err(err) => return storage_err_response(err),
    };

    let result = tokio::task::spawn_blocking(move || {
        let _permit = permit;
        let packed_threshold = engine.packed_threshold_bytes();
        if packed_threshold > 0 && (body.len() as u64) < packed_threshold {
            engine.put_packed(
                &bucket_owned,
                &key_owned,
                &body,
                content_type,
                BTreeMap::new(),
                None,
                |_| Ok(()),
            )
        } else {
            let mut writer = engine.begin_blob_write_with_permit(Some(body.len() as u64), None)?;
            writer.write_all(&body)?;
            let staged = writer.finish()?;
            engine.publish_blob(
                &bucket_owned,
                &key_owned,
                staged,
                content_type,
                BTreeMap::new(),
                |_| Ok(()),
            )
        }
    })
    .await;

    match result {
        Ok(Ok(meta)) => json_ok(
            StatusCode::OK,
            &GuiObjectItem {
                key,
                size: meta.size,
                etag: meta.etag,
                last_modified: meta.last_modified,
                content_type: meta.content_type,
            },
        ),
        Ok(Err(err)) => storage_err_response(err),
        Err(_) => json_error(StatusCode::INTERNAL_SERVER_ERROR, "internal task error"),
    }
}

async fn handle_delete_object(
    ctx: &ServerContext,
    bucket: &str,
    req: &Request<Incoming>,
) -> Response<ResponseBody> {
    let query = parse_query(req.uri().query());
    let Some(key) = query.get("key").filter(|k| !k.is_empty()).cloned() else {
        return json_error(
            StatusCode::BAD_REQUEST,
            "missing required query param 'key'",
        );
    };

    if let Some(mounted) = ctx.mounts.get(bucket) {
        if mounted.adapter.is_read_only() {
            return json_error(StatusCode::FORBIDDEN, "mount is read-only");
        }
        return match mounted.adapter.delete_object(&key).await {
            Ok(()) => {
                if let Some(store) = ctx.auth_store.as_ref() {
                    let _ = store.delete_object_meta(bucket, &key);
                }
                empty_status(StatusCode::NO_CONTENT)
            }
            Err(err) => adapter_err_response(err),
        };
    }

    let engine = Arc::clone(&ctx.engine);
    let bucket_owned = bucket.to_owned();
    match tokio::task::spawn_blocking(move || engine.delete_object(&bucket_owned, &key, |_| Ok(())))
        .await
    {
        Ok(Ok(_)) => empty_status(StatusCode::NO_CONTENT),
        Ok(Err(err)) => storage_err_response(err),
        Err(_) => json_error(StatusCode::INTERNAL_SERVER_ERROR, "internal task error"),
    }
}

// -----------------------------------------------------------------------------
// Helpers
// -----------------------------------------------------------------------------

async fn read_bytes_body(
    req: Request<Incoming>,
    limit: usize,
) -> Result<Bytes, Response<ResponseBody>> {
    Limited::new(req.into_body(), limit)
        .collect()
        .await
        .map(http_body_util::Collected::to_bytes)
        .map_err(|_| json_error(StatusCode::PAYLOAD_TOO_LARGE, "request body too large"))
}

pub(crate) async fn read_json_body<T: serde::de::DeserializeOwned>(
    req: Request<Incoming>,
) -> Result<T, Response<ResponseBody>> {
    let bytes = read_bytes_body(req, MAX_JSON_BODY_BYTES).await?;
    serde_json::from_slice(&bytes)
        .map_err(|err| json_error(StatusCode::BAD_REQUEST, &format!("invalid JSON: {err}")))
}

pub(crate) fn json_ok<T: Serialize>(status: StatusCode, value: &T) -> Response<ResponseBody> {
    let body = serde_json::to_vec(value).unwrap_or_else(|_| b"{}".to_vec());
    let mut res = Response::new(
        Full::new(Bytes::from(body))
            .map_err(|never| match never {})
            .boxed(),
    );
    *res.status_mut() = status;
    res.headers_mut().insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/json"),
    );
    res
}

pub(crate) fn json_error(status: StatusCode, message: &str) -> Response<ResponseBody> {
    json_ok(
        status,
        &ErrorBody {
            error: message.to_owned(),
        },
    )
}

pub(crate) fn empty_status(status: StatusCode) -> Response<ResponseBody> {
    let mut res = Response::new(
        Empty::<Bytes>::new()
            .map_err(|never| match never {})
            .boxed(),
    );
    *res.status_mut() = status;
    res
}

fn set_cookie_header(res: &mut Response<ResponseBody>, cookie: &str) {
    if let Ok(val) = HeaderValue::from_str(cookie) {
        res.headers_mut().append(header::SET_COOKIE, val);
    }
}

pub(crate) fn auth_err_response(err: AuthError) -> Response<ResponseBody> {
    let status = match &err {
        AuthError::InvalidInput(_) | AuthError::Json(_) => StatusCode::BAD_REQUEST,
        AuthError::Conflict(_) => StatusCode::CONFLICT,
        AuthError::NotFound(_) => StatusCode::NOT_FOUND,
        _ => StatusCode::INTERNAL_SERVER_ERROR,
    };
    json_error(status, &err.to_string())
}

pub(crate) fn storage_err_response(err: StorageError) -> Response<ResponseBody> {
    let status = match err {
        StorageError::NoSuchBucket | StorageError::NoSuchKey => StatusCode::NOT_FOUND,
        StorageError::BucketAlreadyExists | StorageError::BucketNotEmpty => StatusCode::CONFLICT,
        StorageError::PreconditionFailed => StatusCode::PRECONDITION_FAILED,
        StorageError::SlowDown | StorageError::BucketInstanceChanged => {
            StatusCode::SERVICE_UNAVAILABLE
        }
        _ => StatusCode::INTERNAL_SERVER_ERROR,
    };
    json_error(status, &err.to_string())
}

pub(crate) fn adapter_err_response(err: AdapterError) -> Response<ResponseBody> {
    let status = match &err {
        AdapterError::NotFound => StatusCode::NOT_FOUND,
        AdapterError::ReadOnly | AdapterError::AccessDenied(_) => StatusCode::FORBIDDEN,
        AdapterError::InvalidKey(_) => StatusCode::BAD_REQUEST,
        AdapterError::RangeNotSatisfiable => StatusCode::RANGE_NOT_SATISFIABLE,
        AdapterError::Connection(_) => StatusCode::BAD_GATEWAY,
        AdapterError::Io(_) => StatusCode::INTERNAL_SERVER_ERROR,
    };
    json_error(status, &err.to_string())
}

fn parse_query(query: Option<&str>) -> HashMap<String, String> {
    let mut map = HashMap::new();
    let Some(q) = query else {
        return map;
    };
    for pair in q.split('&') {
        if pair.is_empty() {
            continue;
        }
        let (k, v) = pair.split_once('=').unwrap_or((pair, ""));
        if let (Some(dk), Some(dv)) = (percent_decode(k), percent_decode(v)) {
            map.insert(dk, dv);
        }
    }
    map
}

pub(crate) fn percent_decode(input: &str) -> Option<String> {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'%' => {
                if i + 2 >= bytes.len() {
                    return None;
                }
                let hi = hex_nibble(bytes[i + 1])?;
                let lo = hex_nibble(bytes[i + 2])?;
                out.push((hi << 4) | lo);
                i += 3;
            }
            b'+' => {
                out.push(b' ');
                i += 1;
            }
            b => {
                out.push(b);
                i += 1;
            }
        }
    }
    String::from_utf8(out).ok()
}

const fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}
