use super::common::{Args, CliError, Command, execute, status_code};
use super::graphql::GqlRwCommand;
use clap::{Parser, Subcommand};
use std::{ffi::OsString, path::PathBuf, process::ExitCode};
#[derive(Parser)]
#[command(name = "soko-reader")]
struct ReaderArgs {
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
    command: ReaderCommand,
}

#[derive(Subcommand)]
enum ReaderCommand {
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
    Ls {
        uri: Option<String>,
    },
    Presign {
        uri: String,
        #[arg(long, default_value = "GET", value_parser = ["GET", "HEAD"])]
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
    #[command(alias = "graphql")]
    Gql {
        #[command(subcommand)]
        command: GqlReadCommand,
    },
}
#[derive(Subcommand)]
enum GqlReadCommand {
    Buckets,
    Bucket {
        name: String,
    },
    Ls {
        bucket: String,
        #[arg(long)]
        prefix: Option<String>,
        #[arg(long)]
        delimiter: Option<String>,
        #[arg(long)]
        max_keys: Option<u32>,
        #[arg(long)]
        continuation_token: Option<String>,
        #[arg(long)]
        start_after: Option<String>,
    },
    Head {
        uri: String,
    },
    Get {
        uri: String,
        #[arg(long, default_value = "utf8", value_parser = ["utf8", "base64"])]
        encoding: String,
        #[arg(long)]
        offset: Option<u64>,
        #[arg(long)]
        length: Option<u64>,
        #[arg(long)]
        output: Option<PathBuf>,
    },
    Query {
        document: String,
        #[arg(long)]
        variables: Option<String>,
        #[arg(long)]
        operation_name: Option<String>,
    },
}
impl From<GqlReadCommand> for GqlRwCommand {
    fn from(command: GqlReadCommand) -> Self {
        match command {
            GqlReadCommand::Buckets => Self::Buckets,
            GqlReadCommand::Bucket { name } => Self::Bucket { name },
            GqlReadCommand::Ls {
                bucket,
                prefix,
                delimiter,
                max_keys,
                continuation_token,
                start_after,
            } => Self::Ls {
                bucket,
                prefix,
                delimiter,
                max_keys,
                continuation_token,
                start_after,
            },
            GqlReadCommand::Head { uri } => Self::Head { uri },
            GqlReadCommand::Get {
                uri,
                encoding,
                offset,
                length,
                output,
            } => Self::Get {
                uri,
                encoding,
                offset,
                length,
                output,
            },
            GqlReadCommand::Query {
                document,
                variables,
                operation_name,
            } => Self::Query {
                document,
                variables,
                operation_name,
            },
        }
    }
}
/// Execute the strict read-only command grammar.
pub async fn run_reader_cli<I, T>(args: I) -> ExitCode
where
    I: IntoIterator<Item = T>,
    T: Into<OsString> + Clone,
{
    let a = match ReaderArgs::try_parse_from(args) {
        Ok(a) => a,
        Err(error) => {
            let code = error.exit_code();
            let _ = error.print();
            return ExitCode::from(if code == 0 { 0 } else { 2 });
        }
    };
    let command = match a.command {
        ReaderCommand::Get { uri, dest } => Command::Get { uri, dest },
        ReaderCommand::Cat { uri } => Command::Cat { uri },
        ReaderCommand::Head { uri } => Command::Head { uri },
        ReaderCommand::Ls { uri } => Command::Ls { uri },
        ReaderCommand::Presign {
            uri,
            method,
            expires,
        } => Command::Presign {
            uri,
            method,
            expires,
        },
        ReaderCommand::BenchRead {
            uri,
            iterations,
            profile,
            tail_bytes,
        } => Command::BenchRead {
            uri,
            iterations,
            profile,
            tail_bytes,
        },
        ReaderCommand::Gql { command } => Command::Gql {
            command: command.into(),
        },
    };
    let args = Args {
        endpoint: a.endpoint,
        ca_cert: a.ca_cert,
        bucket: a.bucket,
        region: a.region,
        addressing: a.addressing,
        range: a.range,
        concurrency: a.concurrency,
        chunk_size: a.chunk_size,
        parallel_threshold: a.parallel_threshold,
        max_retries: a.max_retries,
        if_none_match: a.if_none_match,
        fail_on_304: a.fail_on_304,
        cache_dir: a.cache_dir,
        json: a.json,
        reader: true,
        command,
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
