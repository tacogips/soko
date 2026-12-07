//! soko-server crate.

pub mod config;
mod gui;
mod gui_api;
mod gui_api_admin;
mod ops_adapter;
mod ops_bucket;
mod ops_multipart;
mod ops_object;
mod ops_object_read;
mod ops_object_write;
pub mod payload;
pub mod response;
pub mod server;

pub mod cli;

pub mod derivatives;
pub mod derivatives_codec;
mod fast_read;
pub mod sendfile;
pub mod tls;
