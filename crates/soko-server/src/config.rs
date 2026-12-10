//! Server configuration and credential loading.

use std::{
    collections::{HashMap, HashSet},
    net::SocketAddr,
    path::PathBuf,
};

use serde::Deserialize;
use soko_adapters::{
    LocalDirMountConfig, MountBackendConfig, SftpAuthConfig, SftpHostKeyPolicy, SftpMountConfig,
};
use soko_s3_core::types::{BucketName, BucketScope, Capabilities, KeyEntry};
use soko_storage::{IoEngineMode, ReadHintPolicy, SyncMode};

/// Default decoded GraphQL object payload limit (4 MiB).
pub const DEFAULT_GRAPHQL_MAX_OBJECT_BYTES: u64 = 4 * 1024 * 1024;
/// Maximum decoded GraphQL object payload limit (16 MiB).
pub const MAX_GRAPHQL_MAX_OBJECT_BYTES: u64 = 16 * 1024 * 1024;
/// Maximum GraphQL HTTP request body limit (24 MiB).
pub const MAX_GRAPHQL_HTTP_BODY_CAP_BYTES: usize = 24 * 1024 * 1024;

/// Static storage adapter mount configured via TOML or CLI flags.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MountEntryConfig {
    pub bucket: String,
    pub public_read: bool,
    pub config: MountBackendConfig,
}

/// Parses a `--mount-local <bucket=path[:ro]>` CLI specification.
pub fn parse_mount_local_arg(spec: &str) -> anyhow::Result<MountEntryConfig> {
    let (bucket, rest) = spec.split_once('=').ok_or_else(|| {
        anyhow::anyhow!("invalid --mount-local format, expected <bucket=path[:ro]>")
    })?;
    BucketName::new(bucket).map_err(|_| anyhow::anyhow!("invalid mount bucket name: {bucket}"))?;
    let (raw_path, read_only) = match rest.strip_suffix(":ro") {
        Some(path) => (path, true),
        None => (rest, false),
    };
    if raw_path.is_empty() {
        anyhow::bail!("mount local path must not be empty");
    }
    Ok(MountEntryConfig {
        bucket: bucket.to_owned(),
        public_read: false,
        config: MountBackendConfig::LocalDir(LocalDirMountConfig {
            root_path: PathBuf::from(raw_path),
            read_only,
        }),
    })
}

/// Controls the plaintext zero-copy path.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ZeroCopyMode {
    #[default]
    Auto,
    Off,
}

/// Configuration for optional derivative generation.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct DerivativesConfig {
    pub enabled: bool,
    pub target_bucket: Option<String>,
    pub prefix: String,
    pub thumbnail_sizes: Vec<u32>,
    pub max_source_bytes: u64,
    pub max_concurrency: usize,
    pub queue_capacity: usize,
    pub qpdf_bin: PathBuf,
    pub qpdf_timeout_secs: u64,
}

impl Default for DerivativesConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            target_bucket: None,
            prefix: "_soko_derived/".into(),
            thumbnail_sizes: vec![256, 512, 1024],
            max_source_bytes: 67_108_864,
            max_concurrency: 2,
            queue_capacity: 256,
            qpdf_bin: "qpdf".into(),
            qpdf_timeout_secs: 30,
        }
    }
}

/// Parses a comma-separated list of thumbnail dimensions.
pub fn parse_thumbnail_sizes_csv(csv: &str) -> anyhow::Result<Vec<u32>> {
    let sizes: Vec<u32> = csv
        .split(',')
        .map(|item| item.trim().parse())
        .collect::<Result<_, _>>()?;
    validate_sizes(&sizes)?;
    Ok(sizes)
}

fn validate_sizes(sizes: &[u32]) -> anyhow::Result<()> {
    if sizes.is_empty() || sizes.len() > 8 || sizes.iter().any(|size| !(1..=4096).contains(size)) {
        anyhow::bail!("thumbnail sizes must contain 1 to 8 values between 1 and 4096");
    }
    Ok(())
}

/// Parses a read-hint policy name (`auto`, `sequential`, `random`, `off`).
pub fn parse_read_hint(value: &str) -> anyhow::Result<ReadHintPolicy> {
    match value {
        "auto" => Ok(ReadHintPolicy::Auto),
        "sequential" => Ok(ReadHintPolicy::Sequential),
        "random" => Ok(ReadHintPolicy::Random),
        "off" => Ok(ReadHintPolicy::Off),
        _ => anyhow::bail!("invalid read hint policy: {value}"),
    }
}

/// Parses an I/O engine mode name (`auto`, `pread`, `io_uring`).
pub fn parse_io_engine(value: &str) -> anyhow::Result<IoEngineMode> {
    match value {
        "auto" => Ok(IoEngineMode::Auto),
        "pread" => Ok(IoEngineMode::Pread),
        "io_uring" => Ok(IoEngineMode::IoUring),
        _ => anyhow::bail!("invalid io engine: {value}"),
    }
}

/// Runtime configuration for the HTTP server.
#[derive(Clone)]
pub struct ServerConfig {
    pub listen: SocketAddr,
    pub data_dir: PathBuf,
    pub region: String,
    pub virtual_host_domains: Vec<String>,
    pub public_read: bool,
    pub allow_unsigned_payload: bool,
    pub sync_mode: SyncMode,
    pub graphql_max_object_bytes: u64,
    pub inline_read_threshold: u64,
    pub cold_write_threshold: u64,
    pub packed_threshold: u64,
    pub segment_max_bytes: u64,
    pub compact_interval_secs: u64,
    pub compact_dead_ratio: f64,
    pub zero_copy: ZeroCopyMode,
    pub tail_cache_bytes: u64,
    pub tail_cache_max_slice: u64,
    pub read_hint: ReadHintPolicy,
    pub io_engine: IoEngineMode,
    pub tls_cert: Option<PathBuf>,
    pub tls_key: Option<PathBuf>,
    pub derivatives: DerivativesConfig,
    pub fd_cache_size: usize,
    pub worker_threads: usize,
    pub disk_io_threads: usize,
    pub keys: HashMap<String, KeyEntry>,
    pub auth_db: Option<PathBuf>,
    pub admin_listen: Option<SocketAddr>,
    pub admin_bootstrap: Option<(String, String)>,
    pub mounts: Vec<MountEntryConfig>,
}

impl Default for ServerConfig {
    fn default() -> Self {
        let cpus = std::thread::available_parallelism().map_or(1, usize::from);
        Self {
            listen: SocketAddr::from(([127, 0, 0, 1], 9000)),
            data_dir: PathBuf::from("./data"),
            region: "us-east-1".into(),
            virtual_host_domains: Vec::new(),
            public_read: false,
            allow_unsigned_payload: false,
            sync_mode: SyncMode::Strict,
            graphql_max_object_bytes: DEFAULT_GRAPHQL_MAX_OBJECT_BYTES,
            inline_read_threshold: 262_144,
            cold_write_threshold: 0,
            packed_threshold: 1_048_576,
            segment_max_bytes: 268_435_456,
            compact_interval_secs: 60,
            compact_dead_ratio: 0.5,
            zero_copy: ZeroCopyMode::Auto,
            tail_cache_bytes: 0,
            tail_cache_max_slice: 262_144,
            read_hint: ReadHintPolicy::Auto,
            io_engine: IoEngineMode::Auto,
            tls_cert: None,
            tls_key: None,
            derivatives: DerivativesConfig::default(),
            fd_cache_size: 4096,
            worker_threads: cpus,
            disk_io_threads: cpus.saturating_mul(2),
            keys: HashMap::new(),
            auth_db: None,
            admin_listen: None,
            admin_bootstrap: None,
            mounts: Vec::new(),
        }
    }
}

#[derive(Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
struct FileConfig {
    listen: Option<SocketAddr>,
    data_dir: Option<PathBuf>,
    region: Option<String>,
    virtual_host_domains: Option<Vec<String>>,
    public_read: Option<bool>,
    allow_unsigned_payload: Option<bool>,
    sync_mode: Option<String>,
    graphql_max_object_bytes: Option<u64>,
    inline_read_threshold: Option<u64>,
    cold_write_threshold: Option<u64>,
    packed_threshold: Option<u64>,
    segment_max_bytes: Option<u64>,
    compact_interval_secs: Option<u64>,
    compact_dead_ratio: Option<f64>,
    zero_copy: Option<String>,
    tail_cache_bytes: Option<u64>,
    tail_cache_max_slice: Option<u64>,
    read_hint: Option<String>,
    io_engine: Option<String>,
    tls_cert: Option<PathBuf>,
    tls_key: Option<PathBuf>,
    derivatives: Option<DerivativesConfig>,
    fd_cache_size: Option<usize>,
    worker_threads: Option<usize>,
    disk_io_threads: Option<usize>,
    auth_db: Option<PathBuf>,
    admin_listen: Option<SocketAddr>,
    keys: Vec<FileKey>,
    mounts: Vec<FileMount>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct FileMount {
    bucket: String,
    kind: String,
    #[serde(default)]
    public_read: bool,
    #[serde(default)]
    read_only: bool,
    root_path: Option<PathBuf>,
    host: Option<String>,
    port: Option<u16>,
    username: Option<String>,
    password: Option<String>,
    password_env: Option<String>,
    private_key_path: Option<PathBuf>,
    private_key_env: Option<String>,
    passphrase: Option<String>,
    passphrase_env: Option<String>,
    remote_root: Option<String>,
    host_key_fingerprint: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct FileKey {
    access_key_id: String,
    secret_access_key: String,
    caps: Vec<String>,
    buckets: Option<Vec<String>>,
}

/// Converts a list of capability names to the authorization representation.
pub fn parse_capabilities(names: &[String]) -> anyhow::Result<Capabilities> {
    let mut caps = Capabilities::default();
    for name in names {
        match name.as_str() {
            "read" => caps.can_read = true,
            "write" => caps.can_write = true,
            "delete" => caps.can_delete = true,
            "list" => caps.can_list = true,
            "admin" => caps.can_admin = true,
            _ => anyhow::bail!("invalid capability: {name}"),
        }
    }
    Ok(caps)
}

impl ServerConfig {
    /// Returns the derived bounded GraphQL HTTP request body limit.
    #[must_use]
    pub fn graphql_max_http_body_bytes(&self) -> usize {
        self.graphql_max_object_bytes
            .div_ceil(3)
            .saturating_mul(4)
            .saturating_add(512 * 1024)
            .clamp(1024 * 1024, MAX_GRAPHQL_HTTP_BODY_CAP_BYTES as u64) as usize
    }

    /// Returns the derived bounded GraphQL encoded response limit.
    #[must_use]
    pub fn graphql_max_response_bytes(&self) -> usize {
        self.graphql_max_object_bytes
            .saturating_mul(2)
            .saturating_add(1024 * 1024)
            .clamp(2 * 1024 * 1024, 33 * 1024 * 1024) as usize
    }

    /// Parses a TOML configuration, without accessing the process environment.
    pub fn from_toml(input: &str) -> anyhow::Result<Self> {
        let file: FileConfig =
            toml::from_str(input).map_err(|_| anyhow::anyhow!("invalid TOML configuration"))?;
        let mut config = Self::default();
        if let Some(value) = file.listen {
            config.listen = value;
        }
        if let Some(value) = file.data_dir {
            config.data_dir = value;
        }
        if let Some(value) = file.region {
            config.region = value;
        }
        if let Some(value) = file.virtual_host_domains {
            config.virtual_host_domains = value;
        }
        if let Some(value) = file.public_read {
            config.public_read = value;
        }
        if let Some(value) = file.allow_unsigned_payload {
            config.allow_unsigned_payload = value;
        }
        if let Some(value) = file.graphql_max_object_bytes {
            config.graphql_max_object_bytes = value;
        }
        if let Some(value) = file.inline_read_threshold {
            config.inline_read_threshold = value;
        }
        if let Some(value) = file.cold_write_threshold {
            config.cold_write_threshold = value;
        }
        if let Some(value) = file.packed_threshold {
            config.packed_threshold = value;
        }
        if let Some(value) = file.segment_max_bytes {
            config.segment_max_bytes = value;
        }
        if let Some(value) = file.compact_interval_secs {
            config.compact_interval_secs = value;
        }
        if let Some(value) = file.compact_dead_ratio {
            config.compact_dead_ratio = value;
        }
        if let Some(value) = file.zero_copy {
            config.zero_copy = match value.as_str() {
                "auto" => ZeroCopyMode::Auto,
                "off" => ZeroCopyMode::Off,
                _ => anyhow::bail!("invalid zero-copy mode"),
            };
        }
        if let Some(value) = file.tail_cache_bytes {
            config.tail_cache_bytes = value;
        }
        if let Some(value) = file.tail_cache_max_slice {
            config.tail_cache_max_slice = value;
        }
        if let Some(value) = file.read_hint {
            config.read_hint = parse_read_hint(&value)?;
        }
        if let Some(value) = file.io_engine {
            config.io_engine = parse_io_engine(&value)?;
        }
        config.tls_cert = file.tls_cert;
        config.tls_key = file.tls_key;
        if let Some(value) = file.derivatives {
            config.derivatives = value;
        }
        if let Some(value) = file.fd_cache_size {
            config.fd_cache_size = value;
        }
        if let Some(value) = file.worker_threads {
            config.worker_threads = value;
        }
        if let Some(value) = file.disk_io_threads {
            config.disk_io_threads = value;
        }
        config.auth_db = file.auth_db;
        config.admin_listen = file.admin_listen;
        if let Some(value) = file.sync_mode {
            config.sync_mode = match value.as_str() {
                "strict" => SyncMode::Strict,
                "barrier" => SyncMode::Barrier,
                "relaxed" => SyncMode::Relaxed,
                _ => anyhow::bail!("invalid sync mode"),
            };
        }
        for mount in file.mounts {
            config.mounts.push(parse_file_mount(mount)?);
        }
        for key in file.keys {
            let scope = match key.buckets {
                None => BucketScope::All,
                Some(values) if values.as_slice() == ["*"] => BucketScope::All,
                Some(values) => BucketScope::AllowList(values),
            };
            let entry = KeyEntry {
                access_key_id: key.access_key_id,
                secret_access_key: key.secret_access_key,
                caps: parse_capabilities(&key.caps)?,
                scope,
            };
            if config
                .keys
                .insert(entry.access_key_id.clone(), entry)
                .is_some()
            {
                anyhow::bail!("duplicate access key id");
            }
        }
        Ok(config)
    }

    /// Adds a fully privileged bootstrap key supplied by the caller.
    pub fn add_bootstrap_key(&mut self, access_key_id: String, secret_access_key: String) {
        let entry = KeyEntry {
            access_key_id: access_key_id.clone(),
            secret_access_key,
            caps: Capabilities {
                can_read: true,
                can_write: true,
                can_delete: true,
                can_list: true,
                can_admin: true,
            },
            scope: BucketScope::All,
        };
        self.keys.insert(access_key_id, entry);
    }

    /// Loads the optional bootstrap credentials from the process environment.
    pub fn load_environment_bootstrap_key(&mut self) {
        let pair = |id: &str, secret: &str| std::env::var(id).ok().zip(std::env::var(secret).ok());
        if let Some((id, secret)) = pair("SOKO_ACCESS_KEY_ID", "SOKO_SECRET_ACCESS_KEY")
            .or_else(|| pair("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY"))
        {
            self.add_bootstrap_key(id, secret);
        }
    }

    /// Checks phase-specific values before opening storage or a listener.
    pub fn validate(&self) -> anyhow::Result<()> {
        if !(1..=MAX_GRAPHQL_MAX_OBJECT_BYTES).contains(&self.graphql_max_object_bytes) {
            anyhow::bail!(
                "graphql_max_object_bytes must be between 1 and {MAX_GRAPHQL_MAX_OBJECT_BYTES}"
            );
        }
        if self.segment_max_bytes == 0 {
            anyhow::bail!("segment_max_bytes must be positive");
        }
        if !self.compact_dead_ratio.is_finite()
            || self.compact_dead_ratio <= 0.0
            || self.compact_dead_ratio > 1.0
        {
            anyhow::bail!("compact_dead_ratio must be finite and in (0, 1]");
        }
        if self.tls_cert.is_some() != self.tls_key.is_some() {
            anyhow::bail!("TLS certificate and key must be specified together");
        }
        let d = &self.derivatives;
        if d.prefix.is_empty() {
            anyhow::bail!("derivatives prefix must not be empty");
        }
        if let Some(bucket) = &d.target_bucket {
            BucketName::new(bucket)
                .map_err(|_| anyhow::anyhow!("invalid derivatives target bucket"))?;
        }
        validate_sizes(&d.thumbnail_sizes)?;
        if d.max_source_bytes == 0
            || d.max_concurrency == 0
            || d.queue_capacity == 0
            || d.qpdf_timeout_secs == 0
        {
            anyhow::bail!("derivatives limits must be positive");
        }
        if self.worker_threads == 0 || self.disk_io_threads == 0 {
            anyhow::bail!("thread counts must be positive");
        }
        if self.tail_cache_max_slice == 0 || self.tail_cache_max_slice > u64::from(u32::MAX) {
            anyhow::bail!("tail_cache_max_slice must be between 1 and {}", u32::MAX);
        }
        let mut seen_mounts = HashSet::with_capacity(self.mounts.len());
        for mount in &self.mounts {
            BucketName::new(&mount.bucket)
                .map_err(|_| anyhow::anyhow!("invalid mount bucket name: {}", mount.bucket))?;
            if !seen_mounts.insert(mount.bucket.as_str()) {
                anyhow::bail!("duplicate mount bucket: {}", mount.bucket);
            }
        }
        #[cfg(not(all(target_os = "linux", feature = "io-uring")))]
        if self.io_engine == IoEngineMode::IoUring {
            #[cfg(not(target_os = "linux"))]
            anyhow::bail!("io_engine=io_uring is only supported on Linux");
            #[cfg(target_os = "linux")]
            anyhow::bail!(
                "io_engine=io_uring requires soko-server to be built with Cargo feature `io-uring`"
            );
        }
        Ok(())
    }
}

fn parse_file_mount(mount: FileMount) -> anyhow::Result<MountEntryConfig> {
    BucketName::new(&mount.bucket)
        .map_err(|_| anyhow::anyhow!("invalid mount bucket name: {}", mount.bucket))?;
    let backend = match mount.kind.as_str() {
        "local_dir" => {
            let root_path = mount
                .root_path
                .ok_or_else(|| anyhow::anyhow!("local_dir mount requires root_path"))?;
            MountBackendConfig::LocalDir(LocalDirMountConfig {
                root_path,
                read_only: mount.read_only,
            })
        }
        "sftp" => {
            let host = mount
                .host
                .ok_or_else(|| anyhow::anyhow!("sftp mount requires host"))?;
            let username = mount
                .username
                .ok_or_else(|| anyhow::anyhow!("sftp mount requires username"))?;
            let auth = match (
                mount.password_env,
                mount.password,
                mount.private_key_path,
                mount.private_key_env,
            ) {
                (Some(env_var), None, None, None) => SftpAuthConfig::PasswordEnv { env_var },
                (None, Some(password), None, None) => SftpAuthConfig::Password { password },
                (None, None, Some(private_key_path), None) => SftpAuthConfig::PrivateKey {
                    private_key_path,
                    passphrase_env: mount.passphrase_env,
                    passphrase: mount.passphrase,
                },
                (None, None, None, Some(env_var)) => SftpAuthConfig::PrivateKeyEnv {
                    env_var,
                    passphrase_env: mount.passphrase_env,
                },
                (None, None, None, None) => {
                    anyhow::bail!(
                        "sftp mount requires one of password_env, password, private_key_path, or private_key_env"
                    )
                }
                _ => {
                    anyhow::bail!(
                        "sftp mount must specify exactly one of password_env, password, private_key_path, or private_key_env"
                    )
                }
            };
            let host_key_policy = match mount.host_key_fingerprint {
                Some(sha256_fingerprint) => SftpHostKeyPolicy::Strict { sha256_fingerprint },
                None => SftpHostKeyPolicy::AcceptAny,
            };
            MountBackendConfig::Sftp(SftpMountConfig {
                host,
                port: mount.port.unwrap_or(22),
                username,
                auth,
                remote_root: mount.remote_root.unwrap_or_else(|| "/".to_owned()),
                read_only: mount.read_only,
                host_key_policy,
            })
        }
        other => anyhow::bail!("invalid mount kind: {other}"),
    };
    Ok(MountEntryConfig {
        bucket: mount.bucket,
        public_read: mount.public_read,
        config: backend,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn graphql_limits_defaults_bounds_and_derived_budgets() {
        let default = ServerConfig::default();
        assert_eq!(default.graphql_max_object_bytes, 4_194_304);
        assert_eq!(default.graphql_max_http_body_bytes(), 6_116_696);
        assert_eq!(default.graphql_max_response_bytes(), 9_437_184);
        for value in [1, 16_777_216] {
            let config = ServerConfig::from_toml(&format!("graphql_max_object_bytes = {value}"))
                .expect("parse");
            assert_eq!(config.graphql_max_object_bytes, value);
            assert!(config.validate().is_ok());
            if value == 16_777_216 {
                assert_eq!(config.graphql_max_http_body_bytes(), 22_893_912);
                assert_eq!(config.graphql_max_response_bytes(), 34_603_008);
            } else {
                assert_eq!(config.graphql_max_http_body_bytes(), 1_048_576);
                assert_eq!(config.graphql_max_response_bytes(), 2_097_152);
            }
        }
        for value in [0, 16_777_217] {
            let config = ServerConfig::from_toml(&format!("graphql_max_object_bytes = {value}"))
                .expect("parse");
            assert!(config.validate().is_err());
        }
    }

    #[test]
    fn parses_key_scope_and_capabilities() {
        let config = ServerConfig::from_toml(
            r#"
            [[keys]]
            access_key_id = "example"
            secret_access_key = "example-secret"
            caps = ["read", "write"]
            buckets = ["photos"]
        "#,
        )
        .expect("configuration");
        let key = config.keys.get("example").expect("key");
        assert!(key.caps.can_read && key.caps.can_write);
        assert!(!key.caps.can_admin);
        assert_eq!(key.scope, BucketScope::AllowList(vec!["photos".into()]));
    }

    #[test]
    fn rejects_unsupported_or_invalid_configuration() {
        assert!(
            ServerConfig::from_toml("packed_threshold = 1")
                .expect("parse")
                .validate()
                .is_ok()
        );
        for input in [
            "tls_cert = 'cert'",
            "segment_max_bytes = 0",
            "compact_dead_ratio = 0.0",
            "[derivatives]\nprefix = ''",
            "[derivatives]\nthumbnail_sizes = [0]",
        ] {
            assert!(ServerConfig::from_toml(input).unwrap().validate().is_err());
        }
        assert!(ServerConfig::from_toml("sync_mode = 'unknown'").is_err());
        assert!(parse_capabilities(&["execute".into()]).is_err());
    }

    #[test]
    fn parses_mounts_toml_and_cli_arg() {
        assert_eq!(ServerConfig::default().admin_listen, None);
        let config = ServerConfig::from_toml(
            r#"
            auth_db = "/tmp/auth.db"
            admin_listen = "127.0.0.1:9001"

            [[mounts]]
            bucket = "photos"
            kind = "local_dir"
            root_path = "/srv/photos"
            read_only = true
            public_read = true
        "#,
        )
        .expect("parse mounts");
        assert_eq!(config.auth_db, Some(PathBuf::from("/tmp/auth.db")));
        assert_eq!(
            config.admin_listen,
            Some(SocketAddr::from(([127, 0, 0, 1], 9001)))
        );
        assert_eq!(config.mounts.len(), 1);
        assert_eq!(config.mounts[0].bucket, "photos");
        assert!(config.mounts[0].public_read);
        assert!(config.mounts[0].config.is_read_only());

        let cli_ro = parse_mount_local_arg("assets=/var/assets:ro").expect("parse ro");
        assert_eq!(cli_ro.bucket, "assets");
        assert!(cli_ro.config.is_read_only());

        let cli_rw = parse_mount_local_arg("uploads=/var/uploads").expect("parse rw");
        assert_eq!(cli_rw.bucket, "uploads");
        assert!(!cli_rw.config.is_read_only());

        assert!(parse_mount_local_arg("noequals").is_err());
        assert!(parse_mount_local_arg("_bad=/tmp").is_err());
    }
}
