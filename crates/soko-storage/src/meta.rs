use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum ObjectLocation {
    Blob {
        blob_id: [u8; 16],
    },
    Packed {
        segment_id: u32,
        offset: u64,
        length: u64,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DerivedSource {
    pub src_bucket: String,
    pub src_bucket_id: [u8; 16],
    pub src_key: String,
    pub src_generation: u64,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub enum SegmentState {
    #[default]
    Active,
    Sealed,
    Retired,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ObjectMeta {
    pub generation: u64,
    pub location: ObjectLocation,
    pub size: u64,
    pub etag: String,
    pub last_modified: i64,
    pub content_type: String,
    pub user_meta: BTreeMap<String, String>,
    #[serde(default)]
    pub derived_source: Option<DerivedSource>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BucketMeta {
    pub created_at: i64,
    pub public_read: bool,
    #[serde(default)]
    pub bucket_id: [u8; 16],
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SegmentMeta {
    pub committed_len: u64,
    pub live_bytes: u64,
    #[serde(default)]
    pub state: SegmentState,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum MultipartState {
    Active,
    Completing,
    Completed { etag: String },
    Aborted,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PartMeta {
    pub part_number: u16,
    pub etag: String,
    pub size: u64,
    pub tmp_name: String,
    pub raw_md5: [u8; 16],
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MultipartMeta {
    pub bucket: String,
    pub key: String,
    pub state: MultipartState,
    pub content_type: String,
    pub user_meta: BTreeMap<String, String>,
    pub parts: BTreeMap<u16, PartMeta>,
    pub completed_object: Option<ObjectMeta>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum GarbageEntry {
    Location(ObjectLocation),
    Temporary(String),
}

#[must_use]
pub fn blob_id_hex(blob_id: [u8; 16]) -> String {
    hex::encode(blob_id)
}

pub const BUCKETS: redb::TableDefinition<&str, &[u8]> = redb::TableDefinition::new("buckets");
pub const OBJECTS: redb::TableDefinition<(&str, &str), &[u8]> =
    redb::TableDefinition::new("objects");
pub const SEGMENTS: redb::TableDefinition<u32, &[u8]> = redb::TableDefinition::new("segments");
pub const MULTIPART: redb::TableDefinition<&str, &[u8]> = redb::TableDefinition::new("multipart");
pub const GC_QUEUE: redb::TableDefinition<u64, &[u8]> = redb::TableDefinition::new("gc_queue");
pub const META_SEQ: redb::TableDefinition<&str, u64> = redb::TableDefinition::new("meta_seq");

pub fn encode<T: Serialize>(value: &T) -> Result<Vec<u8>, crate::config::StorageError> {
    let mut bytes = Vec::new();
    ciborium::into_writer(value, &mut bytes)
        .map_err(|error| crate::config::StorageError::Metadata(error.to_string()))?;
    Ok(bytes)
}

pub fn decode<T: serde::de::DeserializeOwned>(
    bytes: &[u8],
) -> Result<T, crate::config::StorageError> {
    ciborium::from_reader(bytes)
        .map_err(|error| crate::config::StorageError::Metadata(error.to_string()))
}

pub fn new_bucket_id() -> Result<[u8; 16], crate::config::StorageError> {
    loop {
        let mut id = [0; 16];
        getrandom::fill(&mut id)
            .map_err(|error| crate::config::StorageError::Metadata(error.to_string()))?;
        if id != [0; 16] {
            return Ok(id);
        }
    }
}
