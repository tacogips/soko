use std::{collections::BTreeMap, io, path::PathBuf};

use crate::meta::ObjectMeta;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SyncMode {
    Strict,
    Barrier,
    Relaxed,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum ReadHintPolicy {
    #[default]
    Auto,
    Sequential,
    Random,
    Off,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum IoEngineMode {
    #[default]
    Auto,
    Pread,
    IoUring,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ActiveReadBackend {
    Pread,
    IoUring,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct TailCacheStats {
    pub hits: u64,
    pub misses: u64,
    pub bypasses: u64,
    pub entry_count: u64,
    pub accounted_bytes: u64,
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
    pub segment_max_bytes: u64,
    pub compact_min_dead_ratio: f64,
    pub fd_wait_timeout_ms: u64,
    pub max_write_maintenance_fds: Option<usize>,
    pub derivatives_enabled: bool,
    pub tail_cache_bytes: u64,
    pub tail_cache_max_slice: u64,
    pub read_hint: ReadHintPolicy,
    pub io_engine: IoEngineMode,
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
            segment_max_bytes: 268_435_456,
            compact_min_dead_ratio: 0.5,
            fd_wait_timeout_ms: 5_000,
            max_write_maintenance_fds: None,
            derivatives_enabled: false,
            tail_cache_bytes: 0,
            tail_cache_max_slice: 262_144,
            read_hint: ReadHintPolicy::Auto,
            io_engine: IoEngineMode::Auto,
        }
    }
}

#[derive(Debug, thiserror::Error)]
pub enum StorageError {
    #[error("bucket instance changed concurrently")]
    BucketInstanceChanged,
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
    #[error("unsupported io engine: {0}")]
    UnsupportedIoEngine(String),
    #[error("committed object is corrupted")]
    CorruptedObject,
    #[error("insufficient file descriptor limit")]
    InsufficientFdLimit,
    #[error("resource temporarily unavailable")]
    SlowDown,
    #[error("repair required: {0}")]
    RepairRequired(String),
    #[error("invalid argument: {0}")]
    InvalidArgument(String),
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
    pub checked_segments: u64,
    pub checked_packed_objects: u64,
}

#[derive(Debug, Clone, Default)]
pub struct GcReport {
    pub removed_files: u64,
}

pub type UserMetadata = BTreeMap<String, String>;

#[derive(Debug, Clone)]
pub struct CompactOptions {
    pub min_dead_ratio: f64,
    pub force: bool,
    pub seal_active: bool,
}
impl Default for CompactOptions {
    fn default() -> Self {
        Self {
            min_dead_ratio: 0.5,
            force: false,
            seal_active: false,
        }
    }
}
#[derive(Debug, Clone, Default)]
pub struct CompactReport {
    pub segments_compacted: u64,
    pub objects_relocated: u64,
    pub bytes_reclaimed: u64,
    pub segments_retired: u64,
}
