//! Shared client CLI implementation.
use super::graphql;

use crate::{
    client::SokoClientBuilder, download::DownloadOptions, transport::ClientError,
    upload::UploadOptions,
};
use clap::{Parser, Subcommand};
use soko_s3_core::{
    range::{RangeHeaderParse, RangeSpec, parse_range_header},
    types::{AddressingMode, BucketName, Credentials, EndpointConfig, ObjectKey},
};
use std::path::{Path, PathBuf};

#[derive(Parser)]
#[command(name = "soko")]
pub(super) struct Args {
    #[arg(long, global = true, env = "SOKO_ENDPOINT")]
    pub(super) endpoint: Option<String>,
    #[arg(long, global = true, env = "SOKO_CA_CERT")]
    pub(super) ca_cert: Option<PathBuf>,
    #[arg(long, global = true)]
    pub(super) bucket: Option<String>,
    #[arg(long, global = true, env = "AWS_REGION", default_value = "us-east-1")]
    pub(super) region: String,
    #[arg(long, global = true, default_value = "path", value_parser = ["path", "vhost"])]
    pub(super) addressing: String,
    #[arg(long, global = true)]
    pub(super) range: Option<String>,
    #[arg(long, global = true, default_value_t = 8, value_parser = clap::value_parser!(usize))]
    pub(super) concurrency: usize,
    #[arg(long, global = true, default_value_t = 4_194_304)]
    pub(super) chunk_size: u64,
    #[arg(long, global = true, default_value_t = 8_388_608)]
    pub(super) parallel_threshold: u64,
    #[arg(long, global = true, default_value_t = 3)]
    pub(super) max_retries: u32,
    #[arg(long, global = true)]
    pub(super) if_none_match: Option<String>,
    #[arg(long, global = true)]
    pub(super) fail_on_304: bool,
    #[arg(long, global = true)]
    pub(super) cache_dir: Option<PathBuf>,
    #[arg(long, global = true)]
    pub(super) json: bool,
    #[arg(skip)]
    pub(super) reader: bool,
    #[command(subcommand)]
    pub(super) command: Command,
}
#[derive(Subcommand)]
pub(super) enum Command {
    #[command(alias = "graphql")]
    Gql {
        #[command(subcommand)]
        command: graphql::GqlRwCommand,
    },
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
        #[arg(long, default_value = "sequential", value_parser = ["sequential", "range", "tail"])]
        profile: String,
        #[arg(long, default_value_t = 65_536)]
        tail_bytes: u64,
    },
}

pub(super) fn parse_object(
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
pub(super) fn status_code(error: &ClientError, fail_on_304: bool) -> u8 {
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
        ClientError::GraphQl { errors, .. } => {
            match errors.first().and_then(crate::GraphQlError::code) {
                Some("FORBIDDEN" | "UNAUTHENTICATED") => 3,
                Some("NOT_FOUND") => 4,
                Some("RANGE_NOT_SATISFIABLE" | "PRECONDITION_FAILED") => 5,
                Some("BAD_USER_INPUT" | "SYNTAX_ERROR" | "VALIDATION_ERROR") => 2,
                _ => 1,
            }
        }
        ClientError::InvalidUri(_) | ClientError::InvalidInput(_) => 2,
        _ => 1,
    }
}

pub(super) enum CliError {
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
pub(super) async fn execute(args: &Args) -> Result<(), CliError> {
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
    if let Command::BenchRead {
        iterations,
        profile,
        tail_bytes,
        ..
    } = &args.command
    {
        if *iterations == 0 {
            return Err(CliError::Invalid("iterations must be positive".into()));
        }
        if *tail_bytes == 0 {
            return Err(CliError::Invalid("tail-bytes must be positive".into()));
        }
        if profile == "tail" && args.range.is_some() {
            return Err(CliError::Invalid(
                "--range cannot be combined with --profile tail".into(),
            ));
        }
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
    if args.reader {
        builder = builder.read_and_list();
    }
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
                session_token: std::env::var("AWS_SESSION_TOKEN")
                    .ok()
                    .filter(|token| !token.is_empty()),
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
    let reader_client = crate::ReadOnlyClient::new(client.clone());
    let cache = args
        .cache_dir
        .as_ref()
        .map(|dir| reader_client.cached_client(dir.clone(), auth_scope));
    let object = |uri: &str| parse_object(uri, args.bucket.as_deref()).map_err(CliError::Invalid);
    match &args.command {
        Command::Gql { command } => {
            graphql::execute(
                &reader_client,
                &client,
                command,
                args.bucket.as_deref(),
                args.json,
            )
            .await?
        }
        Command::Get { uri, dest } => {
            let (bucket, key) = object(uri)?;
            let dest = match dest {
                Some(path) => path.clone(),
                None => default_destination(&key).map_err(CliError::Invalid)?,
            };
            if let Some(cache) = &cache
                && args.if_none_match.is_none()
            {
                let selected = cache_range(&reader_client, &bucket, &key, range).await?;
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
                reader_client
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
                let selected = cache_range(&reader_client, &bucket, &key, range).await?;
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
            let mut response = reader_client
                .request_read(soko_s3_core::types::S3Op::GetObject, &bucket, &key, headers)
                .await?;
            let mut interval_start = 0_u64;
            let mut expected_length = None;
            let mut interval_end = response
                .head
                .headers
                .iter()
                .find(|(name, _)| name.eq_ignore_ascii_case("content-length"))
                .and_then(|(_, value)| value.parse::<u64>().ok())
                .and_then(|length| length.checked_sub(1));
            if let Some(spec) = range {
                let invalid =
                    || ClientError::ChunkValidation("invalid ranged response headers".into());
                let mut ranges = response
                    .head
                    .headers
                    .iter()
                    .filter(|(name, _)| name.eq_ignore_ascii_case("content-range"));
                let value = ranges
                    .next()
                    .ok_or_else(invalid)?
                    .1
                    .trim_matches([' ', '\t']);
                if ranges.next().is_some() || response.head.status != 206 {
                    return Err(invalid().into());
                }
                let (unit, rest) = value.split_once([' ', '\t']).ok_or_else(invalid)?;
                if !unit.eq_ignore_ascii_case("bytes") {
                    return Err(invalid().into());
                }
                let (interval, total) = rest
                    .trim_matches([' ', '\t'])
                    .split_once('/')
                    .ok_or_else(invalid)?;
                let (first, last) = interval.split_once('-').ok_or_else(invalid)?;
                let number = |value: &str| -> Result<u64, ClientError> {
                    if value.is_empty() || !value.bytes().all(|byte| byte.is_ascii_digit()) {
                        return Err(invalid());
                    }
                    value.parse().map_err(|_| invalid())
                };
                let total = number(total)?;
                let expected =
                    soko_s3_core::range::resolve_range(spec, total).ok_or_else(invalid)?;
                let length = expected.length().ok_or_else(invalid)?;
                if number(first)? != expected.first || number(last)? != expected.last {
                    return Err(invalid().into());
                }
                let mut lengths = response
                    .head
                    .headers
                    .iter()
                    .filter(|(name, _)| name.eq_ignore_ascii_case("content-length"));
                if let Some((_, value)) = lengths.next()
                    && (number(value.trim_matches([' ', '\t']))? != length
                        || lengths.next().is_some())
                {
                    return Err(invalid().into());
                }
                interval_start = expected.first;
                interval_end = Some(expected.last);
                expected_length = Some(length);
            }
            let mut received = 0_u64;
            let mut offset = interval_start;
            while let Some(frame) = response.body.frame().await {
                let frame = frame.map_err(|error| {
                    if let Some(end) = interval_end.filter(|end| offset <= *end) {
                        eprintln!("stream failed for {key} at bytes {offset}-{end}: {error}");
                    } else {
                        eprintln!("stream failed for {key} at byte {offset} onward: {error}");
                    }
                    CliError::Client(error)
                })?;
                if let Ok(data) = frame.into_data() {
                    if let Some(expected) = expected_length {
                        let next = received.checked_add(data.len() as u64).ok_or_else(|| {
                            ClientError::ChunkValidation("range body too long".into())
                        })?;
                        if next > expected {
                            eprintln!(
                                "stream failed for {key} at bytes {}-{}: range body too long",
                                interval_start.saturating_add(expected),
                                interval_start.saturating_add(next - 1)
                            );
                            return Err(
                                ClientError::ChunkValidation("range body too long".into()).into()
                            );
                        }
                        received = next;
                    }
                    let mut written = 0;
                    while written < data.len() {
                        match std::io::stdout().write(&data[written..]) {
                            Ok(0) => {
                                let error = std::io::Error::from(std::io::ErrorKind::WriteZero);
                                eprintln!(
                                    "output failed for {key} at bytes {offset}-{}: {error}",
                                    offset + (data.len() - written) as u64 - 1
                                );
                                return Err(error.into());
                            }
                            Ok(count) => {
                                written += count;
                                offset = offset.saturating_add(count as u64);
                            }
                            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {
                                continue;
                            }
                            Err(error) => {
                                eprintln!(
                                    "output failed for {key} at bytes {offset}-{}: {error}",
                                    offset + (data.len() - written) as u64 - 1
                                );
                                return Err(error.into());
                            }
                        }
                    }
                }
            }
            if let Some(expected) = expected_length
                && received != expected
            {
                let end = interval_end.unwrap_or(offset);
                eprintln!("stream failed for {key} at bytes {offset}-{end}: range body too short");
                return Err(ClientError::ChunkValidation("range body too short".into()).into());
            }
        }
        Command::Head { uri } => {
            let (bucket, key) = object(uri)?;
            let mut headers = Vec::new();
            if let Some(value) = &args.if_none_match {
                headers.push(("if-none-match".into(), value.clone()));
            }
            let response = reader_client
                .request_read(
                    soko_s3_core::types::S3Op::HeadObject,
                    &bucket,
                    &key,
                    headers,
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
            let opts = UploadOptions {
                concurrency: args.concurrency,
                ..UploadOptions::default()
            };
            if src == Path::new("-") {
                let stdin = stdin_as_file()?;
                client
                    .upload_reader(tokio::fs::File::from_std(stdin), &bucket, &key, &opts)
                    .await?;
            } else {
                client.upload_file(src, &bucket, &key, &opts).await?;
            }
        }
        Command::Rm { uri } => {
            let (bucket, key) = object(uri)?;
            client.delete_object(&bucket, &key).await?;
        }
        Command::Ls { uri } => {
            if uri.is_some() || args.bucket.is_some() {
                let empty = String::new();
                let uri = uri.as_ref().unwrap_or(&empty);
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
                let mut input = crate::client::ListObjectsV2Input {
                    prefix: Some(prefix),
                    ..Default::default()
                };
                let mut contents = Vec::new();
                loop {
                    let page = reader_client.list_objects_v2_page(&bucket, &input).await?;
                    contents.extend(page.contents);
                    if !page.is_truncated {
                        break;
                    }
                    let token = page.next_continuation_token.ok_or_else(|| {
                        ClientError::ChunkValidation(
                            "truncated listing missing continuation token".into(),
                        )
                    })?;
                    if input.continuation_token.as_ref() == Some(&token) {
                        return Err(ClientError::ChunkValidation(
                            "repeated continuation token".into(),
                        )
                        .into());
                    }
                    input.continuation_token = Some(token);
                }
                if args.json {
                    println!("{}", serde_json::json!(contents.iter().map(|o| serde_json::json!({"key": o.key, "size": o.size, "etag": o.etag, "last_modified": o.last_modified})).collect::<Vec<_>>()));
                } else {
                    for item in contents {
                        println!("{}", item.key);
                    }
                }
            } else {
                let bytes = reader_client.list_buckets().await?;
                let text = std::str::from_utf8(&bytes)
                    .map_err(|e| ClientError::Transport(e.to_string()))?;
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
            let url = match method {
                http::Method::GET => reader_client.presign_get(&bucket, &key, *expires)?,
                http::Method::HEAD => reader_client.presign_head(&bucket, &key, *expires)?,
                _ => client.presign_url(method, &bucket, &key, *expires)?,
            };
            println!("{url}");
        }
        Command::BenchRead {
            uri,
            iterations,
            profile,
            tail_bytes,
        } => {
            let (bucket, key) = object(uri)?;
            let profile = match profile.as_str() {
                "sequential" => crate::bench::BenchProfile::Sequential,
                "range" => crate::bench::BenchProfile::Range,
                "tail" => crate::bench::BenchProfile::Tail,
                _ => return Err(CliError::Invalid("invalid benchmark profile".into())),
            };
            let cfg = crate::bench::BenchConfig {
                profile,
                iterations: *iterations,
                range,
                chunk_size: args.chunk_size,
                concurrency: args.concurrency,
                tail_bytes: *tail_bytes,
            };
            let report = reader_client.run_bench_read(&bucket, &key, &cfg).await?;
            if args.json {
                let json =
                    serde_json::to_string(&report).map_err(|e| CliError::Invalid(e.to_string()))?;
                println!("{json}");
            } else {
                println!("{}", crate::bench::format_bench_text(&report));
            }
        }
    }
    Ok(())
}

async fn cache_range(
    client: &crate::ReadOnlyClient,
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

/// Duplicates the process stdin into an owned `File` so it can be streamed as an upload body.
#[cfg(unix)]
fn stdin_as_file() -> std::io::Result<std::fs::File> {
    use std::os::fd::AsFd;
    Ok(std::fs::File::from(
        std::io::stdin().as_fd().try_clone_to_owned()?,
    ))
}

/// Duplicates the process stdin into an owned `File` so it can be streamed as an upload body.
#[cfg(windows)]
fn stdin_as_file() -> std::io::Result<std::fs::File> {
    use std::os::windows::io::AsHandle;
    Ok(std::fs::File::from(
        std::io::stdin().as_handle().try_clone_to_owned()?,
    ))
}
