//! soko-storage crate.

pub mod compaction;
pub mod config;
pub mod engine;
pub mod fd;
pub mod io_ops;
pub mod lease;
pub mod meta;
pub mod packed;
pub mod platform;
pub mod read_backend;
pub mod tail_cache;

pub use config::{
    ActiveReadBackend, CompactOptions, CompactReport, GcReport, IoEngineMode, ListObjectsOptions,
    ListObjectsPage, MultipartPartInput, ReadHintPolicy, StorageConfig, StorageError, SyncMode,
    TailCacheStats, VerifyReport,
};
pub use engine::{
    BucketReadSnapshot, DerivedPublishPolicy, MultipartCommitHook, NoopMultipartCommitHook,
    OpenedReader, StorageEngine,
};
pub use fd::{
    CachedFd, FdBudget, FdPermit, FdProvider, PinnedBlobFd, WriteMaintenancePermit,
    WriteMaintenancePool,
};
pub use io_ops::{ReadDispatch, StagedBlob, StagedBlobWriter, choose_read_dispatch};
pub use lease::{FileKey, PinnedObject};
pub use meta::{BucketMeta, DerivedSource, ObjectLocation, ObjectMeta, PartMeta, SegmentState};
pub use platform::{EffectiveReadHint, NativePlatformIo, PlatformIo, classify_read_hint};
pub use read_backend::{
    OwnedReadBatch, OwnedReadBuf, OwnedReadFd, OwnedReadSlice, PreadBackend, ReadBackend,
};
pub use tail_cache::{ReservedSlice, TailCacheKey, TailSliceCache};

mod maintenance;
mod multipart;
mod operations;
mod read_backend_slot;
mod read_ops;
