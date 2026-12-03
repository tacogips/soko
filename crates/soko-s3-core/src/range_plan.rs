//! Range tiling and response validation.
use crate::types::{CoreError, ETag, HttpResponseHead, S3Error};
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Chunk {
    pub first: u64,
    pub last: u64,
}
impl Chunk {
    #[must_use]
    pub fn length(self) -> Option<u64> {
        self.last.checked_sub(self.first)?.checked_add(1)
    }
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChunkExpectation {
    pub first: u64,
    pub last: u64,
    pub total_size: u64,
    pub etag: ETag,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CoalesceConfig {
    pub gap_bytes: u64,
    pub max_merged_span_bytes: u64,
    pub max_overfetch_bytes: u64,
}
impl Default for CoalesceConfig {
    fn default() -> Self {
        Self {
            gap_bytes: 64 * 1024,
            max_merged_span_bytes: 8 * 1024 * 1024,
            max_overfetch_bytes: 256 * 1024,
        }
    }
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SliceMapping {
    pub span_index: Option<usize>,
    pub offset_in_span: usize,
    pub len: usize,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CoalescedReadPlan {
    pub spans: Vec<Chunk>,
    pub mappings: Vec<SliceMapping>,
}
#[must_use]
pub fn plan_range_chunks(start: u64, stop: u64, chunk_size: u64) -> Vec<Chunk> {
    let mut chunks = Vec::new();
    if chunk_size == 0 || start > stop {
        return chunks;
    }
    let mut first = start;
    loop {
        let last = first.saturating_add(chunk_size - 1).min(stop);
        chunks.push(Chunk { first, last });
        if last == stop {
            break;
        }
        first = last + 1;
    }
    chunks
}
pub fn plan_coalesced_ranges(
    requests: &[(u64, u64)],
    object_size: u64,
    cfg: CoalesceConfig,
) -> Result<CoalescedReadPlan, CoreError> {
    let invalid = || CoreError::InvalidValue("range outside object or platform limits".into());
    let mut mappings = Vec::with_capacity(requests.len());
    let mut intervals = Vec::new();
    for (index, &(offset, len)) in requests.iter().enumerate() {
        let end = offset
            .checked_add(len)
            .filter(|end| *end <= object_size)
            .ok_or_else(invalid)?;
        let platform_len = usize::try_from(len).map_err(|_| invalid())?;
        mappings.push(SliceMapping {
            span_index: None,
            offset_in_span: 0,
            len: platform_len,
        });
        if len > 0 {
            intervals.push((offset, end - 1, index));
        }
    }
    intervals.sort_unstable();
    let mut spans: Vec<Chunk> = Vec::new();
    let mut overfetch = 0_u64;
    for (first, last, index) in intervals {
        let mut merged = false;
        if let Some(span) = spans.last_mut() {
            let gap = first.saturating_sub(span.last.saturating_add(1));
            let end = span.last.max(last);
            let span_len = end.checked_sub(span.first).and_then(|v| v.checked_add(1));
            let new_overfetch = overfetch.checked_add(gap);
            if last <= span.last {
                merged = true;
            } else if gap <= cfg.gap_bytes
                && span_len.is_some_and(|n| n <= cfg.max_merged_span_bytes)
                && new_overfetch.is_some_and(|n| n <= cfg.max_overfetch_bytes)
            {
                span.last = end;
                overfetch = new_overfetch.ok_or_else(invalid)?;
                merged = true;
            }
        }
        if !merged {
            spans.push(Chunk { first, last });
            overfetch = 0;
        }
        let span_index = spans.len() - 1;
        mappings[index].span_index = Some(span_index);
        mappings[index].offset_in_span =
            usize::try_from(first - spans[span_index].first).map_err(|_| invalid())?;
    }
    Ok(CoalescedReadPlan { spans, mappings })
}
pub fn validate_range_chunk(
    head: &HttpResponseHead,
    expected: &ChunkExpectation,
    received_len: u64,
) -> Result<(), S3Error> {
    let fail = || S3Error {
        status: head.status,
        code: "InvalidRangeResponse".into(),
        message: "range response differs from requested representation".into(),
        resource: None,
        request_id: None,
    };
    let header = |name: &str| {
        let mut values = head
            .headers
            .iter()
            .filter(|(key, _)| key.eq_ignore_ascii_case(name))
            .map(|(_, value)| value.as_str());
        let value = values.next()?;
        if values.next().is_some() {
            None
        } else {
            Some(value)
        }
    };
    let len = expected
        .last
        .checked_sub(expected.first)
        .and_then(|n| n.checked_add(1))
        .ok_or_else(fail)?;
    let range = format!(
        "{}-{}/{}",
        expected.first, expected.last, expected.total_size
    );
    let valid_range = header("content-range")
        .map(|value| value.trim_matches([' ', '\t']))
        .and_then(|value| value.split_once(' '))
        .is_some_and(|(unit, value)| unit.eq_ignore_ascii_case("bytes") && value == range);
    let etag = header("etag").and_then(|v| ETag::parse(v).ok());
    if head.status != 206
        || expected.last >= expected.total_size
        || !valid_range
        || received_len != len
        || !etag.is_some_and(|tag| tag.strong_eq(&expected.etag))
    {
        return Err(fail());
    }
    Ok(())
}
