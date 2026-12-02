//! Server configuration and credential loading.

use std::{collections::HashMap, net::SocketAddr, path::PathBuf};

use serde::Deserialize;
use soko_s3_core::types::{BucketScope, Capabilities, KeyEntry};
use soko_storage::SyncMode;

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
            packed_threshold: 0,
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
        if self.packed_threshold > 0 {
            anyhow::bail!("packed storage is unsupported in phase 1");
        }
        if self.worker_threads == 0 || self.disk_io_threads == 0 {
            anyhow::bail!("thread counts must be positive");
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
                .is_err()
        );
        assert!(ServerConfig::from_toml("sync_mode = 'unknown'").is_err());
        assert!(parse_capabilities(&["execute".into()]).is_err());
    }
}
