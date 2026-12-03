//! Server configuration and credential loading.

use std::{collections::HashMap, net::SocketAddr, path::PathBuf};

use serde::Deserialize;
use soko_s3_core::types::{BucketName, BucketScope, Capabilities, KeyEntry};
use soko_storage::{IoEngineMode, ReadHintPolicy, SyncMode};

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
    keys: Vec<FileKey>,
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
        if let Some(value) = file.sync_mode {
            config.sync_mode = match value.as_str() {
                "strict" => SyncMode::Strict,
                "barrier" => SyncMode::Barrier,
                "relaxed" => SyncMode::Relaxed,
                _ => anyhow::bail!("invalid sync mode"),
            };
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

#[cfg(test)]
mod tests {
    use super::*;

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
}
