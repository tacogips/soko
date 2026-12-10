//! Field collection and pre-execution structural limits.

use std::collections::{HashMap, HashSet};

use serde_json::{Map, Value as JsonValue, json};
use soko_s3_core::graphql::{
    Definition, Directive, Document, Field, FragmentDefinition, OperationDefinition, Selection,
    SelectionSet, Value, VariableDefinition,
};

use super::{
    GraphQlErrorItem,
    budget::{MAX_GRAPHQL_COLLECTED_FIELDS, MAX_GRAPHQL_ROOT_FIELDS},
};

fn validation(message: &str) -> GraphQlErrorItem {
    GraphQlErrorItem {
        message: message.into(),
        path: Vec::new(),
        extensions: json!({"code":"VALIDATION_ERROR"}),
    }
}

struct Collector<'a> {
    fragments: HashMap<&'a str, &'a FragmentDefinition>,
    variables: &'a Map<String, JsonValue>,
    definitions: &'a [VariableDefinition],
    count: usize,
}

impl<'a> Collector<'a> {
    fn boolean(&self, value: &Value) -> Result<bool, GraphQlErrorItem> {
        match value {
            Value::Boolean(value) => Ok(*value),
            Value::Variable(name) => match self.variables.get(name) {
                Some(JsonValue::Bool(value)) => Ok(*value),
                Some(_) => Err(validation("Directive condition must be Boolean")),
                None => {
                    let default = self
                        .definitions
                        .iter()
                        .find(|def| &def.name == name)
                        .and_then(|def| def.default_value.as_ref())
                        .ok_or_else(|| validation("Directive variable is missing"))?;
                    if let Value::Boolean(value) = default {
                        Ok(*value)
                    } else {
                        Err(validation("Directive condition must be Boolean"))
                    }
                }
            },
            _ => Err(validation("Directive condition must be Boolean")),
        }
    }

    fn included(&self, directives: &[Directive]) -> Result<bool, GraphQlErrorItem> {
        let mut seen = HashSet::new();
        let mut include = true;
        for directive in directives {
            if !seen.insert(directive.name.as_str())
                || !matches!(directive.name.as_str(), "skip" | "include")
                || directive.arguments.len() != 1
                || directive.arguments[0].name != "if"
            {
                return Err(validation("Invalid directive"));
            }
            let condition = self.boolean(&directive.arguments[0].value)?;
            include &= if directive.name == "skip" {
                !condition
            } else {
                condition
            };
        }
        Ok(include)
    }

    fn fields(
        &mut self,
        selection: &'a SelectionSet,
        type_name: &str,
        result: &mut Vec<&'a Field>,
        depth: usize,
    ) -> Result<(), GraphQlErrorItem> {
        if depth > soko_s3_core::graphql::MAX_GRAPHQL_DEPTH {
            return Err(validation("Selection depth exceeded"));
        }
        for item in &selection.selections {
            match item {
                Selection::Field(field) if self.included(&field.directives)? => {
                    let mut names = HashSet::new();
                    if field
                        .arguments
                        .iter()
                        .any(|arg| !names.insert(arg.name.as_str()))
                    {
                        return Err(validation("Duplicate field argument"));
                    }
                    self.count += 1;
                    if self.count > MAX_GRAPHQL_COLLECTED_FIELDS {
                        return Err(validation("Too many fields"));
                    }
                    result.push(field);
                }
                Selection::FragmentSpread(spread) if self.included(&spread.directives)? => {
                    let fragment = *self
                        .fragments
                        .get(spread.name.as_str())
                        .ok_or_else(|| validation("Unknown fragment"))?;
                    if fragment.type_condition == type_name
                        && self.included(&fragment.directives)?
                    {
                        self.fields(&fragment.selection_set, type_name, result, depth + 1)?;
                    }
                }
                Selection::InlineFragment(fragment)
                    if self.included(&fragment.directives)?
                        && fragment
                            .type_condition
                            .as_deref()
                            .is_none_or(|name| name == type_name) =>
                {
                    self.fields(&fragment.selection_set, type_name, result, depth + 1)?;
                }
                _ => {}
            }
        }
        Ok(())
    }
}

/// Collect effective root fields after directives and fragment expansion.
pub(crate) fn collect_root_fields<'a>(
    document: &'a Document,
    operation: &'a OperationDefinition,
    variables: &'a Map<String, JsonValue>,
    type_name: &str,
) -> Result<Vec<&'a Field>, GraphQlErrorItem> {
    let fragments = document
        .definitions
        .iter()
        .filter_map(|item| match item {
            Definition::Fragment(fragment) => Some((fragment.name.as_str(), fragment)),
            _ => None,
        })
        .collect();
    let mut names = HashSet::new();
    if operation
        .variables
        .iter()
        .any(|def| !names.insert(def.name.as_str()))
    {
        return Err(validation("Duplicate variable"));
    }
    let mut collector = Collector {
        fragments,
        variables,
        definitions: &operation.variables,
        count: 0,
    };
    let mut fields = Vec::new();
    collector.fields(&operation.selection_set, type_name, &mut fields, 0)?;
    if fields.len() > MAX_GRAPHQL_ROOT_FIELDS {
        return Err(validation("Too many root fields"));
    }
    // Preflight nested selections before any resolver can run.
    let mut pending: Vec<(&Field, &str)> = fields.iter().map(|field| (*field, type_name)).collect();
    while let Some((field, parent_type)) = pending.pop() {
        if let Some(selection) = &field.selection_set {
            let child_type = match (parent_type, field.name.as_str()) {
                ("Query", "buckets" | "bucket") | ("Mutation", "createBucket") => "Bucket",
                ("Query", "objects") => "ObjectList",
                ("Query", "headObject") | ("Mutation", "putObject") => "ObjectMeta",
                ("Query", "object") => "ObjectData",
                ("ObjectList", "objects") => "ObjectSummary",
                ("ObjectMeta" | "ObjectData", "userMeta") => "UserMetaEntry",
                _ => return Err(validation("Field cannot have a selection set")),
            };
            let mut nested = Vec::new();
            collector.fields(selection, child_type, &mut nested, 0)?;
            pending.extend(nested.into_iter().map(|child| (child, child_type)));
        }
    }
    Ok(fields)
}

fn value_json(
    value: &Value,
    variables: &Map<String, JsonValue>,
    defs: &[VariableDefinition],
) -> Result<JsonValue, GraphQlErrorItem> {
    match value {
        Value::Null => Ok(JsonValue::Null),
        Value::Boolean(value) => Ok(JsonValue::Bool(*value)),
        Value::String(value) | Value::Enum(value) => Ok(JsonValue::String(value.clone())),
        Value::Int(value) => serde_json::from_str(value).map_err(|_| validation("Invalid integer")),
        Value::Float(value) => {
            serde_json::from_str(value).map_err(|_| validation("Invalid number"))
        }
        Value::Variable(name) => match variables.get(name) {
            Some(value) => Ok(value.clone()),
            None => match defs
                .iter()
                .find(|def| &def.name == name)
                .and_then(|def| def.default_value.as_ref())
            {
                Some(value) => value_json(value, variables, defs),
                None => Ok(JsonValue::Null),
            },
        },
        Value::List(values) => values
            .iter()
            .map(|value| value_json(value, variables, defs))
            .collect(),
        Value::Object(values) => {
            let mut result = Map::new();
            for (key, value) in values {
                if result
                    .insert(key.clone(), value_json(value, variables, defs)?)
                    .is_some()
                {
                    return Err(validation("Duplicate input field"));
                }
            }
            Ok(JsonValue::Object(result))
        }
    }
}

fn argument(
    field: &Field,
    name: &str,
    variables: &Map<String, JsonValue>,
    defs: &[VariableDefinition],
) -> Result<JsonValue, GraphQlErrorItem> {
    field
        .arguments
        .iter()
        .find(|arg| arg.name == name)
        .map_or(Ok(JsonValue::Null), |arg| {
            value_json(&arg.value, variables, defs)
        })
}
fn required_string(value: &JsonValue) -> Result<&str, GraphQlErrorItem> {
    value
        .as_str()
        .ok_or_else(|| validation("Expected string argument"))
}
fn optional_string(value: &JsonValue) -> Result<Option<&str>, GraphQlErrorItem> {
    if value.is_null() {
        Ok(None)
    } else {
        required_string(value).map(Some)
    }
}
fn type_for_field(parent: &str, name: &str) -> Option<&'static str> {
    match (parent, name) {
        ("Query", "buckets" | "bucket") | ("Mutation", "createBucket") => Some("Bucket"),
        ("Query", "objects") => Some("ObjectList"),
        ("Query", "headObject") | ("Mutation", "putObject") => Some("ObjectMeta"),
        ("Query", "object") => Some("ObjectData"),
        ("ObjectList", "objects") => Some("ObjectSummary"),
        ("ObjectMeta" | "ObjectData", "userMeta") => Some("UserMetaEntry"),
        _ => None,
    }
}
fn collect_nested<'a>(
    document: &'a Document,
    operation: &'a OperationDefinition,
    variables: &'a Map<String, JsonValue>,
    selection: &'a SelectionSet,
    type_name: &str,
) -> Result<Vec<&'a Field>, GraphQlErrorItem> {
    let fragments = document
        .definitions
        .iter()
        .filter_map(|definition| match definition {
            Definition::Fragment(fragment) => Some((fragment.name.as_str(), fragment)),
            _ => None,
        })
        .collect();
    let mut collector = Collector {
        fragments,
        variables,
        definitions: &operation.variables,
        count: 0,
    };
    let mut fields = Vec::new();
    collector.fields(selection, type_name, &mut fields, 0)?;
    Ok(fields)
}
pub(crate) fn projected_len(value: &JsonValue) -> usize {
    use super::budget::json_escaped_str_len;
    match value {
        JsonValue::Null => 4,
        JsonValue::Bool(v) => {
            if *v {
                4
            } else {
                5
            }
        }
        JsonValue::Number(n) => n.to_string().len(),
        JsonValue::String(s) => json_escaped_str_len(s),
        JsonValue::Array(items) => items.iter().fold(
            2usize.saturating_add(items.len().saturating_sub(1)),
            |n, v| n.saturating_add(projected_len(v)),
        ),
        JsonValue::Object(items) => items.iter().fold(
            2usize.saturating_add(items.len().saturating_sub(1)),
            |n, (k, v)| {
                n.saturating_add(json_escaped_str_len(k))
                    .saturating_add(1)
                    .saturating_add(projected_len(v))
            },
        ),
    }
}
fn charge(
    budget: &mut super::budget::ExecutionBudget,
    bytes: usize,
) -> Result<(), GraphQlErrorItem> {
    budget
        .charge_response_bytes(bytes)
        .map_err(|_| GraphQlErrorItem {
            message: "Response limit exceeded".into(),
            path: Vec::new(),
            extensions: json!({"code":"PAYLOAD_TOO_LARGE"}),
        })
}
fn project<'a>(
    document: &'a Document,
    operation: &'a OperationDefinition,
    variables: &'a Map<String, JsonValue>,
    value: &JsonValue,
    selection: &'a SelectionSet,
    type_name: &str,
    budget: &mut super::budget::ExecutionBudget,
) -> Result<JsonValue, GraphQlErrorItem> {
    if value.is_null() {
        charge(budget, 4)?;
        return Ok(JsonValue::Null);
    }
    if let JsonValue::Array(values) = value {
        charge(
            budget,
            2usize.saturating_add(values.len().saturating_sub(1)),
        )?;
        let mut result = Vec::with_capacity(values.len());
        for value in values {
            if matches!(type_name, "Bucket" | "ObjectSummary") {
                let admitted = if type_name == "Bucket" {
                    budget.charge_projected_bucket_item()
                } else {
                    budget.charge_projected_object_item()
                };
                admitted.map_err(|_| GraphQlErrorItem {
                    message: "List limit exceeded".into(),
                    path: Vec::new(),
                    extensions: json!({"code":"PAYLOAD_TOO_LARGE"}),
                })?;
            }
            result.push(project(
                document, operation, variables, value, selection, type_name, budget,
            )?);
        }
        return Ok(JsonValue::Array(result));
    }
    let obj = value
        .as_object()
        .ok_or_else(|| validation("Expected object selection"))?;
    let fields = collect_nested(document, operation, variables, selection, type_name)?;
    charge(
        budget,
        2usize.saturating_add(fields.len().saturating_sub(1)),
    )?;
    let mut result = Map::new();
    for field in fields {
        let name = field.alias.as_ref().unwrap_or(&field.name);
        charge(
            budget,
            super::budget::json_escaped_str_len(name).saturating_add(1),
        )?;
        let value = if field.name == "__typename" {
            let value = JsonValue::String(type_name.to_owned());
            charge(budget, projected_len(&value))?;
            value
        } else {
            let value = obj
                .get(&field.name)
                .ok_or_else(|| validation("Unknown field"))?;
            match (&field.selection_set, type_for_field(type_name, &field.name)) {
                (Some(selection), Some(child)) => project(
                    document, operation, variables, value, selection, child, budget,
                )?,
                (None, None) => {
                    charge(budget, projected_len(value))?;
                    value.clone()
                }
                _ => return Err(validation("Invalid selection set")),
            }
        };
        result.insert(name.clone(), value);
    }
    Ok(JsonValue::Object(result))
}

pub(crate) async fn execute(
    document: &Document,
    operation: &OperationDefinition,
    variables: &Map<String, JsonValue>,
    principal: &super::GraphQlPrincipal,
    ctx: &crate::server::ServerContext,
) -> Result<JsonValue, (u16, GraphQlErrorItem)> {
    use soko_s3_core::graphql::OperationKind;
    if operation.kind == OperationKind::Subscription {
        return Err((400, validation("Subscriptions are unsupported")));
    }
    if operation.kind == OperationKind::Mutation
        && !principal.key.as_ref().is_some_and(|key| {
            principal.sig_valid && (key.caps.can_write || key.caps.can_delete || key.caps.can_admin)
        })
    {
        return Err((
            403,
            super::GraphQlErrorItem {
                message: "Mutation forbidden".into(),
                path: Vec::new(),
                extensions: json!({"code":"FORBIDDEN"}),
            },
        ));
    }
    let root_type = if operation.kind == OperationKind::Mutation {
        "Mutation"
    } else {
        "Query"
    };
    let fields =
        collect_root_fields(document, operation, variables, root_type).map_err(|e| (400, e))?;
    validate_operation(document, operation, variables, &fields, root_type).map_err(|e| (400, e))?;
    let mut budget = super::budget::ExecutionBudget::new(
        ctx.config.graphql_max_object_bytes,
        ctx.config.graphql_max_response_bytes(),
    );
    let mut data = Map::new();
    let mut errors = Vec::new();
    for field in fields {
        budget.begin_field();
        let name = field.alias.as_ref().unwrap_or(&field.name).clone();
        let result = resolve_field(
            document,
            operation,
            variables,
            principal,
            ctx,
            field,
            root_type,
            &mut budget,
        )
        .await;
        match result {
            Ok(value) => {
                let key_cost = super::budget::json_escaped_str_len(&name).saturating_add(2);
                if charge(&mut budget, key_cost).is_err() {
                    errors.push(GraphQlErrorItem {
                        message: "Response limit exceeded".into(),
                        path: Vec::new(),
                        extensions: json!({"code":"PAYLOAD_TOO_LARGE"}),
                    });
                    break;
                }
                data.insert(name, value);
            }
            Err(mut err) => {
                err.path = vec![json!(name)];
                data.insert(name, JsonValue::Null);
                let error_size = serde_json::to_vec(&err)
                    .map_or(usize::MAX, |bytes| bytes.len().saturating_add(1));
                if !budget.charge_error(error_size) {
                    errors.push(GraphQlErrorItem {
                        message: "Response limit exceeded".into(),
                        path: Vec::new(),
                        extensions: json!({"code":"PAYLOAD_TOO_LARGE"}),
                    });
                    break;
                }
                errors.push(err);
            }
        }
    }
    if errors.is_empty() {
        Ok(json!({"data":data}))
    } else {
        Ok(json!({"data":data,"errors":errors}))
    }
}

#[allow(clippy::too_many_arguments)]
async fn resolve_field(
    document: &Document,
    operation: &OperationDefinition,
    variables: &Map<String, JsonValue>,
    principal: &super::GraphQlPrincipal,
    ctx: &crate::server::ServerContext,
    field: &Field,
    root: &str,
    budget: &mut super::budget::ExecutionBudget,
) -> Result<JsonValue, GraphQlErrorItem> {
    use super::resolvers;
    let args = |name| argument(field, name, variables, &operation.variables);
    if field.name == "__typename" {
        return Ok(json!(root));
    }
    let value = match (root, field.name.as_str()) {
        ("Query", "buckets") => resolvers::buckets(ctx, principal, budget).await?,
        ("Query", "bucket") => {
            let name = args("name")?;
            resolvers::bucket(ctx, principal, required_string(&name)?).await?
        }
        ("Mutation", "createBucket") => {
            let name = args("name")?;
            let public = args("publicRead")?;
            let public = if public.is_null() {
                false
            } else {
                public
                    .as_bool()
                    .ok_or_else(|| validation("Expected Boolean"))?
            };
            resolvers::create_bucket(ctx, principal, required_string(&name)?, public).await?
        }
        ("Mutation", "deleteBucket") => {
            let name = args("name")?;
            resolvers::delete_bucket(ctx, principal, required_string(&name)?).await?
        }
        ("Mutation", "deleteObject") => {
            let bucket = args("bucket")?;
            let key = args("key")?;
            resolvers::delete_object(
                ctx,
                principal,
                required_string(&bucket)?,
                required_string(&key)?,
            )
            .await?
        }
        ("Query", "objects") => {
            let bucket = args("bucket")?;
            let prefix = args("prefix")?;
            let delimiter = args("delimiter")?;
            let start = args("startAfter")?;
            let token = args("continuationToken")?;
            let max = args("maxKeys")?;
            let max_keys = if max.is_null() {
                1000
            } else {
                u32::try_from(
                    max.as_u64()
                        .ok_or_else(|| validation("Expected maxKeys integer"))?,
                )
                .map_err(|_| validation("Invalid maxKeys"))?
            };
            let input = resolvers::ObjectListInput {
                bucket: required_string(&bucket)?,
                prefix: optional_string(&prefix)?.unwrap_or(""),
                delimiter: optional_string(&delimiter)?,
                start_after: optional_string(&start)?,
                continuation_token: optional_string(&token)?,
                max_keys,
            };
            resolvers::objects(ctx, principal, &input, budget).await?
        }
        ("Query", "headObject" | "object") => {
            let bucket = args("bucket")?;
            let key = args("key")?;
            let encoding = args("encoding")?;
            let base64 = match optional_string(&encoding)?.unwrap_or("UTF8") {
                "UTF8" => false,
                "BASE64" => true,
                _ => return Err(validation("Invalid encoding")),
            };
            let uint = |name| -> Result<Option<u64>, GraphQlErrorItem> {
                field
                    .arguments
                    .iter()
                    .find(|arg| arg.name == name)
                    .map_or(Ok(None), |arg| {
                        super::validate::coerce_uint64_value(
                            &arg.value,
                            variables,
                            &operation.variables,
                        )
                    })
            };
            let head_only = field.name == "headObject";
            let include_content = if head_only {
                false
            } else {
                match &field.selection_set {
                    Some(selection) => {
                        collect_nested(document, operation, variables, selection, "ObjectData")?
                            .iter()
                            .any(|field| field.name == "content")
                    }
                    None => false,
                }
            };
            let input = resolvers::ObjectRead {
                bucket: required_string(&bucket)?,
                key: required_string(&key)?,
                offset: uint("offset")?.unwrap_or(0),
                length: uint("length")?,
                base64,
                include_content,
                head_only,
            };
            resolvers::object(ctx, principal, &input, budget).await?
        }
        ("Mutation", "putObject") => {
            let bucket = args("bucket")?;
            let key = args("key")?;
            let content = args("content")?;
            let encoding = args("encoding")?;
            let ct = args("contentType")?;
            let metadata = args("userMeta")?;
            let base64 = match optional_string(&encoding)?.unwrap_or("UTF8") {
                "UTF8" => false,
                "BASE64" => true,
                _ => return Err(validation("Invalid encoding")),
            };
            let mut entries = Vec::new();
            if !metadata.is_null() {
                for item in metadata
                    .as_array()
                    .ok_or_else(|| validation("Expected metadata list"))?
                {
                    let item = item
                        .as_object()
                        .ok_or_else(|| validation("Expected metadata object"))?;
                    entries.push((
                        required_string(item.get("key").unwrap_or(&JsonValue::Null))?.to_owned(),
                        required_string(item.get("value").unwrap_or(&JsonValue::Null))?.to_owned(),
                    ));
                }
            }
            let input = resolvers::ObjectWrite {
                bucket: required_string(&bucket)?,
                key: required_string(&key)?,
                content: required_string(&content)?,
                base64,
                content_type: optional_string(&ct)?,
                user_meta: &entries,
            };
            resolvers::put_object(ctx, principal, &input).await?
        }
        _ => return Err(validation("Unknown root field")),
    };
    match (&field.selection_set, type_for_field(root, &field.name)) {
        (Some(selection), Some(child)) => project(
            document, operation, variables, &value, selection, child, budget,
        ),
        (None, None) => {
            charge(budget, projected_len(&value))?;
            Ok(value)
        }
        _ => Err(validation("Invalid selection set")),
    }
}

fn scalar_field(parent: &str, field: &str) -> bool {
    if field == "__typename" {
        return true;
    }
    match parent {
        "Bucket" => matches!(
            field,
            "name" | "kind" | "readOnly" | "publicRead" | "createdAt"
        ),
        "ObjectSummary" => matches!(field, "key" | "size" | "etag" | "lastModified"),
        "ObjectList" => matches!(
            field,
            "bucket"
                | "prefix"
                | "delimiter"
                | "maxKeys"
                | "isTruncated"
                | "nextContinuationToken"
                | "commonPrefixes"
        ),
        "ObjectMeta" => matches!(
            field,
            "bucket" | "key" | "size" | "etag" | "lastModified" | "contentType"
        ),
        "ObjectData" => matches!(
            field,
            "bucket"
                | "key"
                | "size"
                | "etag"
                | "lastModified"
                | "contentType"
                | "encoding"
                | "byteLength"
                | "content"
        ),
        "UserMetaEntry" => matches!(field, "key" | "value"),
        "Mutation" => matches!(field, "deleteBucket" | "deleteObject"),
        _ => false,
    }
}
fn validate_operation<'a>(
    document: &'a Document,
    operation: &'a OperationDefinition,
    variables: &'a Map<String, JsonValue>,
    fields: &[&'a Field],
    root: &'a str,
) -> Result<(), GraphQlErrorItem> {
    let mut pending: Vec<(&Field, &str)> = fields.iter().map(|field| (*field, root)).collect();
    while let Some((field, parent)) = pending.pop() {
        let child = type_for_field(parent, &field.name);
        if child.is_none() && !scalar_field(parent, &field.name) {
            return Err(validation("Unknown field"));
        }
        match (&field.selection_set, child) {
            (Some(selection), Some(child)) => pending.extend(
                collect_nested(document, operation, variables, selection, child)?
                    .into_iter()
                    .map(|field| (field, child)),
            ),
            (None, None) => {}
            _ => return Err(validation("Invalid selection set")),
        }
        let (allowed, required): (&[&str], &[&str]) = match (parent, field.name.as_str()) {
            ("Query", "bucket") => (&["name"], &["name"]),
            ("Query", "objects") => (
                &[
                    "bucket",
                    "prefix",
                    "delimiter",
                    "maxKeys",
                    "continuationToken",
                    "startAfter",
                ],
                &["bucket"],
            ),
            ("Query", "headObject") => (&["bucket", "key"], &["bucket", "key"]),
            ("Query", "object") => (
                &["bucket", "key", "encoding", "offset", "length"],
                &["bucket", "key"],
            ),
            ("Mutation", "createBucket") => (&["name", "publicRead"], &["name"]),
            ("Mutation", "deleteBucket") => (&["name"], &["name"]),
            ("Mutation", "putObject") => (
                &[
                    "bucket",
                    "key",
                    "content",
                    "encoding",
                    "contentType",
                    "userMeta",
                ],
                &["bucket", "key", "content"],
            ),
            ("Mutation", "deleteObject") => (&["bucket", "key"], &["bucket", "key"]),
            _ => (&[], &[]),
        };
        if field
            .arguments
            .iter()
            .any(|arg| !allowed.contains(&arg.name.as_str()))
            || required
                .iter()
                .any(|name| !field.arguments.iter().any(|arg| arg.name == *name))
        {
            return Err(validation("Invalid field arguments"));
        }
        for arg in &field.arguments {
            if matches!(arg.name.as_str(), "offset" | "length") {
                super::validate::coerce_uint64_value(&arg.value, variables, &operation.variables)?;
                continue;
            }
            let value = value_json(&arg.value, variables, &operation.variables)?;
            if value.is_null() {
                if required.contains(&arg.name.as_str()) {
                    return Err(validation("Required argument is null"));
                }
                continue;
            }
            let valid = match arg.name.as_str() {
                "publicRead" => value.is_boolean(),
                "maxKeys" => value.as_i64().is_some_and(|n| i32::try_from(n).is_ok()),
                "userMeta" => value.as_array().is_some_and(|items| {
                    items.iter().all(|item| {
                        item.as_object().is_some_and(|map| {
                            map.len() == 2
                                && map.get("key").is_some_and(JsonValue::is_string)
                                && map.get("value").is_some_and(JsonValue::is_string)
                        })
                    })
                }),
                "encoding" => value.as_str().is_some_and(|s| s == "UTF8" || s == "BASE64"),
                _ => value.is_string(),
            };
            if !valid {
                return Err(validation("Invalid argument value"));
            }
        }
    }
    Ok(())
}
