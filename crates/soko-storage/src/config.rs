use std::{collections::BTreeMap, io, path::PathBuf};

use crate::meta::ObjectMeta;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SyncMode {
    Strict,
    Barrier,
    Relaxed,
}

#[derive(Debug, Clone)]
pub struct StorageConfig {
    pub data_dir: PathBuf,
    pub sync_mode: SyncMode,
    pub inline_read_threshold: u64,
    pub cold_write_threshold: u64,
    pub packed_threshold_bytes: u64,
    pub fd_cache_size: usize,
    pub max_concurrent_reads: usize,
    pub fd_reserve: usize,
    pub buffer_pool_chunks: usize,
    pub stream_chunk_size: usize,
}

impl StorageConfig {
    #[must_use]
    pub fn new(data_dir: PathBuf) -> Self {
        Self {
            data_dir,
            sync_mode: SyncMode::Strict,
            inline_read_threshold: 262_144,
            cold_write_threshold: 0,
            packed_threshold_bytes: 0,
            fd_cache_size: 0,
            max_concurrent_reads: 256,
            fd_reserve: 128,
            buffer_pool_chunks: 256,
            stream_chunk_size: 65_536,
        }
    }
}

#[derive(Debug, thiserror::Error)]
pub enum StorageError {
    #[error("bucket already exists")]
    BucketAlreadyExists,
    #[error("bucket is not empty")]
    BucketNotEmpty,
    #[error("bucket does not exist")]
    NoSuchBucket,
    #[error("object does not exist")]
    NoSuchKey,
    #[error("multipart upload does not exist")]
    NoSuchUpload,
    #[error("invalid multipart part")]
    InvalidPart,
    #[error("invalid multipart part order")]
    InvalidPartOrder,
    #[error("multipart part is too small")]
    EntityTooSmall,
    #[error("precondition failed")]
    PreconditionFailed,
    #[error("metadata database is locked")]
    DatabaseLocked,
    #[error("unsupported in phase 1: {0}")]
    UnsupportedPhase1(&'static str),
    #[error("committed object is corrupted")]
    CorruptedObject,
    #[error("insufficient file descriptor limit")]
    InsufficientFdLimit,
    #[error("I/O error: {0}")]
    Io(#[from] io::Error),
    #[error("metadata error: {0}")]
    Metadata(String),
}

#[derive(Debug, Clone, Default)]
pub struct ListObjectsOptions {
    pub prefix: String,
    pub delimiter: Option<String>,
    pub start_after: Option<String>,
    pub continuation_token: Option<String>,
    pub max_keys: Option<usize>,
}

#[derive(Debug, Clone, Default)]
pub struct ListObjectsPage {
    pub objects: Vec<(String, ObjectMeta)>,
    pub common_prefixes: Vec<String>,
    pub next_continuation_token: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MultipartPartInput {
    pub part_number: u16,
    pub etag: String,
}

#[derive(Debug, Clone, Default)]
pub struct VerifyReport {
    pub checked_objects: u64,
}

#[derive(Debug, Clone, Default)]
pub struct GcReport {
    pub removed_files: u64,
}

pub type UserMetadata = BTreeMap<String, String>;
