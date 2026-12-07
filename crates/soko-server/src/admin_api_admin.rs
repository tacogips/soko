//! Admin-only JSON management API endpoints (`/api/keys`, `/api/mounts`, `/api/users`).

use std::{collections::HashMap, sync::Arc};

use http::{Method, Request, Response, StatusCode};
use hyper::body::Incoming;
use serde::{Deserialize, Serialize};
use soko_adapters::{MountBackendConfig, MountedBucket, build_adapter};
use soko_auth::{AuthStore, MountRecord, UserRecord, UserRole};
use soko_s3_core::types::{BucketName, BucketScope, Capabilities};
use soko_storage::StorageError;

use crate::{
    admin_api::{
        adapter_err_response, auth_err_response, empty_status, json_error, json_ok, percent_decode,
        read_json_body, storage_err_response,
    },
    response::ResponseBody,
    server::ServerContext,
};

#[derive(Deserialize)]
struct CreateKeyRequest {
    #[serde(default)]
    description: String,
    caps: CapsInput,
    #[serde(default)]
    scope: ScopeInput,
}

#[derive(Deserialize)]
struct CapsInput {
    #[serde(default)]
    can_read: bool,
    #[serde(default)]
    can_write: bool,
    #[serde(default)]
    can_delete: bool,
    #[serde(default)]
    can_list: bool,
    #[serde(default)]
    can_admin: bool,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum ScopeInput {
    All(String),
    List(Vec<String>),
}

impl Default for ScopeInput {
    fn default() -> Self {
        Self::All("*".to_owned())
    }
}

#[derive(Deserialize)]
struct PatchKeyRequest {
    enabled: bool,
}

#[derive(Deserialize)]
struct CreateMountRequest {
    bucket: String,
    #[serde(default)]
    public_read: bool,
    config: MountBackendConfig,
}

#[derive(Serialize)]
struct MountSummaryResponse {
    bucket: String,
    adapter_kind: String,
    public_read: bool,
    read_only: bool,
    config: MountBackendConfig,
    created_at: i64,
}

#[derive(Deserialize)]
struct CreateUserRequest {
    username: String,
    password: String,
    #[serde(default = "default_user_role")]
    role: UserRole,
}

const fn default_user_role() -> UserRole {
    UserRole::User
}

#[derive(Deserialize)]
struct UpdatePasswordRequest {
    password: String,
}

// -----------------------------------------------------------------------------
// Admin: Access Keys Endpoints
// -----------------------------------------------------------------------------

pub(crate) async fn handle_keys_route(
    auth_store: &AuthStore,
    user: &UserRecord,
    req: Request<Incoming>,
    method: Method,
    sub: &str,
) -> Response<ResponseBody> {
    if sub == "/keys" {
        return match method {
            Method::GET => match auth_store.list_access_keys() {
                Ok(keys) => json_ok(StatusCode::OK, &serde_json::json!({ "keys": keys })),
                Err(err) => auth_err_response(err),
            },
            Method::POST => {
                let body: CreateKeyRequest = match read_json_body(req).await {
                    Ok(v) => v,
                    Err(resp) => return resp,
                };
                let caps = Capabilities {
                    can_read: body.caps.can_read,
                    can_write: body.caps.can_write,
                    can_delete: body.caps.can_delete,
                    can_list: body.caps.can_list,
                    can_admin: body.caps.can_admin,
                };
                let scope = match body.scope {
                    ScopeInput::All(s) if s == "*" => BucketScope::All,
                    ScopeInput::All(other) => {
                        return json_error(
                            StatusCode::BAD_REQUEST,
                            &format!("invalid scope '{other}'; expected '*' or bucket array"),
                        );
                    }
                    ScopeInput::List(list) => BucketScope::AllowList(list),
                };
                match auth_store.create_access_key(caps, scope, Some(user.id), &body.description) {
                    Ok(created) => json_ok(StatusCode::CREATED, &created),
                    Err(err) => auth_err_response(err),
                }
            }
            _ => json_error(StatusCode::METHOD_NOT_ALLOWED, "method not allowed"),
        };
    }

    let Some(raw_id) = sub.strip_prefix("/keys/") else {
        return json_error(StatusCode::NOT_FOUND, "not found");
    };
    let Some(id) = percent_decode(raw_id) else {
        return json_error(StatusCode::BAD_REQUEST, "invalid key id encoding");
    };

    match method {
        Method::PATCH => {
            let body: PatchKeyRequest = match read_json_body(req).await {
                Ok(v) => v,
                Err(resp) => return resp,
            };
            match auth_store.set_access_key_enabled(&id, body.enabled) {
                Ok(()) => json_ok(
                    StatusCode::OK,
                    &serde_json::json!({ "access_key_id": id, "enabled": body.enabled }),
                ),
                Err(err) => auth_err_response(err),
            }
        }
        Method::DELETE => match auth_store.delete_access_key(&id) {
            Ok(true) => empty_status(StatusCode::NO_CONTENT),
            Ok(false) => json_error(StatusCode::NOT_FOUND, "access key not found"),
            Err(err) => auth_err_response(err),
        },
        _ => json_error(StatusCode::METHOD_NOT_ALLOWED, "method not allowed"),
    }
}

// -----------------------------------------------------------------------------
// Admin: Mounts Endpoints
// -----------------------------------------------------------------------------

pub(crate) async fn handle_mounts_route(
    ctx: &ServerContext,
    auth_store: &AuthStore,
    req: Request<Incoming>,
    method: Method,
    sub: &str,
) -> Response<ResponseBody> {
    if sub == "/mounts" {
        return match method {
            Method::GET => {
                let mount_times: HashMap<String, i64> = auth_store
                    .list_mounts()
                    .unwrap_or_default()
                    .into_iter()
                    .map(|r| (r.bucket, r.created_at))
                    .collect();
                let mounts: Vec<MountSummaryResponse> = ctx
                    .mounts
                    .list()
                    .into_iter()
                    .map(|m| MountSummaryResponse {
                        created_at: mount_times.get(&m.bucket).copied().unwrap_or(0),
                        adapter_kind: m.adapter.kind().as_str().to_owned(),
                        read_only: m.adapter.is_read_only(),
                        public_read: m.public_read,
                        config: m.config.redacted(),
                        bucket: m.bucket,
                    })
                    .collect();
                json_ok(StatusCode::OK, &serde_json::json!({ "mounts": mounts }))
            }
            Method::POST => handle_create_mount(ctx, auth_store, req).await,
            _ => json_error(StatusCode::METHOD_NOT_ALLOWED, "method not allowed"),
        };
    }

    let Some(rest) = sub.strip_prefix("/mounts/") else {
        return json_error(StatusCode::NOT_FOUND, "not found");
    };

    if let Some(raw_bucket) = rest.strip_suffix("/test") {
        if method != Method::POST {
            return json_error(StatusCode::METHOD_NOT_ALLOWED, "method not allowed");
        }
        let Some(bucket) = percent_decode(raw_bucket) else {
            return json_error(StatusCode::BAD_REQUEST, "invalid bucket encoding");
        };
        let Some(mounted) = ctx.mounts.get(&bucket) else {
            return json_error(StatusCode::NOT_FOUND, "mount not found");
        };
        return match mounted.adapter.health_check().await {
            Ok(()) => json_ok(StatusCode::OK, &serde_json::json!({ "ok": true })),
            Err(err) => json_error(StatusCode::BAD_GATEWAY, &err.to_string()),
        };
    }

    if method == Method::DELETE {
        let Some(bucket) = percent_decode(rest) else {
            return json_error(StatusCode::BAD_REQUEST, "invalid bucket encoding");
        };
        let removed_live = ctx.mounts.remove(&bucket).is_some();
        let removed_db = match auth_store.delete_mount(&bucket) {
            Ok(v) => v,
            Err(err) => return auth_err_response(err),
        };
        if !removed_live && !removed_db {
            return json_error(StatusCode::NOT_FOUND, "mount not found");
        }
        return empty_status(StatusCode::NO_CONTENT);
    }

    json_error(StatusCode::METHOD_NOT_ALLOWED, "method not allowed")
}

async fn handle_create_mount(
    ctx: &ServerContext,
    auth_store: &AuthStore,
    req: Request<Incoming>,
) -> Response<ResponseBody> {
    let body: CreateMountRequest = match read_json_body(req).await {
        Ok(v) => v,
        Err(resp) => return resp,
    };
    if BucketName::new(&body.bucket).is_err() {
        return json_error(StatusCode::BAD_REQUEST, "invalid mount bucket name");
    }

    let engine = Arc::clone(&ctx.engine);
    let bucket_check = body.bucket.clone();
    match tokio::task::spawn_blocking(move || engine.head_bucket(&bucket_check)).await {
        Ok(Ok(_)) => {
            return json_error(
                StatusCode::CONFLICT,
                "a native bucket with this name already exists",
            );
        }
        Ok(Err(StorageError::NoSuchBucket)) => {}
        Ok(Err(err)) => return storage_err_response(err),
        Err(_) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, "internal task error"),
    }

    let adapter = match build_adapter(&body.config) {
        Ok(a) => a,
        Err(err) => return adapter_err_response(err),
    };
    let config_json = match serde_json::to_string(&body.config) {
        Ok(j) => j,
        Err(err) => return json_error(StatusCode::BAD_REQUEST, &err.to_string()),
    };

    let record = MountRecord {
        bucket: body.bucket.clone(),
        adapter_kind: body.config.kind().as_str().to_owned(),
        config_json,
        public_read: body.public_read,
        enabled: true,
        created_at: 0,
        updated_at: 0,
    };
    let persisted = match auth_store.upsert_mount(&record) {
        Ok(r) => r,
        Err(err) => return auth_err_response(err),
    };

    let read_only = adapter.is_read_only();
    let kind_str = adapter.kind().as_str().to_owned();
    let redacted = body.config.redacted();

    ctx.mounts.upsert(MountedBucket {
        bucket: body.bucket.clone(),
        public_read: body.public_read,
        config: body.config,
        adapter,
    });

    json_ok(
        StatusCode::CREATED,
        &MountSummaryResponse {
            bucket: persisted.bucket,
            adapter_kind: kind_str,
            public_read: persisted.public_read,
            read_only,
            config: redacted,
            created_at: persisted.created_at,
        },
    )
}

// -----------------------------------------------------------------------------
// Admin: Users Endpoints
// -----------------------------------------------------------------------------

pub(crate) async fn handle_users_route(
    auth_store: &AuthStore,
    current_user: &UserRecord,
    req: Request<Incoming>,
    method: Method,
    sub: &str,
) -> Response<ResponseBody> {
    if sub == "/users" {
        return match method {
            Method::GET => match auth_store.list_users() {
                Ok(users) => json_ok(StatusCode::OK, &serde_json::json!({ "users": users })),
                Err(err) => auth_err_response(err),
            },
            Method::POST => {
                let body: CreateUserRequest = match read_json_body(req).await {
                    Ok(v) => v,
                    Err(resp) => return resp,
                };
                match auth_store.create_user(&body.username, &body.password, body.role) {
                    Ok(created) => json_ok(StatusCode::CREATED, &created),
                    Err(err) => auth_err_response(err),
                }
            }
            _ => json_error(StatusCode::METHOD_NOT_ALLOWED, "method not allowed"),
        };
    }

    let Some(rest) = sub.strip_prefix("/users/") else {
        return json_error(StatusCode::NOT_FOUND, "not found");
    };

    if let Some(raw_user) = rest.strip_suffix("/password") {
        if method != Method::PATCH {
            return json_error(StatusCode::METHOD_NOT_ALLOWED, "method not allowed");
        }
        let Some(username) = percent_decode(raw_user) else {
            return json_error(StatusCode::BAD_REQUEST, "invalid username encoding");
        };
        let body: UpdatePasswordRequest = match read_json_body(req).await {
            Ok(v) => v,
            Err(resp) => return resp,
        };
        return match auth_store.update_password(&username, &body.password) {
            Ok(()) => json_ok(StatusCode::OK, &serde_json::json!({ "ok": true })),
            Err(err) => auth_err_response(err),
        };
    }

    if method == Method::DELETE {
        let Some(username) = percent_decode(rest) else {
            return json_error(StatusCode::BAD_REQUEST, "invalid username encoding");
        };
        if username == current_user.username {
            return json_error(
                StatusCode::BAD_REQUEST,
                "cannot delete the currently signed-in user",
            );
        }
        let users = match auth_store.list_users() {
            Ok(list) => list,
            Err(err) => return auth_err_response(err),
        };
        let target_is_enabled_admin = users
            .iter()
            .any(|u| u.username == username && u.role == UserRole::Admin && u.enabled);
        if target_is_enabled_admin {
            let enabled_admins = users
                .iter()
                .filter(|u| u.role == UserRole::Admin && u.enabled)
                .count();
            if enabled_admins <= 1 {
                return json_error(
                    StatusCode::CONFLICT,
                    "cannot delete the last enabled admin user",
                );
            }
        }
        return match auth_store.delete_user(&username) {
            Ok(true) => empty_status(StatusCode::NO_CONTENT),
            Ok(false) => json_error(StatusCode::NOT_FOUND, "user not found"),
            Err(err) => auth_err_response(err),
        };
    }

    json_error(StatusCode::METHOD_NOT_ALLOWED, "method not allowed")
}
