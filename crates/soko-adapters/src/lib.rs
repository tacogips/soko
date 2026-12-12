//! Storage adapters for `soko` (`LocalDirAdapter`, `SftpAdapter`, and `MountRegistry`).
//!
//! `SftpAdapter` (and the `mock_sftp` test server) require the `sftp` Cargo feature, which is
//! enabled by default. Disable default features to avoid compiling the SSH stack.

pub mod local_dir;
#[cfg(feature = "sftp")]
pub mod mock_sftp;
#[cfg(feature = "sftp")]
pub mod sftp;

use std::collections::BTreeMap;
use std::fmt;
use std::path::PathBuf;
use std::sync::{Arc, RwLock};

use async_trait::async_trait;
use bytes::Bytes;
use serde::{Deserialize, Serialize};
use thiserror::Error;

pub use local_dir::LocalDirAdapter;
#[cfg(feature = "sftp")]
pub use sftp::SftpAdapter;

/// Supported storage adapter kinds.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AdapterKind {
    LocalDir,
    Sftp,
}

impl AdapterKind {
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::LocalDir => "local_dir",
            Self::Sftp => "sftp",
        }
    }
}

impl fmt::Display for AdapterKind {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Errors returned by [`BucketAdapter`] operations.
#[derive(Debug, Error)]
pub enum AdapterError {
    #[error("object not found")]
    NotFound,
    #[error("access denied: {0}")]
    AccessDenied(String),
    #[error("mount is read-only")]
    ReadOnly,
    #[error("invalid object key: {0}")]
    InvalidKey(String),
    #[error("range not satisfiable")]
    RangeNotSatisfiable,
    #[error("connection error: {0}")]
    Connection(String),
    #[error("i/o error: {0}")]
    Io(String),
}

/// Metadata describing an object exposed by a [`BucketAdapter`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AdapterObjectMeta {
    pub key: String,
    pub size: u64,
    pub etag: String,
    pub last_modified: i64,
    pub content_type: String,
}

/// Request parameters for S3-compatible `ListObjectsV2` over a [`BucketAdapter`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AdapterListRequest {
    pub prefix: String,
    pub delimiter: Option<String>,
    pub start_after: Option<String>,
    pub continuation_token: Option<String>,
    pub max_keys: u32,
}

impl Default for AdapterListRequest {
    fn default() -> Self {
        Self {
            prefix: String::new(),
            delimiter: None,
            start_after: None,
            continuation_token: None,
            max_keys: 1000,
        }
    }
}

/// Result of an S3-compatible `ListObjectsV2` call over a [`BucketAdapter`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AdapterListResult {
    pub objects: Vec<AdapterObjectMeta>,
    pub common_prefixes: Vec<String>,
    pub is_truncated: bool,
    pub next_continuation_token: Option<String>,
}

/// Configuration for a local directory mount.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LocalDirMountConfig {
    pub root_path: PathBuf,
    #[serde(default)]
    pub read_only: bool,
}

/// Authentication method for an SFTP mount.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum SftpAuthConfig {
    PasswordEnv {
        env_var: String,
    },
    Password {
        password: String,
    },
    PrivateKey {
        private_key_path: PathBuf,
        #[serde(default)]
        passphrase_env: Option<String>,
        #[serde(default)]
        passphrase: Option<String>,
    },
    PrivateKeyEnv {
        env_var: String,
        #[serde(default)]
        passphrase_env: Option<String>,
    },
}

impl SftpAuthConfig {
    /// Returns a redacted copy with inline secrets stripped while preserving
    /// environment-variable references and private key file paths.
    #[must_use]
    pub fn redacted(&self) -> Self {
        match self {
            Self::PasswordEnv { env_var } => Self::PasswordEnv {
                env_var: env_var.clone(),
            },
            Self::Password { .. } => Self::PasswordEnv {
                env_var: "<redacted>".to_owned(),
            },
            Self::PrivateKey {
                private_key_path,
                passphrase_env,
                passphrase: _,
            } => Self::PrivateKey {
                private_key_path: private_key_path.clone(),
                passphrase_env: passphrase_env.clone(),
                passphrase: None,
            },
            Self::PrivateKeyEnv {
                env_var,
                passphrase_env,
            } => Self::PrivateKeyEnv {
                env_var: env_var.clone(),
                passphrase_env: passphrase_env.clone(),
            },
        }
    }
}

/// Host key verification policy for an SFTP mount.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(tag = "mode", rename_all = "snake_case")]
pub enum SftpHostKeyPolicy {
    Strict {
        sha256_fingerprint: String,
    },
    #[default]
    AcceptAny,
}

const fn default_sftp_port() -> u16 {
    22
}

fn default_remote_root() -> String {
    "/".to_owned()
}

/// Configuration for an SFTP mount.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SftpMountConfig {
    pub host: String,
    #[serde(default = "default_sftp_port")]
    pub port: u16,
    pub username: String,
    pub auth: SftpAuthConfig,
    #[serde(default = "default_remote_root")]
    pub remote_root: String,
    #[serde(default)]
    pub read_only: bool,
    #[serde(default)]
    pub host_key_policy: SftpHostKeyPolicy,
}

/// Backend configuration for a mounted bucket.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum MountBackendConfig {
    LocalDir(LocalDirMountConfig),
    Sftp(SftpMountConfig),
}

impl MountBackendConfig {
    #[must_use]
    pub const fn kind(&self) -> AdapterKind {
        match self {
            Self::LocalDir(_) => AdapterKind::LocalDir,
            Self::Sftp(_) => AdapterKind::Sftp,
        }
    }

    #[must_use]
    pub const fn is_read_only(&self) -> bool {
        match self {
            Self::LocalDir(cfg) => cfg.read_only,
            Self::Sftp(cfg) => cfg.read_only,
        }
    }

    /// Returns a copy of this backend configuration with inline SFTP secrets redacted.
    #[must_use]
    pub fn redacted(&self) -> Self {
        match self {
            Self::LocalDir(cfg) => Self::LocalDir(cfg.clone()),
            Self::Sftp(cfg) => Self::Sftp(SftpMountConfig {
                host: cfg.host.clone(),
                port: cfg.port,
                username: cfg.username.clone(),
                auth: cfg.auth.redacted(),
                remote_root: cfg.remote_root.clone(),
                read_only: cfg.read_only,
                host_key_policy: cfg.host_key_policy.clone(),
            }),
        }
    }
}

/// Async storage adapter contract exposed over S3 endpoints.
#[async_trait]
pub trait BucketAdapter: Send + Sync {
    fn kind(&self) -> AdapterKind;
    fn is_read_only(&self) -> bool;

    async fn head_object(&self, key: &str) -> Result<AdapterObjectMeta, AdapterError>;

    /// Reads either the full object (`range == None`) or an inclusive byte range
    /// `start..=end` (`range == Some((start, end))`).
    async fn get_object(
        &self,
        key: &str,
        range: Option<(u64, u64)>,
    ) -> Result<(AdapterObjectMeta, Bytes), AdapterError>;

    async fn put_object(
        &self,
        key: &str,
        body: Bytes,
        content_type: Option<&str>,
    ) -> Result<AdapterObjectMeta, AdapterError>;

    async fn delete_object(&self, key: &str) -> Result<(), AdapterError>;

    async fn list_objects_v2(
        &self,
        req: &AdapterListRequest,
    ) -> Result<AdapterListResult, AdapterError>;

    async fn health_check(&self) -> Result<(), AdapterError>;
}

/// A mounted bucket entry stored in [`MountRegistry`].
#[derive(Clone)]
pub struct MountedBucket {
    pub bucket: String,
    pub public_read: bool,
    pub config: MountBackendConfig,
    pub adapter: Arc<dyn BucketAdapter>,
}

/// Thread-safe in-memory registry of active storage adapter mounts.
#[derive(Clone, Default)]
pub struct MountRegistry {
    inner: Arc<RwLock<BTreeMap<String, MountedBucket>>>,
}

impl MountRegistry {
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    pub fn upsert(&self, mounted: MountedBucket) {
        let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
        guard.insert(mounted.bucket.clone(), mounted);
    }

    pub fn remove(&self, bucket: &str) -> Option<MountedBucket> {
        let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
        guard.remove(bucket)
    }

    #[must_use]
    pub fn get(&self, bucket: &str) -> Option<MountedBucket> {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        guard.get(bucket).cloned()
    }

    #[must_use]
    pub fn list(&self) -> Vec<MountedBucket> {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        guard.values().cloned().collect()
    }

    /// Returns matching mounts in name order, or `None` if the limit is exceeded.
    #[must_use]
    pub fn list_bounded<F>(&self, max_items: usize, mut predicate: F) -> Option<Vec<MountedBucket>>
    where
        F: FnMut(&str) -> bool,
    {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        let mut items = Vec::new();
        for (name, mount) in guard.iter() {
            if !predicate(name) {
                continue;
            }
            if items.len() == max_items {
                return None;
            }
            items.push(mount.clone());
        }
        Some(items)
    }

    #[must_use]
    pub fn contains(&self, bucket: &str) -> bool {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        guard.contains_key(bucket)
    }
}

/// Constructs a concrete [`BucketAdapter`] from a [`MountBackendConfig`].
pub fn build_adapter(config: &MountBackendConfig) -> Result<Arc<dyn BucketAdapter>, AdapterError> {
    match config {
        MountBackendConfig::LocalDir(cfg) => Ok(Arc::new(LocalDirAdapter::new(cfg.clone())?)),
        #[cfg(feature = "sftp")]
        MountBackendConfig::Sftp(cfg) => Ok(Arc::new(SftpAdapter::new(cfg.clone())?)),
        #[cfg(not(feature = "sftp"))]
        MountBackendConfig::Sftp(_) => Err(AdapterError::Connection(
            "sftp backend is not available: soko-adapters built without the `sftp` feature"
                .to_owned(),
        )),
    }
}

/// Validates an object key for POSIX/SFTP path-safe containment.
///
/// Rejects empty keys, leading/trailing `/`, `.` or `..` segments, NUL bytes,
/// and backslashes (`\`).
pub(crate) fn validate_key_segments(key: &str) -> Result<Vec<&str>, AdapterError> {
    if key.is_empty() {
        return Err(AdapterError::InvalidKey("key must not be empty".to_owned()));
    }
    if key.starts_with('/') || key.ends_with('/') {
        return Err(AdapterError::InvalidKey(
            "key must not start or end with '/'".to_owned(),
        ));
    }
    if key.contains('\0') {
        return Err(AdapterError::InvalidKey(
            "key must not contain NUL byte".to_owned(),
        ));
    }
    if key.contains('\\') {
        return Err(AdapterError::InvalidKey(
            "key must not contain backslash".to_owned(),
        ));
    }

    let mut segments = Vec::new();
    for segment in key.split('/') {
        if segment.is_empty() {
            return Err(AdapterError::InvalidKey(
                "key must not contain empty path segments".to_owned(),
            ));
        }
        if segment == "." || segment == ".." {
            return Err(AdapterError::InvalidKey(
                "key must not contain '.' or '..' segments".to_owned(),
            ));
        }
        segments.push(segment);
    }
    Ok(segments)
}

/// Guesses a MIME `Content-Type` from the object key's file extension.
#[must_use]
pub fn guess_content_type(key: &str) -> String {
    let ext = key
        .rsplit('/')
        .next()
        .and_then(|name| name.rsplit_once('.'))
        .map(|(_, ext)| ext.to_ascii_lowercase());

    let mime = match ext.as_deref() {
        Some("html" | "htm") => "text/html; charset=utf-8",
        Some("css") => "text/css; charset=utf-8",
        Some("js" | "mjs") => "application/javascript; charset=utf-8",
        Some("json") => "application/json",
        Some("xml") => "application/xml",
        Some("txt" | "log") => "text/plain; charset=utf-8",
        Some("md" | "markdown") => "text/markdown; charset=utf-8",
        Some("csv") => "text/csv; charset=utf-8",
        Some("yaml" | "yml") => "application/yaml",
        Some("toml") => "application/toml",
        Some("png") => "image/png",
        Some("jpg" | "jpeg") => "image/jpeg",
        Some("gif") => "image/gif",
        Some("webp") => "image/webp",
        Some("avif") => "image/avif",
        Some("svg") => "image/svg+xml",
        Some("ico") => "image/x-icon",
        Some("pdf") => "application/pdf",
        Some("wasm") => "application/wasm",
        Some("parquet") => "application/vnd.apache.parquet",
        Some("zip") => "application/zip",
        Some("gz" | "gzip") => "application/gzip",
        Some("tar") => "application/x-tar",
        Some("mp4") => "video/mp4",
        Some("webm") => "video/webm",
        Some("mp3") => "audio/mpeg",
        Some("wav") => "audio/wav",
        Some("ttf") => "font/ttf",
        Some("woff") => "font/woff",
        Some("woff2") => "font/woff2",
        _ => "application/octet-stream",
    };

    mime.to_owned()
}

enum ListEntry {
    Object(AdapterObjectMeta),
    CommonPrefix,
}

/// Applies S3 `ListObjectsV2` filtering (`prefix`, `delimiter`, `start_after`,
/// `continuation_token`, `max_keys` capped at 1000) to a list of objects.
#[must_use]
pub fn apply_list_v2_pagination(
    sorted_objects: Vec<AdapterObjectMeta>,
    req: &AdapterListRequest,
) -> AdapterListResult {
    let max_keys = req.max_keys.min(1000) as usize;
    if max_keys == 0 {
        return AdapterListResult {
            objects: Vec::new(),
            common_prefixes: Vec::new(),
            is_truncated: false,
            next_continuation_token: None,
        };
    }

    let delimiter = req.delimiter.as_deref().filter(|delim| !delim.is_empty());

    let cursor = req
        .continuation_token
        .as_deref()
        .filter(|tok| !tok.is_empty())
        .or_else(|| req.start_after.as_deref().filter(|sa| !sa.is_empty()));

    // Deduplicate and lexicographically interleave direct objects and common prefixes.
    let mut entries: BTreeMap<String, ListEntry> = BTreeMap::new();
    for obj in sorted_objects {
        if !obj.key.starts_with(&req.prefix) {
            continue;
        }
        if let Some(delim) = delimiter {
            let suffix = &obj.key[req.prefix.len()..];
            if let Some(pos) = suffix.find(delim) {
                let mut cp = String::with_capacity(req.prefix.len() + pos + delim.len());
                cp.push_str(&req.prefix);
                cp.push_str(&suffix[..pos]);
                cp.push_str(delim);
                entries.entry(cp).or_insert(ListEntry::CommonPrefix);
                continue;
            }
        }
        entries.insert(obj.key.clone(), ListEntry::Object(obj));
    }

    let mut objects = Vec::new();
    let mut common_prefixes = Vec::new();
    let mut is_truncated = false;
    let mut last_key: Option<String> = None;
    let mut count = 0usize;

    for (entry_key, entry) in entries {
        if let Some(after) = cursor
            && entry_key.as_str() <= after
        {
            continue;
        }
        if count >= max_keys {
            is_truncated = true;
            break;
        }
        last_key = Some(entry_key.clone());
        match entry {
            ListEntry::Object(meta) => objects.push(meta),
            ListEntry::CommonPrefix => common_prefixes.push(entry_key),
        }
        count += 1;
    }

    let next_continuation_token = if is_truncated { last_key } else { None };

    AdapterListResult {
        objects,
        common_prefixes,
        is_truncated,
        next_continuation_token,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn list_bounded_respects_limit_filter_and_order() {
        let registry = MountRegistry::new();
        let config = LocalDirMountConfig {
            root_path: PathBuf::from("."),
            read_only: true,
        };
        let adapter = Arc::new(LocalDirAdapter::new(config.clone()).unwrap());
        for name in ["charlie", "alpha", "bravo"] {
            registry.upsert(MountedBucket {
                bucket: name.to_owned(),
                public_read: false,
                config: MountBackendConfig::LocalDir(config.clone()),
                adapter: adapter.clone(),
            });
        }
        assert!(registry.list_bounded(2, |_| true).is_none());
        assert!(registry.list_bounded(0, |_| true).is_none());
        assert!(registry.list_bounded(0, |_| false).unwrap().is_empty());
        let names: Vec<_> = registry
            .list_bounded(2, |name| name != "bravo")
            .unwrap()
            .into_iter()
            .map(|mount| mount.bucket)
            .collect();
        assert_eq!(names, ["alpha", "charlie"]);
        assert_eq!(registry.list_bounded(3, |_| true).unwrap().len(), 3);
    }
}
