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

pub use config::{
    CompactOptions, CompactReport, GcReport, ListObjectsOptions, ListObjectsPage,
    MultipartPartInput, StorageConfig, StorageError, SyncMode, VerifyReport,
};
pub use engine::{
    DerivedPublishPolicy, MultipartCommitHook, NoopMultipartCommitHook, OpenedReader, StorageEngine,
};
pub use fd::{
    CachedFd, FdBudget, FdPermit, FdProvider, PinnedBlobFd, WriteMaintenancePermit,
    WriteMaintenancePool,
};
pub use io_ops::{ReadDispatch, StagedBlob, StagedBlobWriter, choose_read_dispatch};
pub use lease::{FileKey, PinnedObject};
pub use meta::{BucketMeta, DerivedSource, ObjectLocation, ObjectMeta, PartMeta, SegmentState};
pub use platform::{NativePlatformIo, PlatformIo};

mod maintenance;
mod multipart;
mod operations;
