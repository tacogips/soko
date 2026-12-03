//! RFC 9110 single byte-range parsing and resolution.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RangeSpec {
    Closed { first: u64, last: u64 },
    FromStart { first: u64 },
    Suffix { count: u64 },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ResolvedRange {
    pub first: u64,
    pub last: u64,
}

impl ResolvedRange {
    #[must_use]
    pub fn length(self) -> Option<u64> {
        self.last.checked_sub(self.first)?.checked_add(1)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RangeHeaderParse {
    Valid(RangeSpec),
    IgnoreMultiRange,
    IgnoreMalformedOrUnit,
    UnsatisfiableSyntax,
}

#[must_use]
pub fn parse_range_header(header_val: &str) -> RangeHeaderParse {
    let Some((unit, value)) = header_val.trim().split_once('=') else {
        return RangeHeaderParse::IgnoreMalformedOrUnit;
    };
    if !unit.eq_ignore_ascii_case("bytes") {
        return RangeHeaderParse::IgnoreMalformedOrUnit;
    }
    if value.contains(',') {
        return RangeHeaderParse::IgnoreMultiRange;
    }
    let Some((left, right)) = value.split_once('-') else {
        return RangeHeaderParse::IgnoreMalformedOrUnit;
    };
    if (left.is_empty() && right.is_empty())
        || !left
            .bytes()
            .chain(right.bytes())
            .all(|b| b.is_ascii_digit())
    {
        return RangeHeaderParse::IgnoreMalformedOrUnit;
    }
    let number = |s: &str| s.parse::<u64>();
    let spec = match (left.is_empty(), right.is_empty()) {
        (true, false) => Ok(RangeSpec::Suffix {
            count: number(right).unwrap_or(u64::MAX),
        }),
        (false, true) => number(left).map(|first| RangeSpec::FromStart { first }),
        (false, false) => match number(left) {
            Ok(first) => {
                return RangeHeaderParse::Valid(RangeSpec::Closed {
                    first,
                    last: number(right).unwrap_or(u64::MAX),
                });
            }
            _ => return RangeHeaderParse::UnsatisfiableSyntax,
        },
        (true, true) => return RangeHeaderParse::IgnoreMalformedOrUnit,
    };
    spec.map_or(
        RangeHeaderParse::UnsatisfiableSyntax,
        RangeHeaderParse::Valid,
    )
}

#[must_use]
pub fn resolve_range(spec: RangeSpec, object_size: u64) -> Option<ResolvedRange> {
    let end = object_size.checked_sub(1)?;
    match spec {
        RangeSpec::Closed { first, last } if first <= last && first < object_size => {
            Some(ResolvedRange {
                first,
                last: last.min(end),
            })
        }
        RangeSpec::FromStart { first } if first < object_size => {
            Some(ResolvedRange { first, last: end })
        }
        RangeSpec::Suffix { count } if count > 0 => Some(ResolvedRange {
            first: object_size.saturating_sub(count),
            last: end,
        }),
        _ => None,
    }
}

#[must_use]
pub fn format_content_range(resolved: ResolvedRange, total_size: u64) -> String {
    format!("bytes {}-{}/{total_size}", resolved.first, resolved.last)
}

#[must_use]
pub fn format_unsatisfiable_range(total_size: u64) -> String {
    format!("bytes */{total_size}")
}
