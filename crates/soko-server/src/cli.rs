//! Command line interface for the server and storage maintenance.

use crate::{
    config::{
        ServerConfig, ZeroCopyMode, parse_capabilities, parse_io_engine, parse_mount_local_arg,
        parse_read_hint, parse_thumbnail_sizes_csv,
    },
    server::start_server,
};
use clap::{Args, Parser, Subcommand};
use serde::Serialize;
use soko_auth::{AuthStore, UserRole};
use soko_s3_core::types::BucketName;
use soko_storage::{CompactOptions, StorageConfig, StorageEngine, StorageError, SyncMode};
use std::{net::SocketAddr, path::PathBuf, str::FromStr, sync::Arc};

#[derive(Parser)]
#[command(name = "soko-server")]
struct Cli {
    #[arg(long, global = true, env = "SOKO_DATA_DIR")]
    data_dir: Option<PathBuf>,
    #[command(subcommand)]
    command: Command,
}
#[derive(Subcommand)]
enum Command {
    Serve(Box<ServeArgs>),
    Bucket {
        #[command(subcommand)]
        command: BucketCommand,
    },
    Key {
        #[command(subcommand)]
        command: KeyCommand,
    },
    User {
        #[command(subcommand)]
        command: UserCommand,
    },
    Gc,
    Verify,
    Compact {
        #[arg(long, default_value_t = 0.5)]
        min_dead_ratio: f64,
        #[arg(long)]
        force: bool,
    },
}
#[derive(Subcommand)]
enum BucketCommand {
    Create { name: String },
    List,
    Delete { name: String },
}
#[derive(Subcommand)]
enum KeyCommand {
    Generate {
        #[arg(long, default_value = "read,write,delete,list,admin")]
        caps: String,
        #[arg(long)]
        buckets: Option<String>,
    },
}
#[derive(Subcommand)]
enum UserCommand {
    Create {
        username: String,
        #[arg(long)]
        password: String,
        #[arg(long, default_value = "user", value_parser = ["admin", "user"])]
        role: String,
        #[arg(long, env = "SOKO_AUTH_DB")]
        auth_db: Option<PathBuf>,
    },
    List {
        #[arg(long, env = "SOKO_AUTH_DB")]
        auth_db: Option<PathBuf>,
    },
    Passwd {
        username: String,
        #[arg(long)]
        password: String,
        #[arg(long, env = "SOKO_AUTH_DB")]
        auth_db: Option<PathBuf>,
    },
    Delete {
        username: String,
        #[arg(long, env = "SOKO_AUTH_DB")]
        auth_db: Option<PathBuf>,
    },
}
#[derive(Args)]
struct ServeArgs {
    #[arg(long, env = "SOKO_LISTEN")]
    listen: Option<SocketAddr>,
    #[arg(long)]
    config: Option<PathBuf>,
    #[arg(long = "domain")]
    domains: Vec<String>,
    #[arg(long, env = "SOKO_REGION")]
    region: Option<String>,
    #[arg(long)]
    fd_cache_size: Option<usize>,
    #[arg(long)]
    inline_read_threshold: Option<u64>,
    #[arg(long)]
    graphql_max_object_bytes: Option<u64>,
    #[arg(long)]
    worker_threads: Option<usize>,
    #[arg(long)]
    disk_io_threads: Option<usize>,
    #[arg(long)]
    cold_write_threshold: Option<u64>,
    #[arg(long)]
    allow_unsigned_payload: bool,
    #[arg(long)]
    packed_threshold: Option<u64>,
    #[arg(long)]
    segment_max_bytes: Option<u64>,
    #[arg(long)]
    compact_interval_secs: Option<u64>,
    #[arg(long)]
    compact_dead_ratio: Option<f64>,
    #[arg(long)]
    derivatives_enabled: bool,
    #[arg(long)]
    derivatives_bucket: Option<String>,
    #[arg(long)]
    derivatives_prefix: Option<String>,
    #[arg(long)]
    thumbnail_sizes: Option<String>,
    #[arg(long)]
    qpdf_bin: Option<PathBuf>,
    #[arg(long, value_parser = ["auto", "off"])]
    zero_copy: Option<String>,
    #[arg(long)]
    tail_cache_bytes: Option<u64>,
    #[arg(long)]
    tail_cache_max_slice: Option<u64>,
    #[arg(long, value_parser = ["auto", "sequential", "random", "off"])]
    read_hint: Option<String>,
    #[arg(long, value_parser = ["auto", "pread", "io_uring"])]
    io_engine: Option<String>,
    #[arg(long, value_parser = ["strict", "barrier", "relaxed"])]
    sync_mode: Option<String>,
    #[arg(long)]
    public_read: bool,
    #[arg(long)]
    tls_cert: Option<PathBuf>,
    #[arg(long)]
    tls_key: Option<PathBuf>,
    #[arg(long, env = "SOKO_AUTH_DB")]
    auth_db: Option<PathBuf>,
    #[arg(long, env = "SOKO_ADMIN_LISTEN")]
    admin_listen: Option<SocketAddr>,
    #[arg(long, env = "SOKO_ADMIN_USER")]
    admin_user: Option<String>,
    #[arg(long, env = "SOKO_ADMIN_PASSWORD")]
    admin_password: Option<String>,
    #[arg(long = "mount-local")]
    mount_local: Vec<String>,
    #[arg(long, value_parser = ["error", "warn", "info", "debug", "trace"])]
    log_level: Option<String>,
}
#[derive(Serialize)]
struct GeneratedKey {
    access_key_id: String,
    secret_access_key: String,
    caps: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    buckets: Option<Vec<String>>,
}
#[derive(Serialize)]
struct GeneratedKeys {
    keys: Vec<GeneratedKey>,
}

/// Parses arguments and runs the selected command, returning its process exit code.
pub fn main() -> i32 {
    let cli = match Cli::try_parse() {
        Ok(cli) => cli,
        Err(error) => {
            let code = error.exit_code();
            let _ = error.print();
            return code;
        }
    };
    match run(cli) {
        Ok(()) => 0,
        Err((code, error)) => {
            eprintln!("{error:#}");
            code
        }
    }
}

type CliResult = Result<(), (i32, anyhow::Error)>;
fn invalid(error: impl Into<anyhow::Error>) -> (i32, anyhow::Error) {
    (2, error.into())
}
fn runtime(error: impl Into<anyhow::Error>) -> (i32, anyhow::Error) {
    (1, error.into())
}
fn run(cli: Cli) -> CliResult {
    match cli.command {
        Command::Compact {
            min_dead_ratio,
            force,
        } => {
            if !min_dead_ratio.is_finite() || !(0.0 < min_dead_ratio && min_dead_ratio <= 1.0) {
                return Err(invalid(anyhow::anyhow!("min-dead-ratio must be in (0, 1]")));
            }
            let data_dir = cli.data_dir.unwrap_or_else(|| PathBuf::from("./data"));
            let engine = StorageEngine::open(StorageConfig::new(data_dir)).map_err(runtime)?;
            engine
                .run_compaction(
                    &CompactOptions {
                        min_dead_ratio,
                        force,
                        seal_active: true,
                    },
                    None,
                )
                .map_err(runtime)?;
            Ok(())
        }
        Command::Verify => {
            let data_dir = cli.data_dir.unwrap_or_else(|| PathBuf::from("./data"));
            StorageEngine::verify_offline(&data_dir).map_err(runtime)?;
            Ok(())
        }
        Command::Key {
            command: KeyCommand::Generate { caps, buckets },
        } => {
            let caps = caps.split(',').map(str::to_owned).collect::<Vec<_>>();
            parse_capabilities(&caps).map_err(invalid)?;
            let buckets =
                buckets.map(|value| value.split(',').map(str::to_owned).collect::<Vec<_>>());
            if let Some(values) = &buckets {
                if values.len() != 1 && values.iter().any(|name| name == "*") {
                    return Err(invalid(anyhow::anyhow!(
                        "wildcard bucket scope must stand alone"
                    )));
                }
                for name in values {
                    if name != "*" {
                        BucketName::new(name).map_err(invalid)?;
                    }
                }
            }
            let mut id = [0u8; 16];
            let mut secret = [0u8; 32];
            getrandom::fill(&mut id).map_err(|e| runtime(anyhow::anyhow!(e.to_string())))?;
            getrandom::fill(&mut secret).map_err(|e| runtime(anyhow::anyhow!(e.to_string())))?;
            let keys = GeneratedKeys {
                keys: vec![GeneratedKey {
                    access_key_id: hex::encode(id),
                    secret_access_key: hex::encode(secret),
                    caps,
                    buckets,
                }],
            };
            println!("{}", toml::to_string(&keys).map_err(runtime)?);
            Ok(())
        }
        Command::User { command } => run_user_command(cli.data_dir, command),
        Command::Serve(args) => serve(cli.data_dir, *args),
        command => {
            if let Command::Bucket {
                command: BucketCommand::Create { name } | BucketCommand::Delete { name },
            } = &command
            {
                BucketName::new(name).map_err(invalid)?;
            }
            let data_dir = cli.data_dir.unwrap_or_else(|| PathBuf::from("./data"));
            let engine = StorageEngine::open(StorageConfig::new(data_dir)).map_err(runtime)?;
            match command {
                Command::Bucket {
                    command: BucketCommand::Create { name },
                } => {
                    BucketName::new(&name).map_err(invalid)?;
                    engine.create_bucket(&name, false).map_err(runtime)?;
                }
                Command::Bucket {
                    command: BucketCommand::Delete { name },
                } => {
                    BucketName::new(&name).map_err(invalid)?;
                    engine.delete_bucket(&name).map_err(runtime)?;
                }
                Command::Bucket {
                    command: BucketCommand::List,
                } => {
                    for (name, _) in engine.list_buckets().map_err(runtime)? {
                        println!("{name}");
                    }
                }
                Command::Gc => {
                    engine.run_gc().map_err(runtime)?;
                }
                _ => return Err(runtime(anyhow::anyhow!("invalid command"))),
            }
            Ok(())
        }
    }
}

fn resolve_auth_db_path(data_dir: Option<PathBuf>, auth_db: Option<PathBuf>) -> PathBuf {
    auth_db.unwrap_or_else(|| {
        data_dir
            .unwrap_or_else(|| PathBuf::from("./data"))
            .join("auth.db")
    })
}

fn run_user_command(data_dir: Option<PathBuf>, command: UserCommand) -> CliResult {
    match command {
        UserCommand::Create {
            username,
            password,
            role,
            auth_db,
        } => {
            let role = UserRole::from_str(&role).map_err(invalid)?;
            let path = resolve_auth_db_path(data_dir, auth_db);
            let store = AuthStore::open(&path).map_err(runtime)?;
            let user = store
                .create_user(&username, &password, role)
                .map_err(runtime)?;
            println!("created user {} (role={})", user.username, user.role);
            Ok(())
        }
        UserCommand::List { auth_db } => {
            let path = resolve_auth_db_path(data_dir, auth_db);
            let store = AuthStore::open(&path).map_err(runtime)?;
            for user in store.list_users().map_err(runtime)? {
                let status = if user.enabled { "enabled" } else { "disabled" };
                println!("{}\t{}\t{}", user.username, user.role, status);
            }
            Ok(())
        }
        UserCommand::Passwd {
            username,
            password,
            auth_db,
        } => {
            let path = resolve_auth_db_path(data_dir, auth_db);
            let store = AuthStore::open(&path).map_err(runtime)?;
            store
                .update_password(&username, &password)
                .map_err(runtime)?;
            println!("updated password for {username}");
            Ok(())
        }
        UserCommand::Delete { username, auth_db } => {
            let path = resolve_auth_db_path(data_dir, auth_db);
            let store = AuthStore::open(&path).map_err(runtime)?;
            if !store.delete_user(&username).map_err(runtime)? {
                return Err(runtime(anyhow::anyhow!("user '{username}' not found")));
            }
            println!("deleted user {username}");
            Ok(())
        }
    }
}

fn serve(data_dir: Option<PathBuf>, args: ServeArgs) -> CliResult {
    let filter = args
        .log_level
        .clone()
        .or_else(|| std::env::var("RUST_LOG").ok())
        .unwrap_or_else(|| "info".to_owned());
    let filter = tracing_subscriber::EnvFilter::try_new(filter).map_err(invalid)?;
    let _ = tracing_subscriber::fmt()
        .with_env_filter(filter)
        .with_writer(std::io::stderr)
        .try_init();
    let mut config = match args.config {
        Some(path) => ServerConfig::from_toml(&std::fs::read_to_string(path).map_err(invalid)?)
            .map_err(invalid)?,
        None => ServerConfig::default(),
    };
    config.load_environment_bootstrap_key();
    if let Some(value) = data_dir {
        config.data_dir = value;
    }
    if let Some(value) = args.listen {
        config.listen = value;
    }
    if let Some(value) = args.region {
        config.region = value;
    }
    if !args.domains.is_empty() {
        config.virtual_host_domains = args.domains;
    }
    if let Some(value) = args.fd_cache_size {
        config.fd_cache_size = value;
    }
    if let Some(value) = args.graphql_max_object_bytes {
        config.graphql_max_object_bytes = value;
    }
    if let Some(value) = args.inline_read_threshold {
        config.inline_read_threshold = value;
    }
    if let Some(value) = args.worker_threads {
        config.worker_threads = value;
    }
    if let Some(value) = args.disk_io_threads {
        config.disk_io_threads = value;
    }
    if let Some(value) = args.cold_write_threshold {
        config.cold_write_threshold = value;
    }
    if let Some(value) = args.packed_threshold {
        config.packed_threshold = value;
    }
    if let Some(value) = args.segment_max_bytes {
        config.segment_max_bytes = value;
    }
    if let Some(value) = args.compact_interval_secs {
        config.compact_interval_secs = value;
    }
    if let Some(value) = args.compact_dead_ratio {
        config.compact_dead_ratio = value;
    }
    if let Some(value) = args.zero_copy {
        config.zero_copy = match value.as_str() {
            "auto" => ZeroCopyMode::Auto,
            "off" => ZeroCopyMode::Off,
            _ => return Err(invalid(anyhow::anyhow!("invalid zero-copy mode"))),
        };
    }
    if let Some(value) = args.tail_cache_bytes {
        config.tail_cache_bytes = value;
    }
    if let Some(value) = args.tail_cache_max_slice {
        config.tail_cache_max_slice = value;
    }
    if let Some(value) = args.read_hint {
        config.read_hint = parse_read_hint(&value).map_err(invalid)?;
    }
    if let Some(value) = args.io_engine {
        config.io_engine = parse_io_engine(&value).map_err(invalid)?;
    }
    if args.derivatives_enabled {
        config.derivatives.enabled = true;
    }
    if let Some(value) = args.derivatives_bucket {
        config.derivatives.target_bucket = Some(value);
    }
    if let Some(value) = args.derivatives_prefix {
        config.derivatives.prefix = value;
    }
    if let Some(value) = args.thumbnail_sizes {
        config.derivatives.thumbnail_sizes = parse_thumbnail_sizes_csv(&value).map_err(invalid)?;
    }
    if let Some(value) = args.qpdf_bin {
        config.derivatives.qpdf_bin = value;
    }
    if let Some(value) = args.tls_cert {
        config.tls_cert = Some(value);
    }
    if let Some(value) = args.tls_key {
        config.tls_key = Some(value);
    }
    if let Some(value) = args.sync_mode {
        config.sync_mode = match value.as_str() {
            "strict" => SyncMode::Strict,
            "barrier" => SyncMode::Barrier,
            "relaxed" => SyncMode::Relaxed,
            _ => return Err(invalid(anyhow::anyhow!("invalid sync mode"))),
        };
    }
    if args.public_read {
        config.public_read = true;
    }
    if args.allow_unsigned_payload {
        config.allow_unsigned_payload = true;
    }
    if let Some(path) = args.auth_db {
        config.auth_db = Some(path);
    }
    if config.auth_db.is_none() {
        config.auth_db = Some(config.data_dir.join("auth.db"));
    }
    if let Some(value) = args.admin_listen {
        config.admin_listen = Some(value);
    }
    match (args.admin_user, args.admin_password) {
        (Some(username), Some(password)) => {
            config.admin_bootstrap = Some((username, password));
        }
        (None, None) => {}
        _ => {
            return Err(invalid(anyhow::anyhow!(
                "--admin-user and --admin-password must be provided together"
            )));
        }
    }
    for spec in args.mount_local {
        config
            .mounts
            .push(parse_mount_local_arg(&spec).map_err(invalid)?);
    }
    config.validate().map_err(invalid)?;
    let mut storage = StorageConfig::new(config.data_dir.clone());
    storage.sync_mode = config.sync_mode;
    storage.inline_read_threshold = config.inline_read_threshold;
    storage.cold_write_threshold = config.cold_write_threshold;
    storage.packed_threshold_bytes = config.packed_threshold;
    storage.segment_max_bytes = config.segment_max_bytes;
    storage.compact_min_dead_ratio = config.compact_dead_ratio;
    storage.derivatives_enabled = config.derivatives.enabled;
    storage.fd_cache_size = config.fd_cache_size;
    storage.tail_cache_bytes = config.tail_cache_bytes;
    storage.tail_cache_max_slice = config.tail_cache_max_slice;
    storage.read_hint = config.read_hint;
    storage.io_engine = config.io_engine;
    let engine = Arc::new(StorageEngine::open(storage).map_err(|err| match err {
        StorageError::UnsupportedIoEngine(msg) => invalid(anyhow::anyhow!(msg)),
        other => runtime(other),
    })?);
    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(config.worker_threads)
        .max_blocking_threads(config.disk_io_threads)
        .enable_all()
        .build()
        .map_err(runtime)?;
    rt.block_on(async move {
        let mut server = start_server(config, engine).await?;
        tokio::select! {
            signal = tokio::signal::ctrl_c() => { signal?; server.shutdown().await }
            result = &mut server.handle => result?,
        }
    })
    .map_err(runtime)
}
