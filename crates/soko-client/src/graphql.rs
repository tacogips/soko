//! GraphQL client models and operations.
use crate::{ClientError, ReadOnlyClient, SokoClient, TransportRequest};
use base64::{Engine, engine::general_purpose::STANDARD};
use bytes::Bytes;
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use soko_s3_core::{
    graphql,
    sigv4::{self, PayloadHashMode},
    types::{HttpRequestHead, S3Op},
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "SCREAMING_SNAKE_CASE")]
pub enum ContentEncoding {
    #[default]
    Utf8,
    Base64,
}
#[derive(Debug, Clone, Serialize)]
pub struct GraphQlRequest {
    pub query: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub variables: Option<Value>,
    #[serde(rename = "operationName", skip_serializing_if = "Option::is_none")]
    pub operation_name: Option<String>,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GraphQlError {
    pub message: String,
    #[serde(default)]
    pub path: Vec<Value>,
    #[serde(default)]
    pub extensions: Option<Value>,
}
impl GraphQlError {
    #[must_use]
    pub fn code(&self) -> Option<&str> {
        self.extensions.as_ref()?.get("code")?.as_str()
    }
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GraphQlResponse<T = Value> {
    pub data: Option<T>,
    #[serde(default)]
    pub errors: Vec<GraphQlError>,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GqlBucket {
    pub name: String,
    pub kind: String,
    pub read_only: bool,
    pub public_read: bool,
    pub created_at: String,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GqlUserMetaEntry {
    pub key: String,
    pub value: String,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GqlObjectSummary {
    pub key: String,
    pub size: u64,
    pub etag: String,
    pub last_modified: String,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GqlObjectList {
    pub bucket: String,
    pub prefix: Option<String>,
    pub delimiter: Option<String>,
    pub max_keys: u32,
    pub is_truncated: bool,
    pub next_continuation_token: Option<String>,
    pub objects: Vec<GqlObjectSummary>,
    pub common_prefixes: Vec<String>,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GqlObjectMeta {
    pub bucket: String,
    pub key: String,
    pub size: u64,
    pub etag: String,
    pub last_modified: String,
    pub content_type: String,
    pub user_meta: Vec<GqlUserMetaEntry>,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GqlObjectData {
    pub bucket: String,
    pub key: String,
    pub size: u64,
    pub etag: String,
    pub last_modified: String,
    pub content_type: String,
    pub user_meta: Vec<GqlUserMetaEntry>,
    pub encoding: ContentEncoding,
    pub byte_length: u64,
    pub content: String,
}
#[derive(Debug, Clone, Default)]
pub struct GqlListObjectsInput {
    pub prefix: Option<String>,
    pub delimiter: Option<String>,
    pub max_keys: Option<u32>,
    pub continuation_token: Option<String>,
    pub start_after: Option<String>,
}
#[derive(Debug, Clone, Default)]
pub struct GqlGetObjectInput {
    pub encoding: ContentEncoding,
    pub offset: Option<u64>,
    pub length: Option<u64>,
}
#[derive(Debug, Clone)]
pub struct GqlPutObjectInput {
    pub content: Bytes,
    pub encoding: ContentEncoding,
    pub content_type: Option<String>,
    pub user_meta: Vec<GqlUserMetaEntry>,
}

impl SokoClient {
    /// Execute a document after verifying that every operation is read-only.
    pub async fn graphql_query(
        &self,
        query: &str,
        variables: Option<Value>,
        operation_name: Option<&str>,
    ) -> Result<GraphQlResponse, ClientError> {
        graphql::validate_read_only_document(query, operation_name)
            .map_err(|e| ClientError::InvalidInput(e.to_string()))?;
        self.graphql_send(query, variables, operation_name, true)
            .await
    }
    /// Execute one mutation, without retrying after dispatch.
    pub async fn graphql_mutate(
        &self,
        query: &str,
        variables: Option<Value>,
        operation_name: Option<&str>,
    ) -> Result<GraphQlResponse, ClientError> {
        graphql::validate_mutation_document(query, operation_name)
            .map_err(|e| ClientError::InvalidInput(e.to_string()))?;
        if !(self.caps.can_write || self.caps.can_delete || self.caps.can_admin) {
            return Err(ClientError::CapabilityDenied(S3Op::PutObject));
        }
        self.graphql_send(query, variables, operation_name, false)
            .await
    }
    /// Execute a selected query or mutation, enforcing the corresponding local guard.
    pub async fn graphql_execute(
        &self,
        query: &str,
        variables: Option<Value>,
        operation_name: Option<&str>,
    ) -> Result<GraphQlResponse, ClientError> {
        let document = graphql::parse_document(query)
            .map_err(|error| ClientError::InvalidInput(error.to_string()))?;
        let operation = graphql::select_operation(&document, operation_name)
            .map_err(|error| ClientError::InvalidInput(error.to_string()))?;
        match operation.kind {
            graphql::OperationKind::Query => {
                self.graphql_send(query, variables, operation_name, true)
                    .await
            }
            graphql::OperationKind::Mutation => {
                if !(self.caps.can_write || self.caps.can_delete || self.caps.can_admin) {
                    return Err(ClientError::CapabilityDenied(S3Op::PutObject));
                }
                self.graphql_send(query, variables, operation_name, false)
                    .await
            }
            graphql::OperationKind::Subscription => Err(ClientError::InvalidInput(
                "GraphQL subscriptions are unsupported".into(),
            )),
        }
    }
    async fn graphql_send(
        &self,
        query: &str,
        variables: Option<Value>,
        operation_name: Option<&str>,
        retry: bool,
    ) -> Result<GraphQlResponse, ClientError> {
        let endpoint: http::Uri = self
            .endpoint
            .endpoint_url
            .parse()
            .map_err(|e: http::uri::InvalidUri| ClientError::InvalidUri(e.to_string()))?;
        let authority = endpoint
            .authority()
            .ok_or_else(|| ClientError::InvalidUri("missing authority".into()))?
            .as_str();
        let uri = format!(
            "{}://{}{}{}",
            endpoint.scheme_str().unwrap_or("http"),
            authority,
            endpoint.path().trim_end_matches('/'),
            "/graphql"
        );
        let body = Bytes::from(
            serde_json::to_vec(&GraphQlRequest {
                query: query.into(),
                variables,
                operation_name: operation_name.map(str::to_owned),
            })
            .map_err(|e| ClientError::InvalidInput(e.to_string()))?,
        );
        let mut attempt = 0;
        loop {
            let mut head = HttpRequestHead {
                method: http::Method::POST,
                uri: uri.clone(),
                headers: vec![
                    ("host".into(), authority.into()),
                    ("content-type".into(), "application/json".into()),
                ],
            };
            if let Some(credentials) = &self.credentials {
                sigv4::sign_request(
                    &mut head,
                    credentials,
                    &self.endpoint.region,
                    &PayloadHashMode::ExactSha256(hex::encode(Sha256::digest(&body))),
                    (self.clock)(),
                )?;
            }
            let response = self
                .transport
                .send(TransportRequest {
                    head,
                    body: body.clone(),
                })
                .await;
            match response {
                Err(e)
                    if retry
                        && attempt < self.max_retries
                        && !matches!(e, ClientError::TlsValidation(_)) =>
                {
                    attempt += 1;
                }
                Err(e) => return Err(e),
                Ok(response)
                    if retry && response.head.status >= 500 && attempt < self.max_retries =>
                {
                    let _ = response.bytes().await;
                    attempt += 1;
                }
                Ok(response) => {
                    let (head, bytes) = response.bytes().await?;
                    let parsed: GraphQlResponse = serde_json::from_slice(&bytes).map_err(|e| {
                        ClientError::Transport(format!("invalid GraphQL response: {e}"))
                    })?;
                    if !parsed.errors.is_empty() || !(200..300).contains(&head.status) {
                        return Err(ClientError::GraphQl {
                            status: head.status,
                            errors: parsed.errors,
                        });
                    }
                    return Ok(parsed);
                }
            }
        }
    }
    async fn gql_field<T: DeserializeOwned>(
        &self,
        document: &str,
        variables: Value,
        field: &str,
        mutation: bool,
    ) -> Result<T, ClientError> {
        let response = if mutation {
            self.graphql_mutate(document, Some(variables), None).await?
        } else {
            self.graphql_query(document, Some(variables), None).await?
        };
        let value = response
            .data
            .and_then(|mut data| data.get_mut(field).map(Value::take))
            .ok_or_else(|| ClientError::Transport(format!("missing GraphQL field {field}")))?;
        serde_json::from_value(value)
            .map_err(|e| ClientError::Transport(format!("invalid GraphQL field {field}: {e}")))
    }
    pub async fn graphql_list_buckets(&self) -> Result<Vec<GqlBucket>, ClientError> {
        self.gql_field(
            "query { buckets { name kind readOnly publicRead createdAt } }",
            json!({}),
            "buckets",
            false,
        )
        .await
    }
    pub async fn graphql_bucket(&self, name: &str) -> Result<Option<GqlBucket>, ClientError> {
        self.gql_field(
            "query($name:String!){ bucket(name:$name){ name kind readOnly publicRead createdAt } }",
            json!({"name":name}),
            "bucket",
            false,
        )
        .await
    }
    pub async fn graphql_list_objects(
        &self,
        bucket: &str,
        input: &GqlListObjectsInput,
    ) -> Result<GqlObjectList, ClientError> {
        self.gql_field("query($bucket:String!,$prefix:String,$delimiter:String,$maxKeys:Int,$continuationToken:String,$startAfter:String){objects(bucket:$bucket,prefix:$prefix,delimiter:$delimiter,maxKeys:$maxKeys,continuationToken:$continuationToken,startAfter:$startAfter){bucket prefix delimiter maxKeys isTruncated nextContinuationToken objects{key size etag lastModified} commonPrefixes}}", json!({"bucket":bucket,"prefix":input.prefix,"delimiter":input.delimiter,"maxKeys":input.max_keys,"continuationToken":input.continuation_token,"startAfter":input.start_after}), "objects", false).await
    }
    pub async fn graphql_head_object(
        &self,
        bucket: &str,
        key: &str,
    ) -> Result<Option<GqlObjectMeta>, ClientError> {
        self.gql_field("query($bucket:String!,$key:String!){headObject(bucket:$bucket,key:$key){bucket key size etag lastModified contentType userMeta{key value}}}", json!({"bucket":bucket,"key":key}), "headObject", false).await
    }
    pub async fn graphql_get_object(
        &self,
        bucket: &str,
        key: &str,
        input: &GqlGetObjectInput,
    ) -> Result<Option<GqlObjectData>, ClientError> {
        self.gql_field("query($bucket:String!,$key:String!,$encoding:ContentEncoding,$offset:UInt64,$length:UInt64){object(bucket:$bucket,key:$key,encoding:$encoding,offset:$offset,length:$length){bucket key size etag lastModified contentType userMeta{key value} encoding byteLength content}}", json!({"bucket":bucket,"key":key,"encoding":input.encoding,"offset":input.offset,"length":input.length}), "object", false).await
    }
    pub async fn graphql_create_bucket(
        &self,
        name: &str,
        public_read: bool,
    ) -> Result<GqlBucket, ClientError> {
        self.gql_field("mutation($name:String!,$publicRead:Boolean){createBucket(name:$name,publicRead:$publicRead){name kind readOnly publicRead createdAt}}", json!({"name":name,"publicRead":public_read}), "createBucket", true).await
    }
    pub async fn graphql_delete_bucket(&self, name: &str) -> Result<bool, ClientError> {
        self.gql_field(
            "mutation($name:String!){deleteBucket(name:$name)}",
            json!({"name":name}),
            "deleteBucket",
            true,
        )
        .await
    }
    pub async fn graphql_put_object(
        &self,
        bucket: &str,
        key: &str,
        input: &GqlPutObjectInput,
    ) -> Result<GqlObjectMeta, ClientError> {
        let content = match input.encoding {
            ContentEncoding::Utf8 => std::str::from_utf8(&input.content)
                .map_err(|e| ClientError::InvalidInput(e.to_string()))?
                .to_owned(),
            ContentEncoding::Base64 => STANDARD.encode(&input.content),
        };
        self.gql_field("mutation($bucket:String!,$key:String!,$content:String!,$encoding:ContentEncoding,$contentType:String,$userMeta:[UserMetaInput!]){putObject(bucket:$bucket,key:$key,content:$content,encoding:$encoding,contentType:$contentType,userMeta:$userMeta){bucket key size etag lastModified contentType userMeta{key value}}}", json!({"bucket":bucket,"key":key,"content":content,"encoding":input.encoding,"contentType":input.content_type,"userMeta":input.user_meta}), "putObject", true).await
    }
    pub async fn graphql_delete_object(
        &self,
        bucket: &str,
        key: &str,
    ) -> Result<bool, ClientError> {
        self.gql_field(
            "mutation($bucket:String!,$key:String!){deleteObject(bucket:$bucket,key:$key)}",
            json!({"bucket":bucket,"key":key}),
            "deleteObject",
            true,
        )
        .await
    }
}
impl ReadOnlyClient {
    pub async fn graphql_query(
        &self,
        query: &str,
        variables: Option<Value>,
        operation_name: Option<&str>,
    ) -> Result<GraphQlResponse, ClientError> {
        self.0.graphql_query(query, variables, operation_name).await
    }
    pub async fn graphql_list_buckets(&self) -> Result<Vec<GqlBucket>, ClientError> {
        self.0.graphql_list_buckets().await
    }
    pub async fn graphql_bucket(&self, name: &str) -> Result<Option<GqlBucket>, ClientError> {
        self.0.graphql_bucket(name).await
    }
    pub async fn graphql_list_objects(
        &self,
        bucket: &str,
        input: &GqlListObjectsInput,
    ) -> Result<GqlObjectList, ClientError> {
        self.0.graphql_list_objects(bucket, input).await
    }
    pub async fn graphql_head_object(
        &self,
        bucket: &str,
        key: &str,
    ) -> Result<Option<GqlObjectMeta>, ClientError> {
        self.0.graphql_head_object(bucket, key).await
    }
    pub async fn graphql_get_object(
        &self,
        bucket: &str,
        key: &str,
        input: &GqlGetObjectInput,
    ) -> Result<Option<GqlObjectData>, ClientError> {
        self.0.graphql_get_object(bucket, key, input).await
    }
}
