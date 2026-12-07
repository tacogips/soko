//! Per-object metadata persistence in SQLite for storage adapter buckets.

use std::collections::BTreeMap;

use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};

use crate::{AuthError, AuthStore};

pub(crate) const OBJECT_META_SCHEMA_SQL: &str = r#"
CREATE TABLE IF NOT EXISTS object_meta (
    bucket TEXT NOT NULL,
    key TEXT NOT NULL,
    content_type TEXT,
    user_meta_json TEXT NOT NULL DEFAULT '{}',
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (bucket, key)
);
"#;

/// Persisted per-object `Content-Type` and `x-amz-meta-*` attributes for adapter buckets.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ObjectMetaRecord {
    pub bucket: String,
    pub key: String,
    pub content_type: Option<String>,
    pub user_meta: BTreeMap<String, String>,
    pub updated_at: i64,
}

impl AuthStore {
    /// Inserts or replaces custom `Content-Type` and `x-amz-meta-*` metadata for `(bucket, key)`.
    pub fn put_object_meta(
        &self,
        bucket: &str,
        key: &str,
        content_type: Option<&str>,
        user_meta: &BTreeMap<String, String>,
    ) -> Result<ObjectMetaRecord, AuthError> {
        let user_meta_json = serde_json::to_string(user_meta)?;
        let now = crate::store::now_unix_secs();

        let conn = self.lock_conn()?;
        conn.execute(
            "INSERT INTO object_meta (bucket, key, content_type, user_meta_json, updated_at)
             VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(bucket, key) DO UPDATE SET
                content_type = excluded.content_type,
                user_meta_json = excluded.user_meta_json,
                updated_at = excluded.updated_at",
            params![bucket, key, content_type, user_meta_json, now],
        )?;

        Ok(ObjectMetaRecord {
            bucket: bucket.to_owned(),
            key: key.to_owned(),
            content_type: content_type.map(str::to_owned),
            user_meta: user_meta.clone(),
            updated_at: now,
        })
    }

    /// Retrieves persisted custom metadata for `(bucket, key)`, if present.
    pub fn get_object_meta(
        &self,
        bucket: &str,
        key: &str,
    ) -> Result<Option<ObjectMetaRecord>, AuthError> {
        let conn = self.lock_conn()?;
        let row = conn
            .query_row(
                "SELECT bucket, key, content_type, user_meta_json, updated_at
                 FROM object_meta
                 WHERE bucket = ?1 AND key = ?2",
                params![bucket, key],
                |row| {
                    Ok((
                        row.get::<_, String>(0)?,
                        row.get::<_, String>(1)?,
                        row.get::<_, Option<String>>(2)?,
                        row.get::<_, String>(3)?,
                        row.get::<_, i64>(4)?,
                    ))
                },
            )
            .optional()?;

        let Some((bucket, key, content_type, user_meta_json, updated_at)) = row else {
            return Ok(None);
        };
        let user_meta: BTreeMap<String, String> = serde_json::from_str(&user_meta_json)?;
        Ok(Some(ObjectMetaRecord {
            bucket,
            key,
            content_type,
            user_meta,
            updated_at,
        }))
    }

    /// Deletes persisted custom metadata for `(bucket, key)`. Returns `true` if a row was removed.
    pub fn delete_object_meta(&self, bucket: &str, key: &str) -> Result<bool, AuthError> {
        let conn = self.lock_conn()?;
        let deleted = conn.execute(
            "DELETE FROM object_meta WHERE bucket = ?1 AND key = ?2",
            params![bucket, key],
        )?;
        Ok(deleted > 0)
    }

    /// Deletes all persisted custom metadata rows for `bucket`. Returns the number of rows removed.
    pub fn delete_bucket_object_meta(&self, bucket: &str) -> Result<usize, AuthError> {
        let conn = self.lock_conn()?;
        let deleted = conn.execute("DELETE FROM object_meta WHERE bucket = ?1", params![bucket])?;
        Ok(deleted)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn put_get_overwrite_and_delete_object_meta() {
        let dir = tempdir().expect("tempdir");
        let store = AuthStore::open(&dir.path().join("auth.db")).expect("open");

        assert!(
            store
                .get_object_meta("photos", "cat.jpg")
                .expect("get missing")
                .is_none()
        );

        let mut meta = BTreeMap::new();
        meta.insert("author".to_owned(), "alice".to_owned());
        meta.insert("camera".to_owned(), "fuji".to_owned());

        let saved = store
            .put_object_meta("photos", "cat.jpg", Some("image/jpeg"), &meta)
            .expect("put");
        assert_eq!(saved.content_type.as_deref(), Some("image/jpeg"));
        assert_eq!(saved.user_meta, meta);

        let loaded = store
            .get_object_meta("photos", "cat.jpg")
            .expect("get")
            .expect("present");
        assert_eq!(loaded.content_type.as_deref(), Some("image/jpeg"));
        assert_eq!(loaded.user_meta, meta);

        // Overwrite with updated metadata.
        let mut updated = BTreeMap::new();
        updated.insert("author".to_owned(), "bob".to_owned());
        store
            .put_object_meta("photos", "cat.jpg", Some("image/webp"), &updated)
            .expect("overwrite");
        let loaded = store
            .get_object_meta("photos", "cat.jpg")
            .expect("get updated")
            .expect("present");
        assert_eq!(loaded.content_type.as_deref(), Some("image/webp"));
        assert_eq!(loaded.user_meta, updated);

        // Second key in same bucket and a key in another bucket.
        store
            .put_object_meta("photos", "dog.jpg", None, &BTreeMap::new())
            .expect("put second");
        store
            .put_object_meta("docs", "readme.md", Some("text/markdown"), &BTreeMap::new())
            .expect("put other bucket");

        assert!(store.delete_object_meta("photos", "cat.jpg").expect("del"));
        assert!(
            !store
                .delete_object_meta("photos", "cat.jpg")
                .expect("del again")
        );
        assert!(
            store
                .get_object_meta("photos", "cat.jpg")
                .expect("get after del")
                .is_none()
        );

        let removed = store
            .delete_bucket_object_meta("photos")
            .expect("del bucket");
        assert_eq!(removed, 1);
        assert!(
            store
                .get_object_meta("photos", "dog.jpg")
                .expect("get after bucket del")
                .is_none()
        );
        assert!(
            store
                .get_object_meta("docs", "readme.md")
                .expect("other bucket intact")
                .is_some()
        );
    }
}
