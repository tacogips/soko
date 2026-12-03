//! RFC 9110 conditional request evaluation.
use crate::types::{CoreError, ETag, Timestamp};
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ETagListCondition {
    Wildcard,
    Tags(Vec<ETag>),
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConditionalMethod {
    Get,
    Head,
    Put,
    Delete,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConditionalOutcome {
    Proceed,
    NotModified304,
    PreconditionFailed412,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IfRangeHeader {
    ETag(ETag),
    HttpDate(Timestamp),
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IfRangeOutcome {
    ApplyRange,
    FullObject200,
}
pub fn parse_etag_list(raw: &str) -> Result<ETagListCondition, CoreError> {
    let mut rest = raw.trim_matches([' ', '\t']);
    if rest == "*" {
        return Ok(ETagListCondition::Wildcard);
    }
    let invalid = || CoreError::InvalidValue("invalid ETag list".into());
    let mut tags = Vec::new();
    loop {
        let quoted = rest.strip_prefix("W/").unwrap_or(rest);
        let body = quoted.strip_prefix('"').ok_or_else(invalid)?;
        let end = body.find('"').ok_or_else(invalid)?;
        let consumed = rest.len() - body.len() + end + 1;
        tags.push(ETag::parse(&rest[..consumed])?);
        rest = rest[consumed..].trim_start_matches([' ', '\t']);
        if rest.is_empty() {
            return Ok(ETagListCondition::Tags(tags));
        }
        rest = rest
            .strip_prefix(',')
            .ok_or_else(invalid)?
            .trim_start_matches([' ', '\t']);
    }
}

pub fn parse_if_range(raw: &str) -> Result<IfRangeHeader, CoreError> {
    let raw = raw.trim_matches([' ', '\t']);
    if raw.starts_with('"') || raw.starts_with("W/") {
        ETag::parse(raw).map(IfRangeHeader::ETag)
    } else {
        Timestamp::parse_http_date(raw).map(IfRangeHeader::HttpDate)
    }
}
fn matches(cond: &ETagListCondition, current: Option<&ETag>, strong: bool) -> bool {
    current.is_some_and(|current| match cond {
        ETagListCondition::Wildcard => true,
        ETagListCondition::Tags(tags) => tags.iter().any(|tag| {
            if strong {
                tag.strong_eq(current)
            } else {
                tag.weak_eq(current)
            }
        }),
    })
}
#[must_use]
pub fn eval_conditional(
    method: ConditionalMethod,
    current_etag: Option<&ETag>,
    last_modified: Option<Timestamp>,
    if_match: Option<&ETagListCondition>,
    if_unmodified_since: Option<Timestamp>,
    if_none_match: Option<&ETagListCondition>,
    if_modified_since: Option<Timestamp>,
) -> ConditionalOutcome {
    if let Some(condition) = if_match {
        if !matches(condition, current_etag, true) {
            return ConditionalOutcome::PreconditionFailed412;
        }
    } else if let (Some(last), Some(since)) = (last_modified, if_unmodified_since)
        && last > since
    {
        return ConditionalOutcome::PreconditionFailed412;
    }
    let read = matches!(method, ConditionalMethod::Get | ConditionalMethod::Head);
    if let Some(condition) = if_none_match {
        if matches(condition, current_etag, false) {
            return if read {
                ConditionalOutcome::NotModified304
            } else {
                ConditionalOutcome::PreconditionFailed412
            };
        }
    } else if read
        && let (Some(last), Some(since)) = (last_modified, if_modified_since)
        && last <= since
    {
        return ConditionalOutcome::NotModified304;
    }
    ConditionalOutcome::Proceed
}
#[must_use]
pub fn eval_if_range(
    header: &IfRangeHeader,
    current_etag: &ETag,
    last_modified: Timestamp,
    date_is_strong: bool,
) -> IfRangeOutcome {
    let matched = match header {
        IfRangeHeader::ETag(tag) => tag.strong_eq(current_etag),
        IfRangeHeader::HttpDate(date) => date_is_strong && *date == last_modified,
    };
    if matched {
        IfRangeOutcome::ApplyRange
    } else {
        IfRangeOutcome::FullObject200
    }
}
