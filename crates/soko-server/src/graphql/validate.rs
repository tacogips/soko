//! Input validation performed before publishing storage metadata.

use std::collections::BTreeMap;

use http::{HeaderName, HeaderValue};
use serde_json::{Map, Value as JsonValue, json};
use soko_s3_core::{
    graphql::{TypeRef, Value, VariableDefinition, parse_uint64_literal},
    types::is_valid_xml_1_0_char,
};

use super::GraphQlErrorItem;

pub(crate) const MAX_CONTENT_TYPE_BYTES: usize = 256;
pub(crate) const MAX_USER_META_ENTRIES: usize = 64;
pub(crate) const MAX_USER_META_BYTES: usize = 2_048;

fn error(code: &str, message: &str) -> GraphQlErrorItem {
    GraphQlErrorItem {
        message: message.into(),
        path: Vec::new(),
        extensions: json!({"code": code}),
    }
}

fn is_uint64(ty: &TypeRef) -> bool {
    match ty {
        TypeRef::Named(name) => name == "UInt64",
        TypeRef::NonNull(inner) => {
            matches!(inner.as_ref(), TypeRef::Named(name) if name == "UInt64")
        }
        TypeRef::List(_) => false,
    }
}

pub(crate) fn coerce_uint64_value(
    value: &Value,
    variables: &Map<String, JsonValue>,
    var_defs: &[VariableDefinition],
) -> Result<Option<u64>, GraphQlErrorItem> {
    let invalid = || error("BAD_USER_INPUT", "Expected an unsigned 64-bit integer");
    match value {
        Value::Null => Ok(None),
        Value::Int(raw) => parse_uint64_literal(raw).map(Some).map_err(|_| invalid()),
        Value::Variable(name) => {
            let definition = var_defs
                .iter()
                .find(|def| &def.name == name)
                .ok_or_else(|| error("VALIDATION_ERROR", "Variable is not declared"))?;
            if !is_uint64(&definition.ty) {
                return Err(error("VALIDATION_ERROR", "Variable type must be UInt64"));
            }
            match variables.get(name) {
                Some(JsonValue::Null) => Ok(None),
                Some(value) => value.as_u64().map(Some).ok_or_else(invalid),
                None => match &definition.default_value {
                    Some(default) => coerce_uint64_value(default, variables, var_defs),
                    None => Ok(None),
                },
            }
        }
        _ => Err(invalid()),
    }
}

fn valid_header_value(raw: &str) -> bool {
    HeaderValue::from_str(raw).is_ok()
        && !raw.bytes().any(|b| b < 0x20 || b == 0x7f)
        && raw.chars().all(is_valid_xml_1_0_char)
}

pub(crate) fn validate_content_type(raw: Option<&str>) -> Result<String, GraphQlErrorItem> {
    let raw = raw.unwrap_or("application/octet-stream");
    if raw.is_empty() || raw.len() > MAX_CONTENT_TYPE_BYTES || !valid_header_value(raw) {
        return Err(error("BAD_USER_INPUT", "Invalid content type"));
    }
    Ok(raw.to_owned())
}

pub(crate) fn validate_user_meta(
    entries: &[(String, String)],
) -> Result<BTreeMap<String, String>, GraphQlErrorItem> {
    let invalid = || error("BAD_USER_INPUT", "Invalid user metadata");
    if entries.len() > MAX_USER_META_ENTRIES {
        return Err(invalid());
    }
    let mut result = BTreeMap::new();
    let mut bytes = 0usize;
    for (key, value) in entries {
        bytes = bytes
            .checked_add(key.len())
            .and_then(|n| n.checked_add(value.len()))
            .ok_or_else(invalid)?;
        let normalized = key.to_ascii_lowercase();
        if bytes > MAX_USER_META_BYTES
            || key.is_empty()
            || !key.is_ascii()
            || HeaderName::from_bytes(format!("x-amz-meta-{normalized}").as_bytes()).is_err()
            || !valid_header_value(value)
            || result.insert(normalized, value.clone()).is_some()
        {
            return Err(invalid());
        }
    }
    Ok(result)
}
