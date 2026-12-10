//! soko-s3-core crate.
#![forbid(unsafe_code)]

pub mod auth;
pub mod conditional;
pub mod graphql;
pub mod protocol;
pub mod range;
pub mod range_plan;
pub mod sigv4;
pub mod types;
pub mod xml;
mod xml_tree;
pub use protocol::{GetObjectInput, GetObjectMeta, PresignInput, S3Protocol};
