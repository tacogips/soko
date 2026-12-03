//! Command-line interface for the async client.
use crate::{
    client::SokoClientBuilder, download::DownloadOptions, transport::ClientError,
    upload::UploadOptions,
};
use bytes::Bytes;
use clap::{Parser, Subcommand};
use soko_s3_core::{
    range::{RangeHeaderParse, RangeSpec, parse_range_header},
    types::{AddressingMode, BucketName, Credentials, EndpointConfig, ObjectKey},
};
use std::{
    ffi::OsString,
    path::{Path, PathBuf},
    process::ExitCode,
    time::Instant,
};

#[derive(Parser)]
#[command(name = "soko-client")]
struct Args {
    #[arg(long, global = true, env = "SOKO_ENDPOINT")]
    endpoint: Option<String>,
    #[arg(long, global = true, env = "SOKO_CA_CERT")]
    ca_cert: Option<PathBuf>,
    #[arg(long, global = true)]
    bucket: Option<String>,
    #[arg(long, global = true, env = "AWS_REGION", default_value = "us-east-1")]
    region: String,
    #[arg(long, global = true, default_value = "path", value_parser = ["path", "vhost"])]
    addressing: String,
    #[arg(long, global = true)]
    range: Option<String>,
    #[arg(long, global = true, default_value_t = 8, value_parser = clap::value_parser!(usize))]
    concurrency: usize,
    #[arg(long, global = true, default_value_t = 4_194_304)]
    chunk_size: u64,
    #[arg(long, global = true, default_value_t = 8_388_608)]
    parallel_threshold: u64,
    #[arg(long, global = true, default_value_t = 3)]
    max_retries: u32,
    #[arg(long, global = true)]
    if_none_match: Option<String>,
    #[arg(long, global = true)]
    fail_on_304: bool,
    #[arg(long, global = true)]
    cache_dir: Option<PathBuf>,
    #[arg(long, global = true)]
    json: bool,
    #[command(subcommand)]
    command: Command,
}
#[derive(Subcommand)]
enum Command {
    Get {
        uri: String,
        dest: Option<PathBuf>,
    },
    Cat {
        uri: String,
    },
    Head {
        uri: String,
    },
    Put {
        src: PathBuf,
        uri: String,
    },
    Rm {
        uri: String,
    },
    Ls {
        uri: Option<String>,
    },
    Mb {
        bucket: String,
    },
    Rb {
        bucket: String,
    },
    Presign {
        uri: String,
        #[arg(long, default_value = "GET", value_parser = ["GET", "PUT", "HEAD", "DELETE"])]
        method: String,
        #[arg(long, default_value_t = 3600)]
        expires: u64,
    },
    BenchRead {
        uri: String,
        #[arg(long, default_value_t = 1)]
        iterations: u32,
    },
}

fn parse_object(
    uri: &str,
    default_bucket: Option<&str>,
) -> Result<(BucketName, ObjectKey), String> {
    let (bucket, key) = if let Some(rest) = uri.strip_prefix("s3://") {
        rest.split_once('/').ok_or("an object key is required")?
    } else {
        (
            default_bucket.ok_or("--bucket is required for a bare key")?,
            uri,
        )
    };
    Ok((
        BucketName::new(bucket).map_err(|e| e.to_string())?,
        ObjectKey::new(key).map_err(|e| e.to_string())?,
    ))
}
fn default_destination(key: &ObjectKey) -> Result<PathBuf, String> {
    let key = key.as_str();
    if key.split('/').any(|part| part == "..") {
        return Err("object key contains path traversal".into());
    }
    let name = key
        .rsplit('/')
        .next()
        .filter(|part| !part.is_empty() && *part != ".")
        .ok_or("invalid destination basename")?;
    Ok(PathBuf::from(name))
}
fn parse_range(value: Option<&str>) -> Result<Option<RangeSpec>, String> {
    value
        .map(|s| match parse_range_header(s) {
            RangeHeaderParse::Valid(spec) => Ok(spec),
            _ => Err("invalid byte range".into()),
        })
        .transpose()
}
fn status_code(error: &ClientError, fail_on_304: bool) -> u8 {
    match error {
        ClientError::NotModified304 => {
            if fail_on_304 {
                6
            } else {
                0
            }
        }
        ClientError::S3(error) => match error.status {
            403 => 3,
            404 => 4,
            412 | 416 => 5,
            304 if fail_on_304 => 6,
            304 => 0,
            _ => 1,
        },
        ClientError::Core(_) | ClientError::InvalidUri(_) => 2,
        _ => 1,
    }
}

/// Parse arguments, perform one command, and return its process exit code.
pub async fn run_cli<I, T>(args: I) -> ExitCode
where
    I: IntoIterator<Item = T>,
    T: Into<OsString> + Clone,
{
    let args = match Args::try_parse_from(args) {
        Ok(args) => args,
        Err(error) => {
            let code = error.exit_code();
            let _ = error.print();
            return ExitCode::from(if code == 0 { 0 } else { 2 });
        }
    };
    match execute(&args).await {
        Ok(()) => ExitCode::SUCCESS,
        Err(CliError::Invalid(message)) => {
            eprintln!("{message}");
            ExitCode::from(2)
        }
        Err(CliError::Client(error)) => {
            let code = status_code(&error, args.fail_on_304);
            if code != 0 {
                eprintln!("{error}");
            }
            ExitCode::from(code)
        }
    }
}
enum CliError {
    Invalid(String),
    Client(ClientError),
}
impl From<ClientError> for CliError {
    fn from(error: ClientError) -> Self {
        Self::Client(error)
    }
}
impl From<std::io::Error> for CliError {
    fn from(error: std::io::Error) -> Self {
        Self::Client(ClientError::Io(error))
    }
}
async fn execute(args: &Args) -> Result<(), CliError> {
    let range = parse_range(args.range.as_deref()).map_err(CliError::Invalid)?;
    if !(1..=64).contains(&args.concurrency) {
        return Err(CliError::Invalid("concurrency must be in 1..=64".into()));
    }
    if args.chunk_size == 0 {
        return Err(CliError::Invalid("chunk size must be positive".into()));
    }
    if let Command::Presign { expires, .. } = &args.command
        && !(1..=604_800).contains(expires)
    {
        return Err(CliError::Invalid("expires must be in 1..=604800".into()));
    }
    let endpoint = args
        .endpoint
        .clone()
        .or_else(|| std::env::var("AWS_ENDPOINT_URL").ok())
        .ok_or_else(|| CliError::Invalid("endpoint is required".into()))?;
    let access = std::env::var("SOKO_ACCESS_KEY_ID")
        .or_else(|_| std::env::var("AWS_ACCESS_KEY_ID"))
        .ok();
    let secret = std::env::var("SOKO_SECRET_ACCESS_KEY")
        .or_else(|_| std::env::var("AWS_SECRET_ACCESS_KEY"))
        .ok();
    let auth_scope = format!(
        "{}:{}",
        access.as_deref().unwrap_or("anonymous"),
        std::env::var("AWS_SESSION_TOKEN").unwrap_or_default()
    );
    let config = EndpointConfig {
        endpoint_url: endpoint,
        region: args.region.clone(),
        addressing: if args.addressing == "path" {
            AddressingMode::PathStyle
        } else {
            AddressingMode::VirtualHost
        },
    };
    let mut builder = SokoClientBuilder::new(config)
        .concurrency(args.concurrency)
        .max_retries(args.max_retries);
    if let Some(path) = &args.ca_cert {
        builder = builder
            .ca_cert_path(path)
            .map_err(|error| CliError::Invalid(error.to_string()))?;
    }
    match (access, secret) {
        (Some(access_key_id), Some(secret_access_key)) => {
            builder = builder.credentials(Credentials {
                access_key_id,
                secret_access_key,
                session_token: std::env::var("AWS_SESSION_TOKEN").ok(),
            });
        }
        (None, None) => {}
        _ => {
            return Err(CliError::Invalid(
                "both access and secret keys are required".into(),
            ));
        }
    }
    let client = builder.build().map_err(|error| {
        if args.ca_cert.is_some() && matches!(error, ClientError::Transport(_)) {
            CliError::Invalid(error.to_string())
        } else {
            CliError::Client(error)
        }
    })?;
    let cache = args
        .cache_dir
        .as_ref()
        .map(|dir| crate::cache::CachedClient::new(client.clone(), dir.clone(), auth_scope));
    let object = |uri: &str| parse_object(uri, args.bucket.as_deref()).map_err(CliError::Invalid);
    match &args.command {
        Command::Get { uri, dest } => {
            let (bucket, key) = object(uri)?;
            let dest = match dest {
                Some(path) => path.clone(),
                None => default_destination(&key).map_err(CliError::Invalid)?,
            };
            if let Some(cache) = &cache
                && args.if_none_match.is_none()
            {
                let selected = cache_range(&client, &bucket, &key, range).await?;
                let data = cache.get_object(&bucket, &key, selected).await?;
                atomic_write(&dest, &data)?;
                return Ok(());
            }
            let opts = DownloadOptions {
                range,
                chunk_size: args.chunk_size,
                parallel_threshold: args.parallel_threshold,
                concurrency: args.concurrency,
                if_none_match: args.if_none_match.clone(),
                retry_on_etag_change: true,
                max_retries: args.max_retries,
            };
            if matches!(
                client
                    .download_file(&bucket, &key, Path::new(&dest), &opts)
                    .await?,
                crate::download::DownloadOutcome::NotModified
            ) {
                return Err(ClientError::NotModified304.into());
            }
        }
        Command::Cat { uri } => {
            use http_body_util::BodyExt;
            use std::io::Write;
            let (bucket, key) = object(uri)?;
            if let Some(cache) = &cache
                && args.if_none_match.is_none()
            {
                let selected = cache_range(&client, &bucket, &key, range).await?;
                let data = cache.get_object(&bucket, &key, selected).await?;
                std::io::stdout().write_all(&data)?;
                return Ok(());
            }
            let mut headers = Vec::new();
            if let Some(value) = &args.range {
                headers.push(("range".into(), value.clone()));
            }
            if let Some(value) = &args.if_none_match {
                headers.push(("if-none-match".into(), value.clone()));
            }
            let mut response = client
                .request(
                    soko_s3_core::types::S3Op::GetObject,
                    http::Method::GET,
                    Some(&bucket),
                    Some(&key),
                    "",
                    headers,
                    Bytes::new(),
                )
                .await?;
            let mut offset = 0_u64;
            while let Some(frame) = response.body.frame().await {
                let frame = frame.map_err(|error| {
                    eprintln!("stream failed for {key} at byte {offset} onward: {error}");
                    CliError::Client(error)
                })?;
                if let Ok(data) = frame.into_data() {
                    std::io::stdout().write_all(&data)?;
                    offset += data.len() as u64;
                }
            }
        }
        Command::Head { uri } => {
            let (bucket, key) = object(uri)?;
            let mut headers = Vec::new();
            if let Some(value) = &args.if_none_match {
                headers.push(("if-none-match".into(), value.clone()));
            }
            let response = client
                .request(
                    soko_s3_core::types::S3Op::HeadObject,
                    http::Method::HEAD,
                    Some(&bucket),
                    Some(&key),
                    "",
                    headers,
                    Bytes::new(),
                )
                .await?;
            let get = |name: &str| {
                response
                    .head
                    .headers
                    .iter()
                    .find(|(k, _)| k.eq_ignore_ascii_case(name))
                    .map(|(_, v)| v.as_str())
            };
            if args.json {
                println!(
                    "{}",
                    serde_json::json!({"content_length": get("content-length"), "etag": get("etag"), "content_type": get("content-type"), "last_modified": get("last-modified")})
                );
            } else {
                for name in ["content-length", "etag", "content-type", "last-modified"] {
                    if let Some(value) = get(name) {
                        println!("{name}: {value}");
                    }
                }
            }
        }
        Command::Put { src, uri } => {
            let (bucket, key) = object(uri)?;
            if src == Path::new("-") {
                use std::io::Read;
                let mut data = Vec::new();
                std::io::stdin().read_to_end(&mut data)?;
                client.put_object(&bucket, &key, Bytes::from(data)).await?;
            } else {
                let opts = UploadOptions {
                    concurrency: args.concurrency,
                    ..UploadOptions::default()
                };
                client.upload_file(src, &bucket, &key, &opts).await?;
            }
        }
        Command::Rm { uri } => {
            let (bucket, key) = object(uri)?;
            client.delete_object(&bucket, &key).await?;
        }
        Command::Ls { uri } => {
            if let Some(uri) = uri {
                let (bucket, prefix) = if let Some(rest) = uri.strip_prefix("s3://") {
                    let (bucket, prefix) = rest.split_once('/').unwrap_or((rest, ""));
                    (
                        BucketName::new(bucket).map_err(|e| CliError::Invalid(e.to_string()))?,
                        prefix.to_owned(),
                    )
                } else {
                    (
                        BucketName::new(
                            args.bucket
                                .as_deref()
                                .ok_or_else(|| CliError::Invalid("--bucket is required".into()))?,
                        )
                        .map_err(|e| CliError::Invalid(e.to_string()))?,
                        uri.clone(),
                    )
                };
                let bytes = client.list_objects_v2(&bucket, &prefix).await?;
                let text =
                    std::str::from_utf8(&bytes).map_err(|e| CliError::Invalid(e.to_string()))?;
                let listing = soko_s3_core::xml::parse_list_objects_v2_xml(text)
                    .map_err(ClientError::Core)?;
                if args.json {
                    println!("{}", serde_json::json!(listing.contents.iter().map(|o| serde_json::json!({"key": o.key, "size": o.size, "etag": o.etag, "last_modified": o.last_modified})).collect::<Vec<_>>()));
                } else {
                    for item in listing.contents {
                        println!("{}", item.key);
                    }
                }
            } else {
                let bytes = client.list_buckets().await?;
                let text =
                    std::str::from_utf8(&bytes).map_err(|e| CliError::Invalid(e.to_string()))?;
                let buckets =
                    soko_s3_core::xml::parse_list_buckets_xml(text).map_err(ClientError::Core)?;
                if args.json {
                    println!("{}", serde_json::json!(buckets.iter().map(|b| serde_json::json!({"name": b.name, "creation_date": b.creation_date})).collect::<Vec<_>>()));
                } else {
                    for bucket in buckets {
                        println!("{}", bucket.name);
                    }
                }
            }
        }
        Command::Mb { bucket } => {
            let bucket = BucketName::new(bucket).map_err(|e| CliError::Invalid(e.to_string()))?;
            client.create_bucket(&bucket).await?;
        }
        Command::Rb { bucket } => {
            let bucket = BucketName::new(bucket).map_err(|e| CliError::Invalid(e.to_string()))?;
            client.delete_bucket(&bucket).await?;
        }
        Command::Presign {
            uri,
            method,
            expires,
        } => {
            let (bucket, key) = object(uri)?;
            let method = method
                .parse()
                .map_err(|_| CliError::Invalid("invalid method".into()))?;
            println!("{}", client.presign_url(method, &bucket, &key, *expires)?);
        }
        Command::BenchRead { uri, iterations } => {
            if *iterations == 0 {
                return Err(CliError::Invalid("iterations must be positive".into()));
            }
            let (bucket, key) = object(uri)?;
            let mut samples = Vec::new();
            let mut total = 0usize;
            for _ in 0..*iterations {
                let start = Instant::now();
                total += benchmark_iteration(
                    &client,
                    &bucket,
                    &key,
                    range,
                    args.chunk_size,
                    args.concurrency,
                )
                .await?;
                samples.push(start.elapsed().as_secs_f64());
            }
            samples.sort_by(f64::total_cmp);
            let elapsed: f64 = samples.iter().sum();
            let p50 = samples[(samples.len() - 1) / 2] * 1000.0;
            let p99 = samples[(samples.len() - 1) * 99 / 100] * 1000.0;
            let mbps = total as f64 / 1_000_000.0 / elapsed;
            if args.json {
                println!(
                    "{}",
                    serde_json::json!({"throughput_mb_s": mbps, "p50_ms": p50, "p99_ms": p99})
                );
            } else {
                println!("{mbps:.2} MB/s p50={p50:.2}ms p99={p99:.2}ms");
            }
        }
    }
    Ok(())
}

async fn cache_range(
    client: &crate::SokoClient,
    bucket: &BucketName,
    key: &ObjectKey,
    range: Option<RangeSpec>,
) -> Result<Option<(u64, u64)>, CliError> {
    let Some(range) = range else { return Ok(None) };
    let meta = client.head_object(bucket, key).await?;
    let size = meta.content_length.ok_or_else(|| {
        CliError::Client(ClientError::ChunkValidation(
            "missing content length".into(),
        ))
    })?;
    let resolved = soko_s3_core::range::resolve_range(range, size).ok_or_else(|| {
        CliError::Client(ClientError::S3(soko_s3_core::types::S3Error {
            status: 416,
            code: "InvalidRange".into(),
            message: "range is unsatisfiable".into(),
            resource: None,
            request_id: None,
        }))
    })?;
    Ok(Some((resolved.first, resolved.last)))
}
fn atomic_write(path: &Path, data: &[u8]) -> Result<(), CliError> {
    use std::io::Write;
    let mut random = [0_u8; 16];
    getrandom::fill(&mut random)
        .map_err(|e| CliError::Client(ClientError::Transport(e.to_string())))?;
    let mut name = path.as_os_str().to_os_string();
    name.push(format!(".soko-part-{}", hex::encode(random)));
    let staging = PathBuf::from(name);
    let result = (|| -> std::io::Result<()> {
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&staging)?;
        file.write_all(data)?;
        file.sync_all()?;
        std::fs::rename(&staging, path)
    })();
    if result.is_err() {
        let _ = std::fs::remove_file(&staging);
    }
    result.map_err(CliError::from)
}

async fn benchmark_iteration(
    client: &crate::SokoClient,
    bucket: &BucketName,
    key: &ObjectKey,
    range: Option<RangeSpec>,
    chunk_size: u64,
    concurrency: usize,
) -> Result<usize, CliError> {
    use soko_s3_core::{range::resolve_range, range_plan::ChunkExpectation, types::S3Op};
    let meta = client.head_object(bucket, key).await?;
    let size = meta.content_length.ok_or_else(|| {
        CliError::Client(ClientError::ChunkValidation(
            "missing content length".into(),
        ))
    })?;
    let etag = meta.etag.filter(|v| !v.weak).ok_or_else(|| {
        CliError::Client(ClientError::ChunkValidation("missing strong ETag".into()))
    })?;
    if size == 0 && range.is_none() {
        return Ok(client.get_object(bucket, key).await?.len());
    }
    let resolved = match range {
        Some(spec) => resolve_range(spec, size),
        None => size
            .checked_sub(1)
            .map(|last| soko_s3_core::range::ResolvedRange { first: 0, last }),
    }
    .ok_or_else(|| {
        CliError::Client(ClientError::S3(soko_s3_core::types::S3Error {
            status: 416,
            code: "InvalidRange".into(),
            message: "range is unsatisfiable".into(),
            resource: None,
            request_id: None,
        }))
    })?;
    let mut next = Some(resolved.first);
    let mut workers = tokio::task::JoinSet::new();
    let mut total = 0_usize;
    loop {
        while workers.len() < concurrency {
            let Some(first) = next else { break };
            let last = first.saturating_add(chunk_size - 1).min(resolved.last);
            next = if last == resolved.last {
                None
            } else {
                Some(last + 1)
            };
            let client = client.clone();
            let bucket = bucket.clone();
            let key = key.clone();
            let etag = etag.clone();
            workers.spawn(async move {
                let headers = vec![
                    ("range".into(), format!("bytes={first}-{last}")),
                    ("if-match".into(), etag.to_string()),
                ];
                let response = client
                    .request(
                        S3Op::GetObject,
                        http::Method::GET,
                        Some(&bucket),
                        Some(&key),
                        "",
                        headers,
                        Bytes::new(),
                    )
                    .await?;
                let expectation = ChunkExpectation {
                    first,
                    last,
                    total_size: size,
                    etag,
                };
                let body =
                    crate::transport::read_validated_range_body(response, &expectation).await?;
                Ok::<usize, ClientError>(body.len())
            });
        }
        match workers.join_next().await {
            Some(Ok(Ok(len))) => {
                total = total.checked_add(len).ok_or_else(|| {
                    CliError::Client(ClientError::ChunkValidation(
                        "benchmark size overflow".into(),
                    ))
                })?;
            }
            Some(Ok(Err(error))) => {
                workers.abort_all();
                while workers.join_next().await.is_some() {}
                return Err(error.into());
            }
            Some(Err(error)) => {
                workers.abort_all();
                while workers.join_next().await.is_some() {}
                return Err(ClientError::Transport(error.to_string()).into());
            }
            None => break,
        }
    }
    Ok(total)
}
