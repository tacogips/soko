//! soko-storage crate.

pub mod config;
pub mod engine;
pub mod fd;
pub mod io_ops;
pub mod lease;
pub mod meta;
pub mod platform;

pub use config::{
    GcReport, ListObjectsOptions, ListObjectsPage, MultipartPartInput, StorageConfig, StorageError,
    SyncMode, VerifyReport,
};
pub use engine::{MultipartCommitHook, NoopMultipartCommitHook, StorageEngine};
pub use fd::{FdBudget, FdProvider, PinnedBlobFd};
pub use io_ops::{ReadDispatch, StagedBlob, StagedBlobWriter, choose_read_dispatch};
pub use lease::PinnedObject;
pub use meta::{BucketMeta, ObjectLocation, ObjectMeta, PartMeta};
pub use platform::{NativePlatformIo, PlatformIo};

mod maintenance;
mod multipart;
mod operations;
