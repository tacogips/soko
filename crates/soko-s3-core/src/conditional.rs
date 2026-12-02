//! RFC 9110 conditional request evaluation.
use crate::types::{ETag, Timestamp};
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
