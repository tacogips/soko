use super::common::{CliError, parse_object};
use crate::{
    ContentEncoding, GqlGetObjectInput, GqlListObjectsInput, GqlPutObjectInput, GqlUserMetaEntry,
    ReadOnlyClient, SokoClient,
};
use base64::{Engine, engine::general_purpose::STANDARD};
use clap::Subcommand;
use std::{
    io::{Read, Write},
    path::PathBuf,
};

#[derive(Subcommand)]
pub(super) enum GqlRwCommand {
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
    CreateBucket {
        name: String,
        #[arg(long)]
        public_read: bool,
    },
    DeleteBucket {
        name: String,
    },
    Put {
        uri: String,
        #[arg(long, conflicts_with = "file", required_unless_present = "file")]
        data: Option<String>,
        #[arg(long, conflicts_with = "data", required_unless_present = "data")]
        file: Option<PathBuf>,
        #[arg(long, value_parser = ["utf8", "base64"])]
        encoding: Option<String>,
        #[arg(long)]
        content_type: Option<String>,
        #[arg(long)]
        meta: Vec<String>,
    },
    Delete {
        uri: String,
    },
    Mutate {
        document: String,
        #[arg(long)]
        variables: Option<String>,
        #[arg(long)]
        operation_name: Option<String>,
    },
}
fn load(value: &str) -> Result<String, CliError> {
    if value == "-" {
        let mut text = String::new();
        std::io::stdin().read_to_string(&mut text)?;
        Ok(text)
    } else if let Some(path) = value.strip_prefix('@') {
        Ok(std::fs::read_to_string(path)?)
    } else {
        Ok(value.into())
    }
}
fn vars(value: &Option<String>) -> Result<Option<serde_json::Value>, CliError> {
    value
        .as_ref()
        .map(|v| {
            let parsed: serde_json::Value =
                serde_json::from_str(&load(v)?).map_err(|e| CliError::Invalid(e.to_string()))?;
            if !parsed.is_object() {
                return Err(CliError::Invalid("variables must be an object".into()));
            }
            Ok(parsed)
        })
        .transpose()
}
fn missing<T>(value: Option<T>) -> Result<T, CliError> {
    value.ok_or_else(|| {
        crate::ClientError::GraphQl {
            status: 404,
            errors: vec![crate::GraphQlError {
                message: "resource not found".into(),
                path: vec![],
                extensions: Some(serde_json::json!({"code":"NOT_FOUND"})),
            }],
        }
        .into()
    })
}
fn print_json(value: impl serde::Serialize) -> Result<(), CliError> {
    println!(
        "{}",
        serde_json::to_string(&value).map_err(|e| CliError::Invalid(e.to_string()))?
    );
    Ok(())
}
fn enc(value: &str) -> ContentEncoding {
    if value == "base64" {
        ContentEncoding::Base64
    } else {
        ContentEncoding::Utf8
    }
}
pub(super) async fn execute(
    client: &ReadOnlyClient,
    writer: &SokoClient,
    command: &GqlRwCommand,
    default_bucket: Option<&str>,
    json_output: bool,
) -> Result<(), CliError> {
    match command {
        GqlRwCommand::Buckets => print_json(client.graphql_list_buckets().await?)?,
        GqlRwCommand::Bucket { name } => print_json(missing(client.graphql_bucket(name).await?)?)?,
        GqlRwCommand::Ls {
            bucket,
            prefix,
            delimiter,
            max_keys,
            continuation_token,
            start_after,
        } => {
            let path = bucket.strip_prefix("s3://").unwrap_or(bucket);
            let (name, uri_prefix) = path.split_once('/').unwrap_or((path, ""));
            let input = GqlListObjectsInput {
                prefix: prefix
                    .clone()
                    .or_else(|| (!uri_prefix.is_empty()).then(|| uri_prefix.to_owned())),
                delimiter: delimiter.clone(),
                max_keys: *max_keys,
                continuation_token: continuation_token.clone(),
                start_after: start_after.clone(),
            };
            print_json(client.graphql_list_objects(name, &input).await?)?;
        }
        GqlRwCommand::Head { uri } => {
            let (bucket, key) = parse_object(uri, default_bucket).map_err(CliError::Invalid)?;
            print_json(missing(
                client
                    .graphql_head_object(bucket.as_str(), key.as_str())
                    .await?,
            )?)?;
        }
        GqlRwCommand::Get {
            uri,
            encoding,
            offset,
            length,
            output,
        } => {
            let (bucket, key) = parse_object(uri, default_bucket).map_err(CliError::Invalid)?;
            let data = missing(
                client
                    .graphql_get_object(
                        bucket.as_str(),
                        key.as_str(),
                        &GqlGetObjectInput {
                            encoding: enc(encoding),
                            offset: *offset,
                            length: *length,
                        },
                    )
                    .await?,
            )?;
            if json_output {
                print_json(data)?;
            } else {
                let bytes = if data.encoding == ContentEncoding::Base64 {
                    STANDARD.decode(&data.content).map_err(|e| {
                        crate::ClientError::Transport(format!("invalid base64 response: {e}"))
                    })?
                } else {
                    data.content.into_bytes()
                };
                if let Some(path) = output {
                    std::fs::write(path, bytes)?;
                } else {
                    std::io::stdout().write_all(&bytes)?;
                }
            }
        }
        GqlRwCommand::Query {
            document,
            variables,
            operation_name,
        } => print_json(
            client
                .graphql_query(
                    &load(document)?,
                    vars(variables)?,
                    operation_name.as_deref(),
                )
                .await?,
        )?,
        GqlRwCommand::CreateBucket { name, public_read } => {
            print_json(writer.graphql_create_bucket(name, *public_read).await?)?
        }
        GqlRwCommand::DeleteBucket { name } => {
            print_json(writer.graphql_delete_bucket(name).await?)?
        }
        GqlRwCommand::Delete { uri } => {
            let (bucket, key) = parse_object(uri, default_bucket).map_err(CliError::Invalid)?;
            print_json(
                writer
                    .graphql_delete_object(bucket.as_str(), key.as_str())
                    .await?,
            )?;
        }
        GqlRwCommand::Put {
            uri,
            data,
            file,
            encoding,
            content_type,
            meta,
        } => {
            let (bucket, key) = parse_object(uri, default_bucket).map_err(CliError::Invalid)?;
            let content = if let Some(data) = data {
                data.as_bytes().to_vec()
            } else if let Some(path) = file {
                if path.as_os_str() == "-" {
                    let mut bytes = vec![];
                    std::io::stdin().read_to_end(&mut bytes)?;
                    bytes
                } else {
                    std::fs::read(path)?
                }
            } else {
                return Err(CliError::Invalid("data or file required".into()));
            };
            let encoding = encoding.as_deref().map(enc).unwrap_or(if file.is_some() {
                ContentEncoding::Base64
            } else {
                ContentEncoding::Utf8
            });
            let user_meta = meta
                .iter()
                .map(|entry| {
                    let (key, value) = entry
                        .split_once('=')
                        .ok_or_else(|| CliError::Invalid("metadata must be key=value".into()))?;
                    Ok(GqlUserMetaEntry {
                        key: key.into(),
                        value: value.into(),
                    })
                })
                .collect::<Result<_, CliError>>()?;
            print_json(
                writer
                    .graphql_put_object(
                        bucket.as_str(),
                        key.as_str(),
                        &GqlPutObjectInput {
                            content: content.into(),
                            encoding,
                            content_type: content_type.clone(),
                            user_meta,
                        },
                    )
                    .await?,
            )?;
        }
        GqlRwCommand::Mutate {
            document,
            variables,
            operation_name,
        } => print_json(
            writer
                .graphql_mutate(
                    &load(document)?,
                    vars(variables)?,
                    operation_name.as_deref(),
                )
                .await?,
        )?,
    }
    Ok(())
}
