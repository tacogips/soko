use super::{
    Definition, Document, GraphQlParseError as Error, OperationDefinition, OperationKind,
    Selection, SelectionSet, parse_document,
};
use crate::types::{CoreError, ObjectKey};
use std::collections::{HashMap, HashSet};

pub(crate) fn validate_document_structure(doc: &Document) -> Result<(), Error> {
    let mut ops = HashSet::new();
    let mut fragments = HashMap::new();
    let mut count = 0;
    let mut anonymous = false;
    for def in &doc.definitions {
        match def {
            Definition::Operation(op) => {
                count += 1;
                if let Some(n) = &op.name {
                    if !ops.insert(n.as_str()) {
                        return Err(Error::Validation("duplicate operation".into()));
                    }
                } else {
                    anonymous = true;
                }
            }
            Definition::Fragment(f) => {
                if fragments.insert(f.name.as_str(), f).is_some() {
                    return Err(Error::Validation("duplicate fragment".into()));
                }
            }
        }
    }
    if anonymous && count > 1 {
        return Err(Error::Validation(
            "anonymous operation must be alone".into(),
        ));
    }
    let mut edges: HashMap<&str, Vec<&str>> = HashMap::new();
    for def in &doc.definitions {
        let (name, set) = match def {
            Definition::Operation(o) => (None, &o.selection_set),
            Definition::Fragment(f) => (Some(f.name.as_str()), &f.selection_set),
        };
        let mut spreads = vec![];
        collect(set, &mut spreads);
        for spread in &spreads {
            if !fragments.contains_key(spread) {
                return Err(Error::Validation("undefined fragment".into()));
            }
        }
        if let Some(n) = name {
            edges.insert(n, spreads);
        }
    }
    let mut done = HashSet::new();
    let mut visiting = HashSet::new();
    for name in fragments.keys() {
        visit(name, &edges, &mut visiting, &mut done)?;
    }
    Ok(())
}
fn collect<'a>(set: &'a SelectionSet, out: &mut Vec<&'a str>) {
    for s in &set.selections {
        match s {
            Selection::Field(f) => {
                if let Some(s) = &f.selection_set {
                    collect(s, out);
                }
            }
            Selection::InlineFragment(f) => collect(&f.selection_set, out),
            Selection::FragmentSpread(f) => out.push(&f.name),
        }
    }
}
fn visit<'a>(
    name: &'a str,
    edges: &HashMap<&'a str, Vec<&'a str>>,
    visiting: &mut HashSet<&'a str>,
    done: &mut HashSet<&'a str>,
) -> Result<(), Error> {
    if done.contains(name) {
        return Ok(());
    }
    if !visiting.insert(name) {
        return Err(Error::Validation("fragment cycle".into()));
    }
    if let Some(next) = edges.get(name) {
        for n in next {
            visit(n, edges, visiting, done)?;
        }
    }
    visiting.remove(name);
    done.insert(name);
    Ok(())
}
pub fn select_operation<'a>(
    doc: &'a Document,
    operation_name: Option<&str>,
) -> Result<&'a OperationDefinition, Error> {
    let ops: Vec<_> = doc
        .definitions
        .iter()
        .filter_map(|d| {
            if let Definition::Operation(o) = d {
                Some(o)
            } else {
                None
            }
        })
        .collect();
    match operation_name {
        Some(name) => ops
            .into_iter()
            .find(|o| o.name.as_deref() == Some(name))
            .ok_or_else(|| Error::Validation("unknown operation".into())),
        None if ops.len() == 1 => Ok(ops[0]),
        None => Err(Error::Validation(
            "operation name required or no operation".into(),
        )),
    }
}
pub fn validate_read_only_document(
    source: &str,
    operation_name: Option<&str>,
) -> Result<Document, Error> {
    let doc = parse_document(source)?;
    if doc
        .definitions
        .iter()
        .any(|d| matches!(d,Definition::Operation(o) if o.kind!=OperationKind::Query))
    {
        return Err(Error::ReadOnlyViolation);
    }
    select_operation(&doc, operation_name)?;
    Ok(doc)
}
pub fn validate_mutation_document(
    source: &str,
    operation_name: Option<&str>,
) -> Result<Document, Error> {
    let doc = parse_document(source)?;
    match select_operation(&doc, operation_name)?.kind {
        OperationKind::Mutation => Ok(doc),
        OperationKind::Query => Err(Error::MutationRequired(
            "selected operation is a query".into(),
        )),
        OperationKind::Subscription => Err(Error::UnsupportedOperation("subscription".into())),
    }
}
pub fn parse_uint64_literal(raw: &str) -> Result<u64, Error> {
    if raw.is_empty()
        || !raw.bytes().all(|b| b.is_ascii_digit())
        || (raw.len() > 1 && raw.starts_with('0'))
    {
        return Err(Error::Validation("invalid UInt64 literal".into()));
    }
    raw.parse()
        .map_err(|_| Error::Validation("invalid UInt64 literal".into()))
}
pub fn validate_s3_object_key_literal(key: &str) -> Result<ObjectKey, CoreError> {
    if key.split('/').any(|s| s == "." || s == "..") {
        return Err(CoreError::InvalidValue(
            "object key contains dot segment".into(),
        ));
    }
    ObjectKey::new(key)
}
