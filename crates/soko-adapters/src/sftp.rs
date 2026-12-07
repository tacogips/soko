//! Pure-Rust async SFTP storage adapter (`SftpAdapter`) built on `russh` and `russh-sftp`.

use std::io::SeekFrom;
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

use async_trait::async_trait;
use bytes::Bytes;
use russh::keys::{
    HashAlg, PrivateKey, PrivateKeyWithHashAlg, PublicKeyOrCertificate, decode_secret_key,
    load_secret_key,
};
use russh_sftp::client::SftpSession;
use russh_sftp::client::error::Error as SftpError;
use russh_sftp::protocol::{FileAttributes, StatusCode};
use sha2::{Digest as _, Sha256};
use tokio::io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt};

use crate::{
    AdapterError, AdapterKind, AdapterListRequest, AdapterListResult, AdapterObjectMeta,
    BucketAdapter, SftpAuthConfig, SftpHostKeyPolicy, SftpMountConfig, apply_list_v2_pagination,
    guess_content_type, validate_key_segments,
};

/// Exposes a remote SFTP directory tree as an S3 bucket.
#[derive(Debug, Clone)]
pub struct SftpAdapter {
    config: SftpMountConfig,
    normalized_root: String,
}

impl SftpAdapter {
    /// Creates a new [`SftpAdapter`] after validating the configured `remote_root`.
    pub fn new(config: SftpMountConfig) -> Result<Self, AdapterError> {
        if config.host.trim().is_empty() {
            return Err(AdapterError::Connection(
                "SFTP host must not be empty".to_owned(),
            ));
        }
        if config.username.trim().is_empty() {
            return Err(AdapterError::AccessDenied(
                "SFTP username must not be empty".to_owned(),
            ));
        }
        let normalized_root = normalize_remote_root(&config.remote_root)?;
        Ok(Self {
            config,
            normalized_root,
        })
    }

    #[must_use]
    pub fn remote_root(&self) -> &str {
        &self.normalized_root
    }

    fn remote_path_for_key(&self, key: &str) -> Result<String, AdapterError> {
        let segments = validate_key_segments(key)?;
        Ok(join_remote_path(&self.normalized_root, &segments))
    }

    async fn connect(
        &self,
    ) -> Result<(russh::client::Handle<SftpClientHandler>, SftpSession), AdapterError> {
        let credential = resolve_sftp_credential(&self.config.auth)?;
        let ssh_config = Arc::new(russh::client::Config::default());
        let handler = SftpClientHandler {
            host_key_policy: self.config.host_key_policy.clone(),
        };
        let mut handle = russh::client::connect(
            ssh_config,
            (self.config.host.as_str(), self.config.port),
            handler,
        )
        .await
        .map_err(|err| AdapterError::Connection(format!("SSH connect failed: {err}")))?;

        let auth_result = match credential {
            ResolvedSftpCredential::Password(password) => handle
                .authenticate_password(&self.config.username, password)
                .await
                .map_err(|err| {
                    AdapterError::Connection(format!("SSH password auth error: {err}"))
                })?,
            ResolvedSftpCredential::PrivateKey(key) => {
                authenticate_with_private_key(&mut handle, &self.config.username, key).await?
            }
        };

        if !auth_result.success() {
            return Err(AdapterError::AccessDenied(
                "SSH authentication rejected".to_owned(),
            ));
        }

        let channel = handle
            .channel_open_session()
            .await
            .map_err(|err| AdapterError::Connection(format!("open SSH channel failed: {err}")))?;
        channel
            .request_subsystem(true, "sftp")
            .await
            .map_err(|err| {
                AdapterError::Connection(format!("request sftp subsystem failed: {err}"))
            })?;

        let sftp = SftpSession::new(channel.into_stream())
            .await
            .map_err(|err| AdapterError::Connection(format!("init SFTP session failed: {err}")))?;

        Ok((handle, sftp))
    }
}

enum ResolvedSftpCredential {
    Password(String),
    PrivateKey(Arc<PrivateKey>),
}

fn resolve_non_empty_env(env_var: &str, label: &str) -> Result<String, AdapterError> {
    let trimmed_name = env_var.trim();
    if trimmed_name.is_empty() {
        return Err(AdapterError::Connection(format!(
            "SFTP {label} environment variable name must not be empty"
        )));
    }
    match std::env::var(trimmed_name) {
        Ok(value) if !value.is_empty() => Ok(value),
        Ok(_) => Err(AdapterError::Connection(format!(
            "SFTP {label} environment variable '{trimmed_name}' is empty"
        ))),
        Err(_) => Err(AdapterError::Connection(format!(
            "SFTP {label} environment variable '{trimmed_name}' is not set"
        ))),
    }
}

fn resolve_sftp_credential(auth: &SftpAuthConfig) -> Result<ResolvedSftpCredential, AdapterError> {
    match auth {
        SftpAuthConfig::PasswordEnv { env_var } => {
            let password = resolve_non_empty_env(env_var, "password")?;
            Ok(ResolvedSftpCredential::Password(password))
        }
        SftpAuthConfig::Password { password } => {
            Ok(ResolvedSftpCredential::Password(password.clone()))
        }
        SftpAuthConfig::PrivateKey {
            private_key_path,
            passphrase_env,
            passphrase,
        } => {
            let resolved_passphrase = match passphrase_env {
                Some(env_var) => Some(resolve_non_empty_env(env_var, "private key passphrase")?),
                None => passphrase.clone(),
            };
            let key = load_secret_key(private_key_path, resolved_passphrase.as_deref()).map_err(
                |err| AdapterError::AccessDenied(format!("failed to load SSH private key: {err}")),
            )?;
            Ok(ResolvedSftpCredential::PrivateKey(Arc::new(key)))
        }
        SftpAuthConfig::PrivateKeyEnv {
            env_var,
            passphrase_env,
        } => {
            let pem = resolve_non_empty_env(env_var, "private key")?;
            let resolved_passphrase = match passphrase_env {
                Some(pass_var) => Some(resolve_non_empty_env(pass_var, "private key passphrase")?),
                None => None,
            };
            let key = decode_secret_key(&pem, resolved_passphrase.as_deref()).map_err(|err| {
                AdapterError::AccessDenied(format!(
                    "failed to decode SSH private key from environment: {err}"
                ))
            })?;
            Ok(ResolvedSftpCredential::PrivateKey(Arc::new(key)))
        }
    }
}

async fn authenticate_with_private_key(
    handle: &mut russh::client::Handle<SftpClientHandler>,
    username: &str,
    key: Arc<PrivateKey>,
) -> Result<russh::client::AuthResult, AdapterError> {
    let hash_alg = if key.algorithm().is_rsa() {
        handle
            .best_supported_rsa_hash()
            .await
            .map_err(|err| AdapterError::Connection(err.to_string()))?
            .flatten()
    } else {
        None
    };
    let key_with_alg = PrivateKeyWithHashAlg::new(key, hash_alg);
    handle
        .authenticate_publickey(username, key_with_alg)
        .await
        .map_err(|err| AdapterError::Connection(format!("SSH publickey auth error: {err}")))
}

struct SftpClientHandler {
    host_key_policy: SftpHostKeyPolicy,
}

impl russh::client::Handler for SftpClientHandler {
    type Error = russh::Error;

    async fn check_server_key(
        &mut self,
        server_public_key: &PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        match &self.host_key_policy {
            SftpHostKeyPolicy::AcceptAny => Ok(true),
            SftpHostKeyPolicy::Strict { sha256_fingerprint } => {
                let actual = server_public_key
                    .public_key()
                    .fingerprint(HashAlg::Sha256)
                    .to_string();
                let expected = sha256_fingerprint.trim();
                let actual_bare = actual.strip_prefix("SHA256:").unwrap_or(&actual);
                let expected_bare = expected.strip_prefix("SHA256:").unwrap_or(expected);
                Ok(actual_bare == expected_bare)
            }
        }
    }
}

#[async_trait]
impl BucketAdapter for SftpAdapter {
    fn kind(&self) -> AdapterKind {
        AdapterKind::Sftp
    }

    fn is_read_only(&self) -> bool {
        self.config.read_only
    }

    async fn head_object(&self, key: &str) -> Result<AdapterObjectMeta, AdapterError> {
        let remote_path = self.remote_path_for_key(key)?;
        let (_handle, sftp) = self.connect().await?;
        let attrs = sftp
            .symlink_metadata(&remote_path)
            .await
            .map_err(map_sftp_error)?;
        validate_regular_remote_file(&attrs)?;
        let meta = build_sftp_meta(key, &attrs, None);
        let _ = sftp.close().await;
        Ok(meta)
    }

    async fn get_object(
        &self,
        key: &str,
        range: Option<(u64, u64)>,
    ) -> Result<(AdapterObjectMeta, Bytes), AdapterError> {
        let remote_path = self.remote_path_for_key(key)?;
        let (_handle, sftp) = self.connect().await?;
        let attrs = sftp
            .symlink_metadata(&remote_path)
            .await
            .map_err(map_sftp_error)?;
        validate_regular_remote_file(&attrs)?;
        let size = attrs.len();
        let meta = build_sftp_meta(key, &attrs, None);

        let data = if let Some((start, end)) = range {
            if size == 0 || start > end || start >= size {
                let _ = sftp.close().await;
                return Err(AdapterError::RangeNotSatisfiable);
            }
            let clamped_end = end.min(size - 1);
            let len_u64 = clamped_end - start + 1;
            let len = usize::try_from(len_u64).map_err(|_| {
                AdapterError::Io("range length exceeds addressable memory".to_owned())
            })?;

            let mut file = sftp.open(&remote_path).await.map_err(map_sftp_error)?;
            file.seek(SeekFrom::Start(start))
                .await
                .map_err(|err| AdapterError::Io(err.to_string()))?;
            let mut buf = vec![0u8; len];
            file.read_exact(&mut buf)
                .await
                .map_err(|err| AdapterError::Io(err.to_string()))?;
            let _ = file.close().await;
            Bytes::from(buf)
        } else {
            let mut file = sftp.open(&remote_path).await.map_err(map_sftp_error)?;
            let mut buf = Vec::with_capacity(usize::try_from(size).unwrap_or(0));
            file.read_to_end(&mut buf)
                .await
                .map_err(|err| AdapterError::Io(err.to_string()))?;
            let _ = file.close().await;
            Bytes::from(buf)
        };

        let _ = sftp.close().await;
        Ok((meta, data))
    }

    async fn put_object(
        &self,
        key: &str,
        body: Bytes,
        content_type: Option<&str>,
    ) -> Result<AdapterObjectMeta, AdapterError> {
        if self.config.read_only {
            return Err(AdapterError::ReadOnly);
        }
        let segments = validate_key_segments(key)?;
        let remote_path = join_remote_path(&self.normalized_root, &segments);
        let (_handle, sftp) = self.connect().await?;

        if segments.len() > 1 {
            ensure_remote_parent_dirs(
                &sftp,
                &self.normalized_root,
                &segments[..segments.len() - 1],
            )
            .await?;
        }

        let mut file = sftp.create(&remote_path).await.map_err(map_sftp_error)?;
        file.write_all(&body)
            .await
            .map_err(|err| AdapterError::Io(err.to_string()))?;
        file.flush()
            .await
            .map_err(|err| AdapterError::Io(err.to_string()))?;
        file.close()
            .await
            .map_err(|err| AdapterError::Io(err.to_string()))?;

        let meta = match sftp.symlink_metadata(&remote_path).await {
            Ok(attrs) => build_sftp_meta(key, &attrs, content_type),
            Err(_) => {
                let now = SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .ok()
                    .and_then(|d| i64::try_from(d.as_secs()).ok())
                    .unwrap_or(0);
                let size = body.len() as u64;
                AdapterObjectMeta {
                    key: key.to_owned(),
                    size,
                    etag: sftp_etag(key, size, now),
                    last_modified: now,
                    content_type: content_type
                        .map(str::to_owned)
                        .unwrap_or_else(|| guess_content_type(key)),
                }
            }
        };

        let _ = sftp.close().await;
        Ok(meta)
    }

    async fn delete_object(&self, key: &str) -> Result<(), AdapterError> {
        if self.config.read_only {
            return Err(AdapterError::ReadOnly);
        }
        let remote_path = self.remote_path_for_key(key)?;
        let (_handle, sftp) = self.connect().await?;
        sftp.remove_file(&remote_path)
            .await
            .map_err(map_sftp_error)?;
        let _ = sftp.close().await;
        Ok(())
    }

    async fn list_objects_v2(
        &self,
        req: &AdapterListRequest,
    ) -> Result<AdapterListResult, AdapterError> {
        let (_handle, sftp) = self.connect().await?;
        let mut objects = Vec::new();
        let mut stack = vec![(self.normalized_root.clone(), String::new())];

        while let Some((dir_path, rel_prefix)) = stack.pop() {
            let entries = sftp.read_dir(&dir_path).await.map_err(map_sftp_error)?;
            for entry in entries {
                let name = entry.file_name();
                if name.is_empty() || name == "." || name == ".." {
                    continue;
                }
                let attrs = entry.metadata();
                if attrs.is_symlink() {
                    continue;
                }

                let rel_key = if rel_prefix.is_empty() {
                    name.clone()
                } else {
                    format!("{rel_prefix}/{name}")
                };

                let entry_path = if dir_path == "/" {
                    format!("/{name}")
                } else {
                    format!("{dir_path}/{name}")
                };

                if attrs.is_dir() {
                    let dir_key_prefix = format!("{rel_key}/");
                    if !req.prefix.is_empty()
                        && !dir_key_prefix.starts_with(&req.prefix)
                        && !req.prefix.starts_with(&dir_key_prefix)
                    {
                        continue;
                    }
                    stack.push((entry_path, rel_key));
                } else if attrs.is_regular() || attrs.permissions.is_none() {
                    if !rel_key.starts_with(&req.prefix) {
                        continue;
                    }
                    objects.push(build_sftp_meta(&rel_key, &attrs, None));
                }
            }
        }

        let _ = sftp.close().await;
        objects.sort_by(|a, b| a.key.cmp(&b.key));
        Ok(apply_list_v2_pagination(objects, req))
    }

    async fn health_check(&self) -> Result<(), AdapterError> {
        let (_handle, sftp) = self.connect().await?;
        let attrs = sftp
            .metadata(&self.normalized_root)
            .await
            .map_err(map_sftp_error)?;
        let _ = sftp.close().await;
        if attrs.permissions.is_some() && !attrs.is_dir() {
            return Err(AdapterError::AccessDenied(
                "SFTP remote_root is not a directory".to_owned(),
            ));
        }
        Ok(())
    }
}

fn normalize_remote_root(raw: &str) -> Result<String, AdapterError> {
    if raw.contains('\0') || raw.contains('\\') {
        return Err(AdapterError::InvalidKey(
            "remote_root contains forbidden characters".to_owned(),
        ));
    }
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed == "/" {
        return Ok("/".to_owned());
    }
    let is_abs = trimmed.starts_with('/');
    let mut parts = Vec::new();
    for seg in trimmed.split('/') {
        if seg.is_empty() {
            continue;
        }
        if seg == "." || seg == ".." {
            return Err(AdapterError::InvalidKey(
                "remote_root must not contain '.' or '..'".to_owned(),
            ));
        }
        parts.push(seg);
    }
    if parts.is_empty() {
        return Ok("/".to_owned());
    }
    if is_abs {
        Ok(format!("/{}", parts.join("/")))
    } else {
        Ok(parts.join("/"))
    }
}

fn join_remote_path(root: &str, segments: &[&str]) -> String {
    let suffix = segments.join("/");
    if root == "/" {
        format!("/{suffix}")
    } else {
        format!("{root}/{suffix}")
    }
}

async fn ensure_remote_parent_dirs(
    sftp: &SftpSession,
    root: &str,
    parents: &[&str],
) -> Result<(), AdapterError> {
    let mut current = root.to_owned();
    for seg in parents {
        if current == "/" {
            current.push_str(seg);
        } else {
            current.push('/');
            current.push_str(seg);
        }
        match sftp.symlink_metadata(&current).await {
            Ok(attrs) => {
                if attrs.is_symlink() {
                    return Err(AdapterError::AccessDenied(
                        "symlink parent directory is not allowed".to_owned(),
                    ));
                }
                if attrs.permissions.is_some() && !attrs.is_dir() {
                    return Err(AdapterError::AccessDenied(
                        "parent path component is not a directory".to_owned(),
                    ));
                }
            }
            Err(SftpError::Status(status)) if status.status_code == StatusCode::NoSuchFile => {
                if let Err(err) = sftp.create_dir(&current).await {
                    // Tolerate race if directory was created concurrently.
                    if !matches!(
                        sftp.symlink_metadata(&current).await,
                        Ok(attrs) if attrs.is_dir()
                    ) {
                        return Err(map_sftp_error(err));
                    }
                }
            }
            Err(err) => return Err(map_sftp_error(err)),
        }
    }
    Ok(())
}

fn validate_regular_remote_file(attrs: &FileAttributes) -> Result<(), AdapterError> {
    if attrs.is_symlink() {
        return Err(AdapterError::AccessDenied(
            "symlink object is not allowed".to_owned(),
        ));
    }
    if attrs.is_dir() {
        return Err(AdapterError::NotFound);
    }
    if attrs.permissions.is_some() && !attrs.is_regular() {
        return Err(AdapterError::AccessDenied(
            "non-regular remote file is not allowed".to_owned(),
        ));
    }
    Ok(())
}

fn build_sftp_meta(
    key: &str,
    attrs: &FileAttributes,
    explicit_content_type: Option<&str>,
) -> AdapterObjectMeta {
    let size = attrs.len();
    let last_modified = i64::from(attrs.mtime.unwrap_or(0));
    let etag = sftp_etag(key, size, last_modified);
    let content_type = explicit_content_type
        .map(str::to_owned)
        .unwrap_or_else(|| guess_content_type(key));
    AdapterObjectMeta {
        key: key.to_owned(),
        size,
        etag,
        last_modified,
        content_type,
    }
}

fn sftp_etag(key: &str, size: u64, mtime: i64) -> String {
    let mut hasher = Sha256::new();
    hasher.update(format!("sftp:{key}:{size}:{mtime}").as_bytes());
    let hex_str = hex::encode(hasher.finalize());
    format!("\"{}\"", &hex_str[..32])
}

fn map_sftp_error(err: SftpError) -> AdapterError {
    match err {
        SftpError::Status(status) => match status.status_code {
            StatusCode::NoSuchFile => AdapterError::NotFound,
            StatusCode::PermissionDenied => AdapterError::AccessDenied(status.error_message),
            _ => AdapterError::Io(format!("{}: {}", status.status_code, status.error_message)),
        },
        SftpError::Timeout => AdapterError::Connection("SFTP request timed out".to_owned()),
        other => AdapterError::Io(other.to_string()),
    }
}
