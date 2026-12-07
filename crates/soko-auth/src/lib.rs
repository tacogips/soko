//! SQLite-backed authentication, session, S3 access key, and storage mount store.
#![forbid(unsafe_code)]

use std::{fmt, str::FromStr};

use serde::{Deserialize, Serialize};
use soko_s3_core::types::{BucketScope, Capabilities};

pub mod object_meta;
pub mod store;
pub use object_meta::ObjectMetaRecord;
pub use store::AuthStore;

/// Capability bitmask flag for read operations (`GetObject`, `HeadObject`, `HeadBucket`).
pub const CAP_READ: i64 = 1 << 0;
/// Capability bitmask flag for write operations (`PutObject`, `CopyObject`, `MultipartUpload`).
pub const CAP_WRITE: i64 = 1 << 1;
/// Capability bitmask flag for delete operations (`DeleteObject`).
pub const CAP_DELETE: i64 = 1 << 2;
/// Capability bitmask flag for list operations (`ListObjects`, `ListBuckets`).
pub const CAP_LIST: i64 = 1 << 3;
/// Capability bitmask flag for bucket admin operations (`CreateBucket`, `DeleteBucket`).
pub const CAP_ADMIN: i64 = 1 << 4;

/// Errors returned by [`AuthStore`] operations.
#[derive(Debug, thiserror::Error)]
pub enum AuthError {
    /// SQLite database error.
    #[error("database error: {0}")]
    Database(#[from] rusqlite::Error),
    /// Filesystem I/O error.
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
    /// JSON serialization or deserialization error.
    #[error("json error: {0}")]
    Json(#[from] serde_json::Error),
    /// Password hashing or verification failure.
    #[error("password hashing error: {0}")]
    PasswordHash(String),
    /// Random number generation error.
    #[error("random generation error: {0}")]
    Random(String),
    /// Invalid input value supplied by caller.
    #[error("invalid input: {0}")]
    InvalidInput(String),
    /// Uniqueness or state conflict (e.g. duplicate username).
    #[error("conflict: {0}")]
    Conflict(String),
    /// Requested record does not exist.
    #[error("not found: {0}")]
    NotFound(String),
    /// Internal synchronization or state error.
    #[error("internal auth store error: {0}")]
    Internal(String),
}

/// Role assigned to a GUI user account.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum UserRole {
    Admin,
    User,
}

impl UserRole {
    /// Returns the canonical lowercase string stored in SQLite.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Admin => "admin",
            Self::User => "user",
        }
    }
}

impl fmt::Display for UserRole {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl FromStr for UserRole {
    type Err = AuthError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s {
            "admin" => Ok(Self::Admin),
            "user" => Ok(Self::User),
            other => Err(AuthError::InvalidInput(format!(
                "invalid user role: {other}"
            ))),
        }
    }
}

/// Persisted GUI user record (never includes the password hash).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UserRecord {
    pub id: i64,
    pub username: String,
    pub role: UserRole,
    pub enabled: bool,
    pub created_at: i64,
    pub updated_at: i64,
}

/// Persisted GUI HTTP session record.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionRecord {
    pub token_hash: String,
    pub user_id: i64,
    pub expires_at: i64,
    pub created_at: i64,
}

/// Public summary of a persisted S3 access key (never exposes `secret_access_key`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AccessKeySummary {
    pub access_key_id: String,
    #[serde(with = "capabilities_serde")]
    pub caps: Capabilities,
    #[serde(with = "bucket_scope_serde")]
    pub scope: BucketScope,
    pub user_id: Option<i64>,
    pub description: String,
    pub enabled: bool,
    pub created_at: i64,
}

/// Newly created S3 access key including the one-time `secret_access_key`.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CreatedAccessKey {
    pub access_key_id: String,
    pub secret_access_key: String,
    #[serde(with = "capabilities_serde")]
    pub caps: Capabilities,
    #[serde(with = "bucket_scope_serde")]
    pub scope: BucketScope,
    pub user_id: Option<i64>,
    pub description: String,
    pub enabled: bool,
    pub created_at: i64,
}

impl fmt::Debug for CreatedAccessKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CreatedAccessKey")
            .field("access_key_id", &self.access_key_id)
            .field("secret_access_key", &"[REDACTED]")
            .field("caps", &self.caps)
            .field("scope", &self.scope)
            .field("user_id", &self.user_id)
            .field("description", &self.description)
            .field("enabled", &self.enabled)
            .field("created_at", &self.created_at)
            .finish()
    }
}

/// Persisted storage adapter mount record.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MountRecord {
    pub bucket: String,
    pub adapter_kind: String,
    pub config_json: String,
    pub public_read: bool,
    pub enabled: bool,
    pub created_at: i64,
    pub updated_at: i64,
}

/// Encodes [`Capabilities`] into the SQLite integer bitmask.
#[must_use]
pub const fn capabilities_to_mask(caps: Capabilities) -> i64 {
    let mut mask = 0;
    if caps.can_read {
        mask |= CAP_READ;
    }
    if caps.can_write {
        mask |= CAP_WRITE;
    }
    if caps.can_delete {
        mask |= CAP_DELETE;
    }
    if caps.can_list {
        mask |= CAP_LIST;
    }
    if caps.can_admin {
        mask |= CAP_ADMIN;
    }
    mask
}

/// Decodes a SQLite integer bitmask into [`Capabilities`].
#[must_use]
pub const fn capabilities_from_mask(mask: i64) -> Capabilities {
    Capabilities {
        can_read: (mask & CAP_READ) != 0,
        can_write: (mask & CAP_WRITE) != 0,
        can_delete: (mask & CAP_DELETE) != 0,
        can_list: (mask & CAP_LIST) != 0,
        can_admin: (mask & CAP_ADMIN) != 0,
    }
}

mod capabilities_serde {
    use serde::{Deserialize, Deserializer, Serialize, Serializer};
    use soko_s3_core::types::Capabilities;

    #[derive(Serialize, Deserialize)]
    struct CapabilitiesRepr {
        can_read: bool,
        can_write: bool,
        can_delete: bool,
        can_list: bool,
        can_admin: bool,
    }

    pub fn serialize<S: Serializer>(caps: &Capabilities, serializer: S) -> Result<S::Ok, S::Error> {
        let repr = CapabilitiesRepr {
            can_read: caps.can_read,
            can_write: caps.can_write,
            can_delete: caps.can_delete,
            can_list: caps.can_list,
            can_admin: caps.can_admin,
        };
        repr.serialize(serializer)
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<Capabilities, D::Error> {
        let repr = CapabilitiesRepr::deserialize(deserializer)?;
        Ok(Capabilities {
            can_read: repr.can_read,
            can_write: repr.can_write,
            can_delete: repr.can_delete,
            can_list: repr.can_list,
            can_admin: repr.can_admin,
        })
    }
}

mod bucket_scope_serde {
    use serde::{Deserialize, Deserializer, Serialize, Serializer};
    use soko_s3_core::types::BucketScope;

    #[derive(Serialize, Deserialize)]
    #[serde(untagged)]
    enum ScopeRepr {
        All(String),
        AllowList(Vec<String>),
    }

    pub fn serialize<S: Serializer>(scope: &BucketScope, serializer: S) -> Result<S::Ok, S::Error> {
        match scope {
            BucketScope::All => serializer.serialize_str("*"),
            BucketScope::AllowList(buckets) => buckets.serialize(serializer),
        }
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<BucketScope, D::Error> {
        match ScopeRepr::deserialize(deserializer)? {
            ScopeRepr::All(s) if s == "*" => Ok(BucketScope::All),
            ScopeRepr::All(other) => Err(serde::de::Error::custom(format!(
                "expected \"*\" or bucket list, got \"{other}\""
            ))),
            ScopeRepr::AllowList(buckets) => Ok(BucketScope::AllowList(buckets)),
        }
    }
}
