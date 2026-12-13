//! Local directory storage adapter (`LocalDirAdapter`) with POSIX path-containment
//! and symlink-rejection safeguards.

use std::fs::{self, File, Metadata, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

#[cfg(unix)]
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};

use async_trait::async_trait;
use bytes::Bytes;
use md5::{Digest as _, Md5};
use sha2::Sha256;

use crate::{
    AdapterError, AdapterKind, AdapterListRequest, AdapterListResult, AdapterObjectMeta,
    BucketAdapter, LocalDirMountConfig, apply_list_v2_pagination, guess_content_type,
    validate_key_segments,
};

const MD5_ETAG_MAX_BYTES: u64 = 4 * 1024 * 1024;
const TEMP_FILE_PREFIX: &str = ".soko-tmp-";

/// Exposes a local filesystem directory as an S3 bucket.
#[derive(Debug, Clone)]
pub struct LocalDirAdapter {
    root_path: PathBuf,
    read_only: bool,
}

impl LocalDirAdapter {
    /// Creates a new [`LocalDirAdapter`] from configuration.
    pub fn new(config: LocalDirMountConfig) -> Result<Self, AdapterError> {
        if config.root_path.as_os_str().is_empty() {
            return Err(AdapterError::InvalidKey(
                "root_path must not be empty".to_owned(),
            ));
        }
        Ok(Self {
            root_path: config.root_path,
            read_only: config.read_only,
        })
    }

    #[must_use]
    pub fn root_path(&self) -> &Path {
        &self.root_path
    }

    /// Stores the contents of the local file `src` under `key` without buffering the whole
    /// file in memory.
    ///
    /// The bytes are streamed into a sibling `.soko-tmp-*` staging file, flushed with
    /// `sync_all`, and atomically renamed into place. All key-containment and symlink
    /// guarantees of [`BucketAdapter::put_object`] apply to the destination key. `src` is a
    /// caller-chosen path outside the mount root and must resolve to a regular file.
    pub async fn put_object_from_file(
        &self,
        key: &str,
        src: &Path,
        content_type: Option<&str>,
    ) -> Result<AdapterObjectMeta, AdapterError> {
        self.put_object_from_file_with_digest(key, src, content_type)
            .await
            .map(|(meta, _)| meta)
    }

    /// Like [`Self::put_object_from_file`], additionally returning the SHA-256 and exact byte
    /// count of the bytes that were streamed from the single opened source handle (and thus
    /// stored), so a source modified while it is copied is reported truthfully.
    pub async fn put_object_from_file_with_digest(
        &self,
        key: &str,
        src: &Path,
        content_type: Option<&str>,
    ) -> Result<(AdapterObjectMeta, StreamedDigest), AdapterError> {
        if self.read_only {
            return Err(AdapterError::ReadOnly);
        }
        let root = self.root_path.clone();
        let key_owned = key.to_owned();
        let src_owned = src.to_path_buf();
        let content_type_owned = content_type.map(str::to_owned);
        tokio::task::spawn_blocking(move || {
            put_object_from_file_sync(&root, &key_owned, &src_owned, content_type_owned.as_deref())
        })
        .await
        .map_err(|err| AdapterError::Io(format!("blocking task failed: {err}")))?
    }

    /// Copies the object stored under `key` to the local file `dest` without buffering the
    /// whole object in memory.
    ///
    /// The object is opened with `O_NOFOLLOW` (same as other reads), streamed into a sibling
    /// staging file next to `dest`, flushed with `sync_all`, and atomically renamed to `dest`.
    /// The parent directory of `dest` must already exist. A missing object yields
    /// [`AdapterError::NotFound`].
    pub async fn get_object_to_file(
        &self,
        key: &str,
        dest: &Path,
    ) -> Result<AdapterObjectMeta, AdapterError> {
        let root = self.root_path.clone();
        let key_owned = key.to_owned();
        let dest_owned = dest.to_path_buf();
        tokio::task::spawn_blocking(move || get_object_to_file_sync(&root, &key_owned, &dest_owned))
            .await
            .map_err(|err| AdapterError::Io(format!("blocking task failed: {err}")))?
    }
}

#[async_trait]
impl BucketAdapter for LocalDirAdapter {
    fn kind(&self) -> AdapterKind {
        AdapterKind::LocalDir
    }

    fn is_read_only(&self) -> bool {
        self.read_only
    }

    async fn head_object(&self, key: &str) -> Result<AdapterObjectMeta, AdapterError> {
        let root = self.root_path.clone();
        let key_owned = key.to_owned();
        tokio::task::spawn_blocking(move || head_object_sync(&root, &key_owned))
            .await
            .map_err(|err| AdapterError::Io(format!("blocking task failed: {err}")))?
    }

    async fn get_object(
        &self,
        key: &str,
        range: Option<(u64, u64)>,
    ) -> Result<(AdapterObjectMeta, Bytes), AdapterError> {
        let root = self.root_path.clone();
        let key_owned = key.to_owned();
        tokio::task::spawn_blocking(move || get_object_sync(&root, &key_owned, range))
            .await
            .map_err(|err| AdapterError::Io(format!("blocking task failed: {err}")))?
    }

    async fn put_object(
        &self,
        key: &str,
        body: Bytes,
        content_type: Option<&str>,
    ) -> Result<AdapterObjectMeta, AdapterError> {
        if self.read_only {
            return Err(AdapterError::ReadOnly);
        }
        let root = self.root_path.clone();
        let key_owned = key.to_owned();
        let content_type_owned = content_type.map(str::to_owned);
        tokio::task::spawn_blocking(move || {
            put_object_sync(&root, &key_owned, &body, content_type_owned.as_deref())
        })
        .await
        .map_err(|err| AdapterError::Io(format!("blocking task failed: {err}")))?
    }

    async fn delete_object(&self, key: &str) -> Result<(), AdapterError> {
        if self.read_only {
            return Err(AdapterError::ReadOnly);
        }
        let root = self.root_path.clone();
        let key_owned = key.to_owned();
        tokio::task::spawn_blocking(move || delete_object_sync(&root, &key_owned))
            .await
            .map_err(|err| AdapterError::Io(format!("blocking task failed: {err}")))?
    }

    async fn list_objects_v2(
        &self,
        req: &AdapterListRequest,
    ) -> Result<AdapterListResult, AdapterError> {
        let root = self.root_path.clone();
        let req_owned = req.clone();
        tokio::task::spawn_blocking(move || list_objects_v2_sync(&root, &req_owned))
            .await
            .map_err(|err| AdapterError::Io(format!("blocking task failed: {err}")))?
    }

    async fn health_check(&self) -> Result<(), AdapterError> {
        let root = self.root_path.clone();
        tokio::task::spawn_blocking(move || {
            validate_root_dir(&root)?;
            fs::read_dir(&root)
                .map_err(|err| AdapterError::Io(format!("cannot read root directory: {err}")))?;
            Ok(())
        })
        .await
        .map_err(|err| AdapterError::Io(format!("blocking task failed: {err}")))?
    }
}

fn validate_root_dir(root: &Path) -> Result<(), AdapterError> {
    let meta = fs::symlink_metadata(root).map_err(|err| match err.kind() {
        io::ErrorKind::NotFound => {
            AdapterError::Io(format!("root directory does not exist: {}", root.display()))
        }
        io::ErrorKind::PermissionDenied => AdapterError::AccessDenied(err.to_string()),
        _ => AdapterError::Io(err.to_string()),
    })?;
    if meta.file_type().is_symlink() {
        return Err(AdapterError::AccessDenied(
            "root_path must not be a symlink".to_owned(),
        ));
    }
    if !meta.is_dir() {
        return Err(AdapterError::AccessDenied(
            "root_path must be a directory".to_owned(),
        ));
    }
    Ok(())
}

fn resolve_existing_file(root: &Path, segments: &[&str]) -> Result<PathBuf, AdapterError> {
    validate_root_dir(root)?;
    let mut current = root.to_path_buf();

    let (last, parents) = segments
        .split_last()
        .ok_or_else(|| AdapterError::InvalidKey("key must not be empty".to_owned()))?;

    for seg in parents {
        current.push(seg);
        let meta = fs::symlink_metadata(&current).map_err(map_lookup_io_error)?;
        if meta.file_type().is_symlink() {
            return Err(AdapterError::AccessDenied(
                "symlink path component is not allowed".to_owned(),
            ));
        }
        if !meta.is_dir() {
            return Err(AdapterError::NotFound);
        }
    }

    current.push(last);
    let meta = fs::symlink_metadata(&current).map_err(map_lookup_io_error)?;
    if meta.file_type().is_symlink() {
        return Err(AdapterError::AccessDenied(
            "symlink object is not allowed".to_owned(),
        ));
    }
    if meta.is_dir() {
        return Err(AdapterError::NotFound);
    }
    if !meta.is_file() {
        return Err(AdapterError::AccessDenied(
            "non-regular file is not allowed".to_owned(),
        ));
    }

    Ok(current)
}

fn open_regular_file_nofollow(path: &Path) -> Result<(File, Metadata), AdapterError> {
    let mut opts = OpenOptions::new();
    opts.read(true);
    #[cfg(unix)]
    opts.custom_flags(libc::O_NOFOLLOW);

    let file = opts.open(path).map_err(map_open_io_error)?;
    let meta = file
        .metadata()
        .map_err(|err| AdapterError::Io(err.to_string()))?;
    if !meta.is_file() {
        return Err(AdapterError::AccessDenied(
            "non-regular file is not allowed".to_owned(),
        ));
    }
    Ok((file, meta))
}

fn head_object_sync(root: &Path, key: &str) -> Result<AdapterObjectMeta, AdapterError> {
    let segments = validate_key_segments(key)?;
    let path = resolve_existing_file(root, &segments)?;
    let (mut file, meta) = open_regular_file_nofollow(&path)?;
    let etag = compute_etag_from_file(&mut file, &meta)?;
    Ok(build_object_meta(key, &meta, etag, None))
}

fn get_object_sync(
    root: &Path,
    key: &str,
    range: Option<(u64, u64)>,
) -> Result<(AdapterObjectMeta, Bytes), AdapterError> {
    let segments = validate_key_segments(key)?;
    let path = resolve_existing_file(root, &segments)?;
    let (mut file, meta) = open_regular_file_nofollow(&path)?;
    let size = meta.len();

    if let Some((start, end)) = range {
        if size == 0 || start > end || start >= size {
            return Err(AdapterError::RangeNotSatisfiable);
        }
        let etag = compute_etag_from_file(&mut file, &meta)?;
        let clamped_end = end.min(size - 1);
        let len_u64 = clamped_end - start + 1;
        let len = usize::try_from(len_u64)
            .map_err(|_| AdapterError::Io("range length exceeds addressable memory".to_owned()))?;
        file.seek(SeekFrom::Start(start))
            .map_err(|err| AdapterError::Io(err.to_string()))?;
        let mut buf = vec![0u8; len];
        file.read_exact(&mut buf)
            .map_err(|err| AdapterError::Io(err.to_string()))?;
        let obj_meta = build_object_meta(key, &meta, etag, None);
        return Ok((obj_meta, Bytes::from(buf)));
    }

    let capacity = usize::try_from(size).unwrap_or(0);
    let mut buf = Vec::with_capacity(capacity);
    file.read_to_end(&mut buf)
        .map_err(|err| AdapterError::Io(err.to_string()))?;
    let etag = if size <= MD5_ETAG_MAX_BYTES {
        md5_etag(&buf)
    } else {
        stat_sha256_etag(&meta)
    };
    let obj_meta = build_object_meta(key, &meta, etag, None);
    Ok((obj_meta, Bytes::from(buf)))
}

/// Verifies that an existing path component is a real directory (not a symlink).
fn validate_parent_dir_meta(meta: &Metadata) -> Result<(), AdapterError> {
    if meta.file_type().is_symlink() {
        return Err(AdapterError::AccessDenied(
            "symlink parent directory is not allowed".to_owned(),
        ));
    }
    if !meta.is_dir() {
        return Err(AdapterError::AccessDenied(
            "parent path component is not a directory".to_owned(),
        ));
    }
    Ok(())
}

/// Walks `parents` below `root`, creating missing directories one level at a time.
///
/// Concurrent creators racing on the same component are tolerated: when `create_dir` reports
/// `AlreadyExists`, the component is re-validated as a real directory.
fn ensure_parent_dirs(root: &Path, parents: &[&str]) -> Result<PathBuf, AdapterError> {
    let mut parent_dir = root.to_path_buf();
    for seg in parents {
        parent_dir.push(seg);
        match fs::symlink_metadata(&parent_dir) {
            Ok(meta) => validate_parent_dir_meta(&meta)?,
            Err(err) if err.kind() == io::ErrorKind::NotFound => {
                match fs::create_dir(&parent_dir) {
                    Ok(()) => {}
                    Err(create_err) if create_err.kind() == io::ErrorKind::AlreadyExists => {
                        let meta = fs::symlink_metadata(&parent_dir)
                            .map_err(|recheck_err| AdapterError::Io(recheck_err.to_string()))?;
                        validate_parent_dir_meta(&meta)?;
                    }
                    Err(create_err) => return Err(AdapterError::Io(create_err.to_string())),
                }
            }
            Err(err) => return Err(AdapterError::Io(err.to_string())),
        }
    }
    Ok(parent_dir)
}

/// Rejects destinations that already exist as a symlink or a non-regular file.
fn validate_put_destination(dest_path: &Path) -> Result<(), AdapterError> {
    if let Ok(existing) = fs::symlink_metadata(dest_path) {
        if existing.file_type().is_symlink() {
            return Err(AdapterError::AccessDenied(
                "cannot overwrite symlink target".to_owned(),
            ));
        }
        if !existing.is_file() {
            return Err(AdapterError::AccessDenied(
                "cannot overwrite non-regular file".to_owned(),
            ));
        }
    }
    Ok(())
}

/// Creates a new staging file (`create_new`, `O_NOFOLLOW`) named `.soko-tmp-*` inside `dir`.
fn create_staging_file(dir: &Path) -> Result<(File, PathBuf), AdapterError> {
    let tmp_path = dir.join(generate_temp_name()?);
    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    opts.custom_flags(libc::O_NOFOLLOW);
    let file = opts
        .open(&tmp_path)
        .map_err(|err| AdapterError::Io(err.to_string()))?;
    Ok((file, tmp_path))
}

/// Digest of the exact bytes streamed from a source file in one pass.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StreamedDigest {
    /// Lowercase hex SHA-256 of the streamed bytes.
    pub sha256_hex: String,
    /// Number of bytes streamed (and stored).
    pub size_bytes: u64,
}

/// Byte count, MD5 `ETag` and SHA-256 (lowercase hex) of one streamed copy.
type Copied = (u64, String, String);

/// Streams `reader` into `writer`, returning the byte count, the MD5 `ETag` and the SHA-256
/// of the data, all computed over the very bytes written.
fn copy_with_md5(reader: &mut impl Read, writer: &mut impl Write) -> io::Result<Copied> {
    let mut hasher = Md5::new();
    let mut sha = Sha256::new();
    let mut buf = vec![0u8; 64 * 1024];
    let mut total = 0u64;
    loop {
        let read = match reader.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => n,
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(err) => return Err(err),
        };
        writer.write_all(&buf[..read])?;
        hasher.update(&buf[..read]);
        sha.update(&buf[..read]);
        total += read as u64;
    }
    Ok((
        total,
        format!("\"{}\"", hex::encode(hasher.finalize())),
        hex::encode(sha.finalize()),
    ))
}

/// Streams `src` into a staging file in `staging_dir`, syncs it, and renames it to `dest_path`.
///
/// Returns the number of bytes written and the MD5 `ETag` computed while streaming. The
/// staging file is removed on any failure.
fn stream_to_staged_file(
    src: &mut impl Read,
    staging_dir: &Path,
    dest_path: &Path,
) -> Result<Copied, AdapterError> {
    let (mut tmp_file, tmp_path) = create_staging_file(staging_dir)?;
    let copy_res = copy_with_md5(src, &mut tmp_file).and_then(|copied| {
        tmp_file.sync_all()?;
        Ok(copied)
    });
    drop(tmp_file);
    let copied = match copy_res {
        Ok(copied) => copied,
        Err(err) => {
            let _ = fs::remove_file(&tmp_path);
            return Err(AdapterError::Io(err.to_string()));
        }
    };
    if let Err(err) = fs::rename(&tmp_path, dest_path) {
        let _ = fs::remove_file(&tmp_path);
        return Err(AdapterError::Io(err.to_string()));
    }
    Ok(copied)
}

/// Picks the `ETag` for a freshly written file: MD5 for small files, stat-derived otherwise.
fn etag_for_written(size: u64, md5_etag: String, meta: &Metadata) -> String {
    if size <= MD5_ETAG_MAX_BYTES {
        md5_etag
    } else {
        stat_sha256_etag(meta)
    }
}

fn put_object_from_file_sync(
    root: &Path,
    key: &str,
    src: &Path,
    content_type: Option<&str>,
) -> Result<(AdapterObjectMeta, StreamedDigest), AdapterError> {
    let segments = validate_key_segments(key)?;
    validate_root_dir(root)?;

    let (file_name, parents) = segments
        .split_last()
        .ok_or_else(|| AdapterError::InvalidKey("key must not be empty".to_owned()))?;

    let mut src_file = File::open(src)
        .map_err(|err| AdapterError::Io(format!("cannot open source file: {err}")))?;
    let src_meta = src_file
        .metadata()
        .map_err(|err| AdapterError::Io(err.to_string()))?;
    if !src_meta.is_file() {
        return Err(AdapterError::Io(
            "source path is not a regular file".to_owned(),
        ));
    }

    let parent_dir = ensure_parent_dirs(root, parents)?;
    let dest_path = parent_dir.join(file_name);
    validate_put_destination(&dest_path)?;

    let (size, md5, sha256_hex) = stream_to_staged_file(&mut src_file, &parent_dir, &dest_path)?;
    let meta = fs::symlink_metadata(&dest_path).map_err(|err| AdapterError::Io(err.to_string()))?;
    let etag = etag_for_written(size, md5, &meta);
    Ok((
        build_object_meta(key, &meta, etag, content_type),
        StreamedDigest {
            sha256_hex,
            size_bytes: size,
        },
    ))
}

fn get_object_to_file_sync(
    root: &Path,
    key: &str,
    dest: &Path,
) -> Result<AdapterObjectMeta, AdapterError> {
    let segments = validate_key_segments(key)?;
    let path = resolve_existing_file(root, &segments)?;
    let (mut file, src_meta) = open_regular_file_nofollow(&path)?;

    let staging_dir = match dest.parent() {
        Some(parent) if !parent.as_os_str().is_empty() => parent,
        _ => Path::new("."),
    };
    if dest.file_name().is_none() {
        return Err(AdapterError::Io(
            "destination path must name a file".to_owned(),
        ));
    }

    let (size, md5, _sha256) = stream_to_staged_file(&mut file, staging_dir, dest)?;
    // Report the stored object's identity (inode/mtime for large objects), not the copy's,
    // so the ETag matches what `head_object` returns for the same key.
    let etag = etag_for_written(size, md5, &src_meta);
    Ok(build_object_meta(key, &src_meta, etag, None))
}

fn put_object_sync(
    root: &Path,
    key: &str,
    body: &[u8],
    content_type: Option<&str>,
) -> Result<AdapterObjectMeta, AdapterError> {
    let segments = validate_key_segments(key)?;
    validate_root_dir(root)?;

    let (file_name, parents) = segments
        .split_last()
        .ok_or_else(|| AdapterError::InvalidKey("key must not be empty".to_owned()))?;

    let parent_dir = ensure_parent_dirs(root, parents)?;
    let dest_path = parent_dir.join(file_name);
    validate_put_destination(&dest_path)?;

    let (mut tmp_file, tmp_path) = create_staging_file(&parent_dir)?;

    let write_res = (|| -> io::Result<()> {
        tmp_file.write_all(body)?;
        tmp_file.sync_all()?;
        Ok(())
    })();

    if let Err(err) = write_res {
        drop(tmp_file);
        let _ = fs::remove_file(&tmp_path);
        return Err(AdapterError::Io(err.to_string()));
    }
    drop(tmp_file);

    if let Err(err) = fs::rename(&tmp_path, &dest_path) {
        let _ = fs::remove_file(&tmp_path);
        return Err(AdapterError::Io(err.to_string()));
    }

    let meta = fs::symlink_metadata(&dest_path).map_err(|err| AdapterError::Io(err.to_string()))?;
    let etag = if (body.len() as u64) <= MD5_ETAG_MAX_BYTES {
        md5_etag(body)
    } else {
        stat_sha256_etag(&meta)
    };

    Ok(build_object_meta(key, &meta, etag, content_type))
}

fn delete_object_sync(root: &Path, key: &str) -> Result<(), AdapterError> {
    let segments = validate_key_segments(key)?;
    let path = resolve_existing_file(root, &segments)?;
    fs::remove_file(&path).map_err(map_lookup_io_error)
}

fn list_objects_v2_sync(
    root: &Path,
    req: &AdapterListRequest,
) -> Result<AdapterListResult, AdapterError> {
    validate_root_dir(root)?;
    let mut objects = Vec::new();
    walk_dir_recursive(root, "", &req.prefix, &mut objects)?;
    objects.sort_by(|a, b| a.key.cmp(&b.key));
    Ok(apply_list_v2_pagination(objects, req))
}

fn walk_dir_recursive(
    dir: &Path,
    rel_prefix: &str,
    filter_prefix: &str,
    out: &mut Vec<AdapterObjectMeta>,
) -> Result<(), AdapterError> {
    let entries = fs::read_dir(dir).map_err(|err| AdapterError::Io(err.to_string()))?;
    for entry_res in entries {
        let entry = match entry_res {
            Ok(e) => e,
            Err(_) => continue,
        };
        let file_name_os = entry.file_name();
        let Some(file_name) = file_name_os.to_str() else {
            continue;
        };
        if file_name.starts_with(TEMP_FILE_PREFIX) {
            continue;
        }

        let entry_path = entry.path();
        let Ok(meta) = fs::symlink_metadata(&entry_path) else {
            continue;
        };
        if meta.file_type().is_symlink() {
            continue;
        }

        let key = if rel_prefix.is_empty() {
            file_name.to_owned()
        } else {
            format!("{rel_prefix}/{file_name}")
        };

        if meta.is_dir() {
            let dir_key_prefix = format!("{key}/");
            if !filter_prefix.is_empty()
                && !dir_key_prefix.starts_with(filter_prefix)
                && !filter_prefix.starts_with(&dir_key_prefix)
            {
                continue;
            }
            walk_dir_recursive(&entry_path, &key, filter_prefix, out)?;
        } else if meta.is_file() {
            if !key.starts_with(filter_prefix) {
                continue;
            }
            if let Ok((mut file, opened_meta)) = open_regular_file_nofollow(&entry_path)
                && let Ok(etag) = compute_etag_from_file(&mut file, &opened_meta)
            {
                out.push(build_object_meta(&key, &opened_meta, etag, None));
            }
        }
    }
    Ok(())
}

fn compute_etag_from_file(file: &mut File, meta: &Metadata) -> Result<String, AdapterError> {
    if meta.len() > MD5_ETAG_MAX_BYTES {
        return Ok(stat_sha256_etag(meta));
    }
    file.seek(SeekFrom::Start(0))
        .map_err(|err| AdapterError::Io(err.to_string()))?;
    let mut hasher = Md5::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let read = file
            .read(&mut buf)
            .map_err(|err| AdapterError::Io(err.to_string()))?;
        if read == 0 {
            break;
        }
        hasher.update(&buf[..read]);
    }
    Ok(format!("\"{}\"", hex::encode(hasher.finalize())))
}

fn md5_etag(data: &[u8]) -> String {
    let digest = Md5::digest(data);
    format!("\"{}\"", hex::encode(digest))
}

fn stat_sha256_etag(meta: &Metadata) -> String {
    #[cfg(unix)]
    let ino = meta.ino();
    #[cfg(not(unix))]
    let ino: u64 = 0;

    let size = meta.len();
    let mtime_ns = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map_or(0u128, |d| d.as_nanos());

    let mut hasher = Sha256::new();
    hasher.update(format!("{ino}:{size}:{mtime_ns}").as_bytes());
    let hex_str = hex::encode(hasher.finalize());
    format!("\"{}\"", &hex_str[..32])
}

fn build_object_meta(
    key: &str,
    meta: &Metadata,
    etag: String,
    explicit_content_type: Option<&str>,
) -> AdapterObjectMeta {
    let last_modified = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .and_then(|d| i64::try_from(d.as_secs()).ok())
        .unwrap_or(0);
    let content_type = explicit_content_type
        .map(str::to_owned)
        .unwrap_or_else(|| guess_content_type(key));
    AdapterObjectMeta {
        key: key.to_owned(),
        size: meta.len(),
        etag,
        last_modified,
        content_type,
    }
}

fn generate_temp_name() -> Result<String, AdapterError> {
    let mut bytes = [0u8; 8];
    getrandom::fill(&mut bytes)
        .map_err(|err| AdapterError::Io(format!("failed to generate temp suffix: {err}")))?;
    Ok(format!("{TEMP_FILE_PREFIX}{}", hex::encode(bytes)))
}

fn map_lookup_io_error(err: io::Error) -> AdapterError {
    match err.kind() {
        io::ErrorKind::NotFound => AdapterError::NotFound,
        io::ErrorKind::PermissionDenied => AdapterError::AccessDenied(err.to_string()),
        _ => AdapterError::Io(err.to_string()),
    }
}

fn map_open_io_error(err: io::Error) -> AdapterError {
    #[cfg(unix)]
    if err.raw_os_error() == Some(libc::ELOOP) {
        return AdapterError::AccessDenied("symlink rejected by O_NOFOLLOW".to_owned());
    }
    map_lookup_io_error(err)
}
